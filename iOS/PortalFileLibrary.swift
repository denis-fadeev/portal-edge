import CryptoKit
import Foundation
import UniformTypeIdentifiers

actor PortalFileLibrary {
    static let shared = PortalFileLibrary()

    private struct Reference: Codable, Equatable {
        let id: UUID
        let addedAt: Date
        var bookmark: Data
        var sourceFingerprint: Data
        var name: String
        var size: Int?
        var type: String
        var modifiedAt: Date?

        func entry(isAvailable: Bool) -> PortalFileEntry {
            PortalFileEntry(id: .reference(id), name: name, size: size, type: UTType(type) ?? .data,
                            date: addedAt, modificationDate: modifiedAt, isAvailable: isAvailable)
        }
    }

    // Document URLs include the app container, which can move across installs.
    private enum Row: Codable, Hashable {
        case document(String)
        case reference(UUID)

        init(_ id: PortalFileEntry.ID) {
            switch id {
            case let .document(url): self = .document(url.lastPathComponent)
            case let .reference(id): self = .reference(id)
            }
        }
    }

    private struct Catalog: Equatable {
        var references: [Reference]
        var order: [Row]
    }

    private let documents: URL
    private let referenceStore: URL
    private let manager = FileManager.default
    private var catalog: Catalog?
    private var needsOrderWrite = false
    private let transferDirectory: URL

    init(documents: URL = .documentsDirectory,
         referenceStore: URL = URL.applicationSupportDirectory.appending(path: "PortalFileReferences.plist"),
         transferDirectory: URL = URL.temporaryDirectory.appending(path: "PortalEdgeTransfers", directoryHint: .isDirectory)) {
        self.documents = documents
        self.referenceStore = referenceStore
        self.transferDirectory = transferDirectory
        // An interrupted process may leave a staging directory that never reached deinit.
        try? FileManager.default.removeItem(at: transferDirectory)
    }

    func files() throws -> [PortalFileEntry] {
        var entries = try documentEntries()
        var state = try loadCatalog(documents: entries, forDisplay: true)
        var refreshed = state.references
        for index in refreshed.indices {
            try Task.checkCancellation()
            do {
                let access = try openReference(&refreshed[index])
                let metadata = try access.metadata()
                refreshed[index].name = metadata.name
                refreshed[index].size = metadata.size
                refreshed[index].type = metadata.type.identifier
                refreshed[index].modifiedAt = metadata.modificationDate
                refreshed[index].sourceFingerprint = Self.fingerprint(access.url)
                // A document selected from Portal Edge's own folder already has a local row.
                if !isOwnDocument(access.url) { entries.append(refreshed[index].entry(isAvailable: true)) }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                entries.append(refreshed[index].entry(isAvailable: false))
            }
        }
        state.references = refreshed
        let rows = Dictionary(uniqueKeysWithValues: entries.map { (Row($0.id), $0) })
        state.order.removeAll { rows[$0] == nil }

        // Files and Finder can also add documents directly to the shared folder.
        let known = Set(state.order)
        let discovered = entries.filter { !known.contains(Row($0.id)) }.map { entry in
            let added: Date?
            if case let .document(url) = entry.id {
                added = try? url.resourceValues(forKeys: [.addedToDirectoryDateKey]).addedToDirectoryDate
            } else {
                added = entry.date
            }
            return (entry, added ?? .distantPast)
        }
        state.order += discovered.sorted {
            if $0.1 != $1.1 { return $0.1 < $1.1 }
            return $0.0.name < $1.0.name
        }.map { Row($0.0.id) }
        // A read-only or temporarily unavailable index must not hide readable files.
        if catalog != nil { try? saveCatalog(state) }
        return state.order.compactMap { rows[$0] }
    }

    private func documentEntries() throws -> [PortalFileEntry] {
        do {
            let urls = try manager.contentsOfDirectory(at: documents, includingPropertiesForKeys: Array(PortalFileEntry.valueKeys),
                                                       options: .skipsHiddenFiles)
            return urls.compactMap { try? PortalFileEntry(documentAt: $0) }
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return []
        }
    }

    @discardableResult
    func register(_ source: URL) throws -> PortalFileEntry {
        try Task.checkCancellation()
        guard source.isFileURL else { throw PortalFileLibraryError.unsupportedFile }
        let access = PortalFileAccess(url: source, isExternal: true)
        guard access.hasScope || isInsideAppContainer(source) else { throw PortalFileLibraryError.sourceUnavailable }
        let metadata = try access.metadata()
        var state = try loadCatalog()
        if isOwnDocument(source) {
            let entry = try PortalFileEntry(documentAt: documents.appending(path: source.lastPathComponent))
            let row = Row(entry.id)
            if !state.order.contains(row) {
                state.order.append(row)
                try saveCatalog(state)
            }
            return entry
        }

        let fingerprint = Self.fingerprint(source)
        var records = state.references
        let matching = records.firstIndex { record in
            if record.sourceFingerprint == fingerprint { return true }
            guard let resolved = try? Self.resolve(record.bookmark).url else { return false }
            return Self.fingerprint(resolved) == fingerprint
        }
        let previous = matching.map { records[$0] }
        let record = Reference(id: previous?.id ?? UUID(), addedAt: previous?.addedAt ?? Date(),
                               bookmark: try access.bookmark(), sourceFingerprint: fingerprint, name: metadata.name,
                               size: metadata.size, type: metadata.type.identifier, modifiedAt: metadata.modificationDate)
        try Task.checkCancellation()
        if let matching {
            records[matching] = record
        } else {
            records.append(record)
            state.order.append(.reference(record.id))
        }
        state.references = records
        try saveCatalog(state)
        return record.entry(isAvailable: true)
    }

    func publishIncoming(_ staged: URL, named filename: String) throws -> URL {
        var state = try loadCatalog()
        // Commit the row before the exclusive rename makes the file visible. On restart
        // files() drops an interrupted reservation whose document never appeared.
        return try PortalFilePublication.publish(staged, named: filename, in: documents) { destination in
            try Task.checkCancellation()
            let row = Row.document(destination.lastPathComponent)
            state.order.removeAll { $0 == row }
            state.order.append(row)
            try self.saveCatalog(state)
        }
    }

    func access(_ id: PortalFileEntry.ID) throws -> PortalFileAccess {
        switch id {
        case let .document(url):
            return PortalFileAccess(url: url, isExternal: false)
        case let .reference(id):
            var state = try loadCatalog(forDisplay: true)
            guard let index = state.references.firstIndex(where: { $0.id == id }) else {
                throw PortalFileLibraryError.sourceUnavailable
            }
            let previous = state.references[index].bookmark
            let access = try openReference(&state.references[index])
            if state.references[index].bookmark != previous {
                try write(state.references, to: referenceStore)
                catalog?.references = state.references
            }
            return access
        }
    }

    func prepareTransfer(_ id: PortalFileEntry.ID) async throws -> PortalTransferSource {
        let source = try access(id)
        defer { withExtendedLifetime(source) {} }
        guard source.isExternal else { return PortalTransferSource(url: source.url) }
        let folder = transferDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let staging = PortalTransferSource(url: folder.appending(path: source.url.lastPathComponent), cleanup: folder)
        let reader = PortalCoordinatedRead()
        try await withTaskCancellationHandler {
            try reader.read(source.url) { coordinated in
                try self.manager.copyItem(at: coordinated, to: staging.url)
            }
        } onCancel: {
            reader.cancel()
        }
        return staging
    }

    func preparePreview(_ id: PortalFileEntry.ID) async throws -> PortalFileAccess {
        let source = try access(id)
        guard source.isExternal else { return source }
        let reader = PortalCoordinatedRead()
        try await withTaskCancellationHandler {
            _ = try reader.read(source.url) { try PortalFileEntry.Metadata(url: $0) }
        } onCancel: {
            reader.cancel()
        }
        return source
    }

    func trash(_ files: [PortalFileEntry]) -> (removed: Set<PortalFileEntry.ID>, errors: [String]) {
        var removed: Set<PortalFileEntry.ID> = []
        var errors: [String] = []
        for file in files where !removed.contains(file.id) {
            do {
                try moveToTrash(file)
                removed.insert(file.id)
            } catch {
                errors.append("\(file.name) — \(error.localizedDescription)")
            }
        }
        if removed.contains(where: { if case .reference = $0 { true } else { false } }) {
            do {
                // The order sidecar will prune the orphans on its next scan. Forget
                // bookmarks first, since providers can resolve them into the trash.
                var state = try loadCatalog(forDisplay: true)
                state.references.removeAll { removed.contains(.reference($0.id)) }
                try write(state.references, to: referenceStore)
                catalog?.references = state.references
            } catch {
                errors.append(String(localized: "The originals were moved to the trash, but Portal couldn’t update its saved file list."))
            }
        }
        return (removed, errors)
    }

    private func moveToTrash(_ file: PortalFileEntry) throws {
        // FileManager coordinates the move to the provider’s trash. Keep the
        // security scope alive through that operation.
        if case let .document(url) = file.id, !isOwnDocument(url) {
            throw PortalFileLibraryError.unsupportedFile
        }
        let source = try access(file.id)
        defer { withExtendedLifetime(source) {} }
        var freshURL = source.url
        freshURL.removeAllCachedResourceValues()
        let metadata = try source.isExternal ? source.metadata() : PortalFileEntry.Metadata(url: freshURL)
        guard metadata.name == file.name, metadata.size == file.size, metadata.modificationDate == file.modificationDate,
              source.isExternal || metadata.date == file.date else {
            throw PortalFileLibraryError.changedBeforeDeletion
        }
        try manager.trashItem(at: source.url, resultingItemURL: nil)
    }

    private func isOwnDocument(_ url: URL) -> Bool {
        url.deletingLastPathComponent().resolvingSymlinksInPath().path == documents.resolvingSymlinksInPath().path
    }

    private func isInsideAppContainer(_ url: URL) -> Bool {
        let container = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).resolvingSymlinksInPath().path
        return url.resolvingSymlinksInPath().path.hasPrefix(container + "/")
    }

    private static func fingerprint(_ url: URL) -> Data {
        Data(SHA256.hash(data: Data(url.standardizedFileURL.resolvingSymlinksInPath().path.utf8)))
    }

    private func openReference(_ reference: inout Reference) throws -> PortalFileAccess {
        do {
            let (url, stale) = try Self.resolve(reference.bookmark)
            let access = PortalFileAccess(url: url, isExternal: true)
            guard access.hasScope || isInsideAppContainer(url) else { throw PortalFileLibraryError.sourceUnavailable }
            if stale { reference.bookmark = try access.bookmark() }
            return access
        } catch {
            throw PortalFileLibraryError.sourceUnavailable
        }
    }

    private static func resolve(_ bookmark: Data) throws -> (url: URL, stale: Bool) {
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: .withoutUI, relativeTo: nil, bookmarkDataIsStale: &stale)
        return (url, stale)
    }

    private func loadCatalog(documents existing: [PortalFileEntry]? = nil, forDisplay: Bool = false) throws -> Catalog {
        if let catalog { return catalog }
        let references = try read([Reference].self, from: referenceStore) ?? []
        var canSeedOrder = true
        do {
            if let order = try read([Row].self, from: orderStore) {
                let state = Catalog(references: references, order: order)
                catalog = state
                needsOrderWrite = false
                return state
            }
        } catch {
            guard forDisplay else { throw error }
            // Leave an unreadable sidecar untouched. A later refresh retries the read.
            canSeedOrder = false
        }

        // Seed the first catalog with the same ordering shown by the previous version.
        let documents = try existing ?? documentEntries()
        let legacy = (documents + references.map { $0.entry(isAvailable: false) }).sorted { first, second in
            if first.date != second.date { return first.date < second.date }
            let order = first.name.localizedStandardCompare(second.name)
            return order == .orderedSame ? first.name < second.name : order == .orderedAscending
        }
        let state = Catalog(references: references, order: legacy.map { Row($0.id) })
        if canSeedOrder {
            catalog = state
            needsOrderWrite = true
        }
        return state
    }

    // Keep the bookmark plist readable by previous releases, including after a rollback.
    private var orderStore: URL { referenceStore.deletingPathExtension().appendingPathExtension("order.plist") }

    private func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
        do {
            return try PropertyListDecoder().decode(type, from: Data(contentsOf: url))
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private func saveCatalog(_ state: Catalog) throws {
        do {
            // Reserve order first. If publication fails or the process exits, the next
            // scan prunes the orphan. A visible bookmark always has its durable position.
            if needsOrderWrite || state.order != catalog?.order {
                try write(state.order, to: orderStore)
                needsOrderWrite = false
            }
            if state.references != catalog?.references { try write(state.references, to: referenceStore) }
            catalog = state
        } catch {
            catalog = nil
            throw error
        }
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(value).write(to: url, options: .atomic)
    }
}

final class PortalFileAccess: Sendable {
    let url: URL
    let isExternal: Bool
    let hasScope: Bool

    init(url: URL, isExternal: Bool) {
        self.url = url
        self.isExternal = isExternal
        hasScope = isExternal && url.startAccessingSecurityScopedResource()
    }

    deinit {
        if hasScope { url.stopAccessingSecurityScopedResource() }
    }

    func bookmark() throws -> Data {
        try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    func metadata() throws -> PortalFileEntry.Metadata {
        if !isExternal { return try PortalFileEntry.Metadata(url: url) }
        return try PortalCoordinatedRead().read(url, options: .immediatelyAvailableMetadataOnly) { source in
            try PortalFileEntry.Metadata(url: source)
        }
    }
}

final class PortalTransferSource: Sendable {
    let url: URL
    private let cleanup: URL?

    init(url: URL, cleanup: URL? = nil) {
        self.url = url
        self.cleanup = cleanup
    }

    deinit {
        if let cleanup { try? FileManager.default.removeItem(at: cleanup) }
    }
}

// Foundation permits canceling a coordinator from a different thread.
final class PortalCoordinatedRead: @unchecked Sendable {
    private let coordinator = NSFileCoordinator()

    func cancel() { coordinator.cancel() }

    func read<Value>(_ source: URL, options: NSFileCoordinator.ReadingOptions = [],
                     _ operation: (URL) throws -> Value) throws -> Value {
        var coordinationError: NSError?
        var result: Result<Value, Error>?
        try Task.checkCancellation()
        coordinator.coordinate(readingItemAt: source, options: options, error: &coordinationError) { url in
            result = Result {
                try Task.checkCancellation()
                return try operation(url)
            }
        }
        try Task.checkCancellation()
        if let coordinationError {
            if coordinationError.domain == NSCocoaErrorDomain,
               coordinationError.code == CocoaError.userCancelled.rawValue { throw CancellationError() }
            throw coordinationError
        }
        guard let result else { throw PortalFileLibraryError.sourceUnavailable }
        return try result.get()
    }
}

struct PortalFileEntry: Identifiable, Hashable, Sendable {
    enum ID: Hashable, Sendable {
        case document(URL)
        case reference(UUID)
    }

    fileprivate static let valueKeys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentTypeKey,
                                                            .fileSizeKey, .creationDateKey, .contentModificationDateKey]
    struct Metadata {
        let name: String
        let size: Int?
        let type: UTType
        let date: Date
        let modificationDate: Date?

        init(url: URL) throws {
            let values = try url.resourceValues(forKeys: PortalFileEntry.valueKeys)
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw PortalFileLibraryError.unsupportedFile
            }
            name = url.lastPathComponent
            size = values.fileSize
            type = values.contentType ?? UTType(filenameExtension: url.pathExtension) ?? .data
            date = values.creationDate ?? values.contentModificationDate ?? .distantPast
            modificationDate = values.contentModificationDate
        }
    }

    let id: ID
    let name: String
    let size: Int?
    let type: UTType
    let date: Date
    let modificationDate: Date?
    let isAvailable: Bool

    var symbol: String {
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .movie) { return "film" }
        if type.conforms(to: .audio) { return "waveform" }
        if type.conforms(to: .archive) { return "doc.zipper" }
        if type.conforms(to: .text) { return "doc.text" }
        return "doc"
    }

    init(documentAt url: URL) throws {
        let metadata = try Metadata(url: url)
        self.init(id: .document(url.standardizedFileURL), name: metadata.name, size: metadata.size,
                  type: metadata.type, date: metadata.date, modificationDate: metadata.modificationDate, isAvailable: true)
    }

    fileprivate init(id: ID, name: String, size: Int?, type: UTType, date: Date, modificationDate: Date?, isAvailable: Bool) {
        self.id = id
        self.name = name
        self.size = size
        self.type = type
        self.date = date
        self.modificationDate = modificationDate
        self.isAvailable = isAvailable
    }
}

enum PortalFileLibraryError: LocalizedError {
    case unsupportedFile, sourceUnavailable, changedBeforeDeletion

    var errorDescription: String? {
        switch self {
        case .unsupportedFile: String(localized: "Portal couldn’t open this file.")
        case .sourceUnavailable: String(localized: "This file is unavailable. Choose it again to restore access.")
        case .changedBeforeDeletion: String(localized: "This file changed before it could be moved to the trash.")
        }
    }
}
