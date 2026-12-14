import Foundation

actor PendingMacTransfers {
    struct File: Sendable {
        let id: UUID
        let url: URL
        let name: String
        fileprivate let batchID: UUID
    }

    struct Batch: Sendable {
        let id: UUID
        let files: [File]
        let requiresRetry: Bool
        let relativeY: Double?
    }

    private struct Manifest: Codable {
        struct Item: Codable {
            let id: UUID
            let name: String
        }

        let createdAt: Date
        var items: [Item]
        var requiresRetry = false
        var relativeY: Double?
    }

    private enum QueueError: LocalizedError {
        case invalidPeer, invalidFile, invalidState

        var errorDescription: String? {
            switch self {
            case .invalidPeer: "Couldn’t identify the paired iPhone."
            case .invalidFile: "Only regular files can be queued."
            case .invalidState: "Couldn’t update the transfer queue."
            }
        }
    }

    private let manager = FileManager.default
    private let storage: URL

    init(storage: URL = URL.applicationSupportDirectory
        .appendingPathComponent("Portal Edge", isDirectory: true)
        .appendingPathComponent("Pending Transfers", isDirectory: true)) {
        self.storage = storage
    }

    func enqueue(_ urls: [URL], for peer: String, batchID: UUID, relativeY: Double? = nil) throws -> Int {
        guard !urls.isEmpty else { throw QueueError.invalidFile }
        let directory = try peerDirectory(for: peer)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])

        let staging = directory.appendingPathComponent(".staging-\(batchID.uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }

        var manifest = Manifest(createdAt: .now, items: [],
                                relativeY: relativeY.flatMap { (0...1).contains($0) ? $0 : nil })
        for source in urls {
            try Task.checkCancellation()
            guard source.isFileURL, Self.validFilename(source.lastPathComponent) else { throw QueueError.invalidFile }
            let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { throw QueueError.invalidFile }
            let item = Manifest.Item(id: UUID(), name: source.lastPathComponent)
            try manager.createDirectory(at: itemDirectory(item.id, in: staging), withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
            try manager.copyItem(at: source, to: itemURL(item, in: staging))
            manifest.items.append(item)
        }

        try Task.checkCancellation()
        try save(manifest, in: staging)
        try manager.moveItem(at: staging, to: directory.appendingPathComponent(batchID.uuidString, isDirectory: true))
        return urls.count
    }

    func next(for peer: String) throws -> Batch? {
        guard let head = try head(for: peer) else { return nil }
        let files = head.manifest.items.map { item in
            File(id: item.id, url: itemURL(item, in: head.directory), name: item.name, batchID: head.id)
        }
        return Batch(id: head.id, files: files, requiresRetry: head.manifest.requiresRetry,
                     relativeY: head.manifest.relativeY)
    }

    func markAttempt(_ file: File, for peer: String) throws {
        try changeAttempt(for: file, peer: peer, requiresRetry: true)
    }

    func retry(_ file: File, for peer: String) throws {
        try changeAttempt(for: file, peer: peer, requiresRetry: false)
    }

    func acknowledge(_ file: File, for peer: String) throws {
        var head = try matchingHead(file, peer: peer)
        guard head.manifest.requiresRetry else { throw QueueError.invalidState }
        head.manifest.items.removeFirst()
        head.manifest.requiresRetry = false
        try save(head.manifest, in: head.directory)

        // Committing the receipt first lets a restart skip this file even if cleanup was interrupted.
        if head.manifest.items.isEmpty {
            try? retire(head.directory)
        } else {
            try? manager.removeItem(at: itemDirectory(file.id, in: head.directory))
        }
    }

    func discard(for peer: String, batchID: UUID? = nil) throws {
        let peerDirectory = try peerDirectory(for: peer)
        let directory = batchID.map { peerDirectory.appendingPathComponent($0.uuidString, isDirectory: true) }
            ?? peerDirectory
        do {
            try retire(directory)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return
        }
    }

    private struct Head {
        let id: UUID
        let directory: URL
        var manifest: Manifest
    }

    private func head(for peer: String) throws -> Head? {
        let directory = try peerDirectory(for: peer)
        let entries: [URL]
        do {
            entries = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                      options: .skipsHiddenFiles)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
        var first: Head?
        for entry in entries {
            guard let id = UUID(uuidString: entry.lastPathComponent) else { continue }
            let data = try Data(contentsOf: manifestURL(in: entry))
            let manifest = try JSONDecoder().decode(Manifest.self, from: data)
            guard manifest.items.allSatisfy({ Self.validFilename($0.name) }) else { throw QueueError.invalidState }
            if manifest.items.isEmpty {
                try? retire(entry)
                continue
            }
            if let first, (first.manifest.createdAt, first.id.uuidString) <= (manifest.createdAt, id.uuidString) {
                continue
            }
            first = Head(id: id, directory: entry, manifest: manifest)
        }
        return first
    }

    private func matchingHead(_ file: File, peer: String) throws -> Head {
        guard let head = try head(for: peer), head.id == file.batchID,
              head.manifest.items.first?.id == file.id else { throw QueueError.invalidState }
        return head
    }

    private func changeAttempt(for file: File, peer: String, requiresRetry: Bool) throws {
        var head = try matchingHead(file, peer: peer)
        guard head.manifest.requiresRetry != requiresRetry else { throw QueueError.invalidState }
        head.manifest.requiresRetry = requiresRetry
        try save(head.manifest, in: head.directory)
    }

    private func save(_ manifest: Manifest, in directory: URL) throws {
        try JSONEncoder().encode(manifest).write(to: manifestURL(in: directory), options: .atomic)
    }

    private func retire(_ directory: URL) throws {
        let discarded = directory.deletingLastPathComponent()
            .appendingPathComponent(".discarded-\(UUID().uuidString)", isDirectory: true)
        try manager.moveItem(at: directory, to: discarded)
        try? manager.removeItem(at: discarded)
    }

    private func peerDirectory(for peer: String) throws -> URL {
        let prefix = "portal-edge-"
        let digest = peer.utf8.dropFirst(prefix.utf8.count)
        guard peer.hasPrefix(prefix), digest.count == 24,
              digest.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw QueueError.invalidPeer
        }
        return storage.appendingPathComponent(peer, isDirectory: true)
    }

    private func manifestURL(in directory: URL) -> URL {
        directory.appendingPathComponent("manifest.json", isDirectory: false)
    }

    private func itemDirectory(_ id: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func itemURL(_ item: Manifest.Item, in directory: URL) -> URL {
        itemDirectory(item.id, in: directory).appendingPathComponent(item.name, isDirectory: false)
    }

    private static func validFilename(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }
}
