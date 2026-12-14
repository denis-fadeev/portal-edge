import AVFoundation
import ImageIO
import os
import Photos
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class PortalPhotos: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    @Published private(set) var authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @Published private(set) var assets = PhotoAssets()
    @Published private(set) var recent = RecentPhotos()
    let images = PHCachingImageManager()
    private var observing = false
    private var requestingAuthorization = false
    private var assetFetch: Task<Void, Never>?
    private var assetOrder: Task<Void, Never>?
    private var libraryResult: PHFetchResult<PHAsset>?
    private var recentSave: Task<Void, Never>?
    private var newest: [RecentCandidate] = []
    private var thumbnails: [String: RecentPhoto] = [:]
    private var encoding: Set<RecentCandidate> = []
    private var refreshAfterFetch = false
    private var defersLibraryUpdates = false
    private var deferredLibraryResult: PHFetchResult<PHAsset>?
    private var deferredInsertions: [PHAsset]?
    private var libraryAssets = PhotoAssets()
    private var confirmedArrivals: [String: PHAsset] = [:]
    private var arrivalRevision = 0
    private(set) var recentCapacity = 27

    override init() {
        super.init()
        guard authorization == .authorized else {
            Task { await RecentPhotoDisk.shared.remove() }
            return
        }
        // The first gallery frame needs the saved window before the scene becomes active.
        let cached = RecentPhotoDisk.read()
        recent = cached
        thumbnails = Dictionary(cached.thumbnails.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
    }

    deinit {
        if observing { PHPhotoLibrary.shared().unregisterChangeObserver(self) }
    }

    func refresh(force: Bool = false) {
        let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        let accessChanged = current != authorization
        if force || accessChanged {
            invalidateArrivalLookups()
            assetOrder?.cancel()
            deferredLibraryResult = nil
            deferredInsertions = nil
        }
        if accessChanged {
            authorization = current
            assetFetch?.cancel()
            assetFetch = nil
            libraryResult = nil
            libraryAssets = PhotoAssets()
            confirmedArrivals = [:]
            recentSave?.cancel()
            newest = []
            thumbnails = [:]
            encoding = []
            refreshAfterFetch = false
            if assets.result != nil { assets = PhotoAssets() }
            if !recent.thumbnails.isEmpty { recent = RecentPhotos() }
            if current != .authorized { Task { await RecentPhotoDisk.shared.remove() } }
        }
        guard current == .authorized || current == .limited else {
            return
        }
        if !observing {
            PHPhotoLibrary.shared().register(self)
            observing = true
        }
        if assetFetch != nil {
            if force { refreshAfterFetch = true }
            return
        }
        guard force || libraryResult == nil else { return }
        fetchAssets()
    }

    func reload() async {
        refresh(force: true)
        while !Task.isCancelled, let fetch = assetFetch {
            await fetch.value
        }
        // A PhotoKit change may replace the sort while the caller is waiting for the new assets.
        while !Task.isCancelled, let order = assetOrder {
            await order.value
            if order == assetOrder { break }
        }
    }

    private func fetchAssets() {
        assetFetch = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                let options = PHFetchOptions()
                options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
                options.predicate = NSPredicate(format: "mediaType IN %@", [PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue])
                return PHAsset.fetchAssets(with: options)
            }.value
            guard !Task.isCancelled, let self else { return }
            self.assetFetch = nil
            if self.refreshAfterFetch {
                // This fetch predates a refresh or a change, including a Limited selection edit.
                self.refreshAfterFetch = false
                self.fetchAssets()
            } else {
                self.updateAssets(result)
            }
        }
    }

    private func updateAssets(_ result: PHFetchResult<PHAsset>, insertions: [PHAsset]? = nil) {
        let incremental = libraryResult === libraryAssets.result || deferredLibraryResult != nil
        libraryResult = result
        let additions = incremental ? insertions : nil
        if defersLibraryUpdates, libraryAssets.result != nil {
            if deferredLibraryResult == nil {
                deferredInsertions = additions
            } else if let additions {
                deferredInsertions?.append(contentsOf: additions)
            } else {
                deferredInsertions = nil
            }
            deferredLibraryResult = result
            return
        }
        apply(result, inserting: additions)
    }

    private func apply(_ result: PHFetchResult<PHAsset>, inserting additions: [PHAsset]?) {
        assetOrder?.cancel()
        if let additions, additions.count <= PortalFilePreview.maxStackItems, libraryAssets.result != nil,
           libraryAssets.count + additions.count == result.count {
            var updated = libraryAssets
            updated.insert(additions, authoritativeResult: result)
            show(updated)
            return
        }
        assetOrder = Task { [weak self] in
            let sort = Task.detached(priority: .userInitiated) { PhotoAssets(ordered: result) }
            let ordered = await withTaskCancellationHandler { await sort.value } onCancel: { sort.cancel() }
            guard !Task.isCancelled else { return }
            self?.show(ordered)
        }
    }

    func deferLibraryUpdates(_ shouldDefer: Bool) {
        defersLibraryUpdates = shouldDefer
        guard !shouldDefer, let result = deferredLibraryResult else { return }
        let additions = deferredInsertions
        deferredLibraryResult = nil
        deferredInsertions = nil
        apply(result, inserting: additions)
    }

    // The receipt already identifies committed assets. PhotoKit can return these IDs
    // before it delivers the corresponding library-wide change notification.
    func resolveArrivals(_ ids: Set<String>) async {
        refresh()
        guard ids.contains(where: { libraryAssets.index(for: $0) == nil }) else { return }
        if authorization == .limited {
            // Limited membership can change without an authorization status change.
            // Display only the authoritative library snapshot, including newly saved photos.
            refresh(force: true)
            return
        }
        for delay in [0, 65, 150, 300] {
            if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
            guard !Task.isCancelled, authorization == .authorized else { return }
            let revision = arrivalRevision
            guard ids.contains(where: { libraryAssets.index(for: $0) == nil }) else { return }
            let missing = ids.filter { libraryAssets.index(for: $0) == nil && confirmedArrivals[$0] == nil }
            // A change may invalidate a provisional receipt before the canonical
            // snapshot arrives. Keep the short retry window open for that case.
            guard !missing.isEmpty else { continue }
            let found = await Task.detached(priority: .userInitiated) {
                let fetched = PHAsset.fetchAssets(withLocalIdentifiers: Array(missing), options: nil)
                return fetched.objects(at: IndexSet(integersIn: 0..<fetched.count))
            }.value
            guard !Task.isCancelled, PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { return }
            guard revision == arrivalRevision else { continue }
            let additions = found.filter { libraryAssets.index(for: $0.localIdentifier) == nil
                && confirmedArrivals[$0.localIdentifier] == nil }
            for asset in additions { confirmedArrivals[asset.localIdentifier] = asset }
            if !additions.isEmpty, libraryAssets.result != nil { show(libraryAssets) }
        }
    }

    private func invalidateArrivalLookups() {
        arrivalRevision &+= 1
        guard !confirmedArrivals.isEmpty else { return }
        confirmedArrivals.removeAll()
        show(libraryAssets)
    }

    private func show(_ ordered: PhotoAssets) {
        libraryAssets = ordered
        confirmedArrivals = confirmedArrivals.filter { ordered.index(for: $0.key) == nil }
        var visible = ordered
        if !confirmedArrivals.isEmpty {
            visible.insert(Array(confirmedArrivals.values))
            // A provisional subset cannot define the last slot if a tie awaits PhotoKit.
            if confirmedArrivals.keys.contains(where: { visible.index(for: $0) == nil }) { visible = ordered }
        }
        if authorization == .authorized {
            updateRecentCandidates(from: visible)
        }
        assets = visible
    }

    func setRecentCapacity(_ capacity: Int) {
        guard recentCapacity != capacity else { return }
        recentCapacity = capacity
        if authorization == .authorized, assets.result != nil { updateRecentCandidates(from: assets) }
    }

    private func updateRecentCandidates(from assets: PhotoAssets) {
        newest = assets.suffix(recentCapacity).map(RecentCandidate.init)
        thumbnails = thumbnails.filter { id, thumbnail in
            newest.contains(RecentCandidate(id: id, modified: thumbnail.record.modified))
        }
        saveRecentSoon()
    }

    func needsRecentThumbnail(for asset: PHAsset, atPixels pixels: Int) -> Bool {
        let candidate = RecentCandidate(asset)
        guard authorization == .authorized, newest.contains(candidate), !encoding.contains(candidate) else { return false }
        return (thumbnails[candidate.id]?.record.requestedPixels ?? 0) < pixels
    }

    func cachedThumbnail(for asset: PHAsset, atPixels pixels: Int = 0) -> UIImage? {
        guard let cached = thumbnails[asset.localIdentifier],
              cached.record.modified == asset.modificationDate,
              (cached.record.requestedPixels ?? 0) >= pixels else { return nil }
        return cached.image
    }

    func cacheThumbnail(_ image: UIImage, for asset: PHAsset, atPixels pixels: Int) {
        let candidate = RecentCandidate(asset)
        guard needsRecentThumbnail(for: asset, atPixels: pixels),
              encoding.insert(candidate).inserted else { return }
        Task { [weak self] in
            let record = await Task.detached(priority: .utility) { () -> RecentPhoto? in
                let width = image.size.width * image.scale
                let height = image.size.height * image.scale
                let limit = CGFloat(max(660, pixels))
                let factor = limit / max(1, width, height)
                let thumbnail = factor < 1
                    ? image.preparingThumbnail(of: CGSize(width: width * factor, height: height * factor)) ?? image
                    : image
                let hasAlpha = thumbnail.cgImage.map(PortalFilePreview.hasAlpha) == true
                let data = hasAlpha ? thumbnail.pngData() : thumbnail.jpegData(compressionQuality: 0.84)
                guard let data else { return nil }
                let entry = RecentPhoto.Record(id: candidate.id, modified: candidate.modified, data: data,
                                               requestedPixels: pixels)
                return RecentPhoto(record: entry, image: thumbnail)
            }.value
            guard let self else { return }
            self.encoding.remove(candidate)
            guard let record, self.needsRecentThumbnail(for: asset, atPixels: pixels) else { return }
            self.thumbnails[candidate.id] = record
            self.saveRecentSoon()
        }
    }

    private func saveRecentSoon() {
        recentSave?.cancel()
        recentSave = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            guard let self else { return }
            // Save any available final thumbnails. The cold screen only uses a complete recent window.
            let ordered = self.newest.compactMap { self.thumbnails[$0.id] }
            let updated = RecentPhotos(thumbnails: ordered, assetCount: self.assets.count)
            guard self.recent.snapshot != updated.snapshot else { return }
            self.recent = updated
            await RecentPhotoDisk.shared.save(updated.snapshot)
        }
    }

    private struct RecentCandidate: Hashable {
        let id: String
        let modified: Date?

        init(id: String, modified: Date?) {
            self.id = id
            self.modified = modified
        }

        init(_ asset: PHAsset) {
            self.init(id: asset.localIdentifier, modified: asset.modificationDate)
        }
    }

    func deleteFromLibrary(_ identifiers: [String]) async throws {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            throw GalleryDeletionError.noAccess
        }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        guard !identifiers.isEmpty, assets.count == identifiers.count else {
            throw GalleryDeletionError.unavailable
        }
        for index in 0..<assets.count {
            let asset = assets.object(at: index)
            guard asset.sourceType.contains(.typeUserLibrary), asset.canPerform(.delete) else {
                throw GalleryDeletionError.unsupported
            }
        }
        // A single transaction prompts for the entire stack, including under Limited access.
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(assets)
        }
    }

    private enum GalleryDeletionError: LocalizedError {
        case noAccess, unavailable, unsupported

        var errorDescription: String? {
            switch self {
            case .noAccess: String(localized: "Photos access is required to delete these items.")
            case .unavailable: String(localized: "One or more items are no longer available in Photos.")
            case .unsupported: String(localized: "Photos can’t move every item in this selection to Recently Deleted.")
            }
        }
    }

    func requestAccess() async {
        guard authorization == .notDetermined, !requestingAuthorization else { return }
        requestingAuthorization = true
        defer { requestingAuthorization = false }
        await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        refresh()
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.invalidateArrivalLookups()
            self.refresh()
            if self.assetFetch != nil {
                self.assetOrder?.cancel()
                self.deferredLibraryResult = nil
                self.deferredInsertions = nil
                self.refreshAfterFetch = true
                return
            }
            guard let result = self.libraryResult,
                  let changes = changeInstance.changeDetails(for: result) else { return }
            // Edits, removals and non-incremental permission changes need the full
            // authoritative ordering. An ordinary save supplies its inserted assets.
            let insertsOnly = changes.hasIncrementalChanges && !changes.hasMoves
                && (changes.removedIndexes?.isEmpty ?? true) && (changes.changedIndexes?.isEmpty ?? true)
            let smallInsertion = insertsOnly && (changes.insertedIndexes?.count ?? 0) <= PortalFilePreview.maxStackItems
            self.updateAssets(changes.fetchResultAfterChanges,
                              insertions: smallInsertion ? changes.insertedObjects : nil)
        }
    }

    enum ImportError: LocalizedError {
        case permissionDenied, unsupportedFormat, pendingConfirmation

        var errorDescription: String? {
            switch self {
            case .permissionDenied: String(localized: "Allow Portal to add photos in Settings.")
            case .unsupportedFormat: String(localized: "This image couldn’t be saved to Photos.")
            case .pendingConfirmation: String(localized: "Allow Photos access so Portal can verify whether the photo was already saved.")
            }
        }
    }

    func saveCapture(_ capture: PortalCapture, identifyingWith identifier: OSAllocatedUnfairLock<String?>) async throws -> String {
        if let previous = await CameraDraftDisk.shared.pendingAsset(for: capture.id) {
            if PHAsset.fetchAssets(withLocalIdentifiers: [previous], options: nil).firstObject != nil {
                identifier.withLock { $0 = previous }
                return previous
            }
            guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else {
                throw ImportError.pendingConfirmation
            }
        }
        var status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .notDetermined { status = await PHPhotoLibrary.requestAuthorization(for: .addOnly) }
        guard status == .authorized || status == .limited else { throw ImportError.permissionDenied }
        try Task.checkCancellation()
        identifier.withLock { $0 = nil }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetChangeRequest.creationRequestForAsset(from: capture.image)
                if let assetID = request.placeholderForCreatedAsset?.localIdentifier {
                    identifier.withLock { $0 = assetID }
                    CameraDraftDisk.recordPendingAsset(assetID, for: capture.id)
                }
            }
        } catch {
            await CameraDraftDisk.shared.clearPendingAsset(for: capture.id)
            throw error
        }
        guard let assetID = identifier.withLock({ $0 }) else { throw ImportError.unsupportedFormat }
        return assetID
    }

    static func importTrialCube(at artwork: URL) async throws -> String {
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
            _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        try Task.checkCancellation()
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let staged = directory.appending(path: artwork.lastPathComponent)
        try FileManager.default.copyItem(at: artwork, to: staged)
        guard let assetID = try await importMediaIfNeeded(at: staged, named: artwork.lastPathComponent) else {
            throw ImportError.unsupportedFormat
        }
        return assetID
    }

    static func importMediaIfNeeded(at url: URL, named filename: String) async throws -> String? {
        let namedType = PortalFilePreview.photosMediaType(named: filename)
        let isVideo = PortalFilePreview.isVideo(namedType)
        guard let type = isVideo ? namedType : PortalFilePreview.imageType(at: url, named: filename),
              let fileExtension = type.preferredFilenameExtension else { return nil }

        // Give PhotoKit a typed URL while retaining the original .part for a Files fallback.
        let resourceURL = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(fileExtension)
        try FileManager.default.linkItem(at: url, to: resourceURL)
        defer { try? FileManager.default.removeItem(at: resourceURL) }
        if isVideo {
            let asset = AVURLAsset(url: resourceURL)
            guard (try? await asset.load(.isPlayable)) == true,
                  (try? await asset.loadTracks(withMediaType: .video).isEmpty) == false else {
                try Task.checkCancellation()
                return nil
            }
        }

        guard PortalLink.hasPhonePhotoAccess else { throw ImportError.permissionDenied }
        var status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .notDetermined { status = await PHPhotoLibrary.requestAuthorization(for: .addOnly) }
        try Task.checkCancellation()
        guard PortalLink.hasPhonePhotoAccess, status == .authorized || status == .limited else {
            throw ImportError.permissionDenied
        }

        let identifier = OSAllocatedUnfairLock(initialState: String?.none)
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = filename
                options.shouldMoveFile = true
                if #available(iOS 26, *) {
                    options.contentType = type
                } else {
                    options.uniformTypeIdentifier = type.identifier
                }
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: isVideo ? .video : .photo, fileURL: resourceURL, options: options)
                identifier.withLock { $0 = request.placeholderForCreatedAsset?.localIdentifier }
            }
        } catch let error as PHPhotosError where error.code == .accessUserDenied || error.code == .accessRestricted {
            throw ImportError.permissionDenied
        }
        guard let assetID = identifier.withLock({ $0 }) else { throw ImportError.unsupportedFormat }
        return assetID
    }

    func send(_ assets: [PHAsset], previewIDs: [UUID], through link: PortalLink,
              acknowledge: PhoneOutgoingTransfer.AcknowledgeItem) async throws -> TimeInterval? {
        guard link.status == .connected else { throw FileTransferError.disconnected }
        guard link.supportsPhotoTransfer, assets.count == 1 || link.supportsBatches else { throw FileTransferError.updateMac }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let resources = try assets.map { asset in
            guard let resource = asset.originalMediaResource else { throw FileTransferError.readFailed }
            return resource
        }
        let staged = resources.indices.map { directory.appendingPathComponent(String($0)) }
        try await stageOriginals(resources, at: staged)
        var confirmation: TimeInterval?
        for (index, url) in staged.enumerated() {
            try Task.checkCancellation()
            let id = previewIDs.indices.contains(index) ? previewIDs[index] : nil
            confirmation = try await link.sendPhoto(at: url, named: resources[index].originalFilename,
                                                    final: index == staged.count - 1, previewID: id)
            if let id { acknowledge(id, confirmation) }
        }
        return confirmation
    }

    private func stageOriginals(_ resources: [PHAssetResource], at urls: [URL]) async throws {
        // Finish preflight for the complete batch before the first header, including a potentially slow iCloud original.
        // The receiver otherwise sees a gap between ACK and the next header and can time out.
        let workers = min(3, resources.count)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for worker in 0..<workers {
                group.addTask {
                    let options = PHAssetResourceRequestOptions()
                    options.isNetworkAccessAllowed = true
                    for index in stride(from: worker, to: resources.count, by: workers) {
                        do {
                            try await PhotoResourceWriter.write(resources[index], to: urls[index], options: options)
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            throw FileTransferError.readFailed
                        }
                    }
                }
            }
            for try await _ in group {}
        }
    }
}

private final class PhotoResourceWriter: @unchecked Sendable {
    private struct Reading {
        var request: PHAssetResourceDataRequestID?
        var result: Result<Void, Error>?
        var continuation: CheckedContinuation<Void, Error>?
        var cancelOnAssignment = false
    }

    private let manager = PHAssetResourceManager.default()
    private let reading = OSAllocatedUnfairLock(initialState: Reading())
    private let output: FileHandle

    private init(output: FileHandle) { self.output = output }

    static func write(_ resource: PHAssetResource, to url: URL, options: PHAssetResourceRequestOptions) async throws {
        try Task.checkCancellation()
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw FileTransferError.readFailed }
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        let writer = PhotoResourceWriter(output: output)
        try await withTaskCancellationHandler {
            try await writer.read(resource, options: options)
        } onCancel: {
            writer.finish(.failure(CancellationError()), cancelRequest: true)
        }
    }

    private func read(_ resource: PHAssetResource, options: PHAssetResourceRequestOptions) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let completed = reading.withLock { state in
                if state.result == nil { state.continuation = continuation }
                return state.result
            }
            if let completed {
                continuation.resume(with: completed)
                return
            }
            let request = manager.requestData(for: resource, options: options, dataReceivedHandler: append) { error in
                self.finish(error.map(Result.failure) ?? .success(()))
            }
            let cancelled = reading.withLock { state in
                if state.result == nil { state.request = request }
                return state.cancelOnAssignment
            }
            if cancelled { manager.cancelDataRequest(request) }
        }
    }

    private func append(_ bytes: Data) {
        do {
            try reading.withLock { state in
                if state.result == nil { try output.write(contentsOf: bytes) }
            }
        } catch {
            finish(.failure(error), cancelRequest: true)
        }
    }

    private func finish(_ result: Result<Void, Error>, cancelRequest: Bool = false) {
        let (continuation, request) = reading.withLock { state -> (CheckedContinuation<Void, Error>?, PHAssetResourceDataRequestID?) in
            guard state.result == nil else { return (nil, nil) }
            state.result = result
            state.cancelOnAssignment = cancelRequest
            let continuation = state.continuation
            state.continuation = nil
            return (continuation, state.request)
        }
        continuation?.resume(with: result)
        if cancelRequest, let request { manager.cancelDataRequest(request) }
    }
}

struct RecentPhoto: Identifiable {
    struct Record: Codable, Equatable {
        let id: String
        let modified: Date?
        let data: Data
        var requestedPixels: Int? = nil
    }

    let record: Record
    let image: UIImage
    var id: String { record.id }
}

struct RecentPhotos {
    static let currentFormat = 3

    struct Snapshot: Codable, Equatable {
        var format: Int?
        var assetCount: Int?
        let records: [RecentPhoto.Record]
    }

    var thumbnails: [RecentPhoto] = []
    var assetCount: Int?
    var snapshot: Snapshot {
        Snapshot(format: Self.currentFormat, assetCount: assetCount, records: thumbnails.map(\.record))
    }

    func completeThumbnails(capacity: Int, pixels: Int) -> [RecentPhoto]? {
        guard let assetCount, assetCount > 0 else { return nil }
        let count = min(assetCount, capacity)
        // An incomplete window has no reliable mapping from the last row to the preceding ones.
        guard thumbnails.count == count,
              thumbnails.allSatisfy({ ($0.record.requestedPixels ?? 0) >= pixels }) else { return nil }
        return thumbnails
    }
}

private actor RecentPhotoDisk {
    static let shared = RecentPhotoDisk()

    private static var url: URL {
        URL.cachesDirectory.appending(path: "PortalEdgeRecentPhotosByAddedDate.plist")
    }

    static func read() -> RecentPhotos {
        guard let data = try? Data(contentsOf: url),
              let snapshot = try? PropertyListDecoder().decode(RecentPhotos.Snapshot.self, from: data),
              snapshot.format == RecentPhotos.currentFormat else {
            return RecentPhotos()
        }
        var thumbnails: [RecentPhoto] = []
        for record in snapshot.records {
            guard let image = UIImage(data: record.data) else { continue }
            thumbnails.append(RecentPhoto(record: record, image: image))
        }
        return RecentPhotos(thumbnails: thumbnails, assetCount: snapshot.assetCount)
    }

    func save(_ snapshot: RecentPhotos.Snapshot) {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized,
              let data = try? PropertyListEncoder().encode(snapshot) else { return }
        try? data.write(to: Self.url, options: [.atomic, .completeFileProtection])
    }

    func remove() {
        try? FileManager.default.removeItem(at: Self.url)
    }
}

actor CameraDraftDisk {
    static let shared = CameraDraftDisk()

    private struct Record: Codable {
        let id: UUID
        let jpeg: Data
    }

    private static let directory = URL.applicationSupportDirectory.appending(path: "PortalEdgeCameraDrafts")
    private let legacyURL = URL.applicationSupportDirectory.appending(path: "PortalEdgeCameraDraft.plist")

    private func record(at url: URL) -> Record? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? PropertyListDecoder().decode(Record.self, from: data)
    }

    private func captureURL(_ id: UUID) -> URL {
        Self.directory.appending(path: id.uuidString).appendingPathExtension("plist")
    }

    private static func assetURL(_ id: UUID) -> URL {
        directory.appending(path: id.uuidString).appendingPathExtension("asset")
    }

    func restorePending() -> [PortalCapture] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: Self.directory, includingPropertiesForKeys: nil)) ?? []
        var restored: Set<UUID> = []
        return ([legacyURL] + urls.filter { $0.pathExtension == "plist" }).compactMap { url in
            guard let record = record(at: url), restored.insert(record.id).inserted,
                  let image = UIImage(data: record.jpeg) else { return nil }
            return PortalCapture(id: record.id, image: image)
        }
    }

    func store(_ capture: PortalCapture) throws {
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        let url = captureURL(capture.id)
        guard record(at: legacyURL)?.id != capture.id, !FileManager.default.fileExists(atPath: url.path) else { return }
        guard let jpeg = capture.image.jpegData(compressionQuality: 0.96) else {
            throw PortalPhotos.ImportError.unsupportedFormat
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(Record(id: capture.id, jpeg: jpeg)).write(to: url, options: .atomic)
    }

    static func recordPendingAsset(_ identifier: String, for id: UUID) {
        // A placeholder ID is stable across the commit. Keep it for recovery if the app exits during the save.
        try? Data(identifier.utf8).write(to: assetURL(id), options: .atomic)
    }

    func pendingAsset(for id: UUID) -> String? {
        try? String(contentsOf: Self.assetURL(id), encoding: .utf8)
    }

    func clearPendingAsset(for id: UUID) {
        try? FileManager.default.removeItem(at: Self.assetURL(id))
    }

    func discard(_ id: UUID) {
        if record(at: legacyURL)?.id == id { try? FileManager.default.removeItem(at: legacyURL) }
        try? FileManager.default.removeItem(at: captureURL(id))
        clearPendingAsset(for: id)
    }
}

struct PhotoAssets: RandomAccessCollection {
    private(set) var result: PHFetchResult<PHAsset>?
    private(set) var revision = UUID()
    private(set) var identifiers: [String] = []
    private var ordered: [PHAsset]?
    private var extraAssets: [String: PHAsset] = [:]
    private var indicesByID: [String: Int] = [:]

    init() {}

    init(ordered result: PHFetchResult<PHAsset>) {
        self.result = result
        if #available(iOS 26, *) {
            // The underlying fetch is in creation order. Preserve it on equal added dates.
            var dated: [(asset: PHAsset, date: Date)] = []
            dated.reserveCapacity(result.count)
            for index in 0..<result.count {
                guard !Task.isCancelled else { return }
                let asset = result.object(at: index)
                dated.append((asset, Self.orderDate(asset)))
            }
            ordered = dated.sorted { $0.date < $1.date }.map(\.asset)
        }
        identifiers.reserveCapacity(result.count)
        indicesByID.reserveCapacity(result.count)
        for index in 0..<result.count {
            guard !Task.isCancelled else { return }
            let asset = ordered?[index] ?? result.object(at: index)
            identifiers.append(asset.localIdentifier)
            indicesByID[asset.localIdentifier] = index
        }
    }

    private static func orderDate(_ asset: PHAsset) -> Date {
        if #available(iOS 26, *), let added = asset.addedDate { return added }
        return asset.creationDate ?? .distantPast
    }

    mutating func insert(_ additions: [PHAsset], authoritativeResult: PHFetchResult<PHAsset>? = nil) {
        for asset in additions where indicesByID[asset.localIdentifier] == nil {
            let date = Self.orderDate(asset)
            let created = asset.creationDate ?? .distantPast
            var lower = 0
            var upper = count
            var ambiguous = false
            while lower < upper {
                let mid = lower + (upper - lower) / 2
                let other = self[mid]
                let otherDate = Self.orderDate(other)
                let before: Bool
                if date != otherDate {
                    before = date < otherDate
                } else if let authoritativeResult {
                    before = authoritativeResult.index(of: asset) < authoritativeResult.index(of: other)
                } else if created != (other.creationDate ?? .distantPast) {
                    before = created < (other.creationDate ?? .distantPast)
                } else {
                    // Only the authoritative PhotoKit fetch can break this tie.
                    ambiguous = true
                    break
                }
                if before { upper = mid } else { lower = mid + 1 }
            }
            guard !ambiguous else { continue }
            if ordered == nil { extraAssets[asset.localIdentifier] = asset }
            ordered?.insert(asset, at: lower)
            identifiers.insert(asset.localIdentifier, at: lower)
            for index in lower..<identifiers.count { indicesByID[identifiers[index]] = index }
        }
        if let authoritativeResult {
            result = authoritativeResult
            extraAssets.removeAll()
        }
        revision = UUID()
    }

    var startIndex: Int { 0 }
    var endIndex: Int { identifiers.count }
    subscript(index: Int) -> PHAsset {
        if let ordered { return ordered[index] }
        // Older systems already return creation order. Keep the large fetch lazy and
        // account for the few confirmed arrivals until their actual change is delivered.
        if extraAssets.isEmpty { return result!.object(at: index) }
        if let extra = extraAssets[identifiers[index]] { return extra }
        let preceding = extraAssets.keys.filter { (indicesByID[$0] ?? .max) < index }.count
        return result!.object(at: index - preceding)
    }
    func index(for id: String) -> Int? { indicesByID[id] }
}

extension PHAsset {
    var originalMediaResource: PHAssetResource? {
        let kind: PHAssetResourceType = mediaType == .video ? .video : .photo
        return PHAssetResource.assetResources(for: self).first { $0.type == kind }
    }

    func fitted(in bounds: CGSize) -> CGSize {
        guard pixelWidth > 0, pixelHeight > 0 else { return bounds }
        let ratio = CGFloat(pixelWidth) / CGFloat(pixelHeight)
        let width = min(bounds.width, bounds.height * ratio)
        return CGSize(width: width, height: width / ratio)
    }

    var photoTitle: String {
        if mediaType == .video {
            if let creationDate { return String(localized: "Video, \(creationDate.formatted(date: .abbreviated, time: .shortened))") }
            return String(localized: "Video")
        }
        if let creationDate {
            return String(localized: "Photo, \(creationDate.formatted(date: .abbreviated, time: .shortened))")
        } else {
            return String(localized: "Photo")
        }
    }

    var photoLabel: Text { Text(verbatim: photoTitle) }
}

extension PHAsset {
    var isPNG: Bool {
        guard mediaType == .image, let resource = originalMediaResource else { return false }
        if #available(iOS 26, *) { return resource.contentType.conforms(to: .png) }
        return UTType(resource.uniformTypeIdentifier)?.conforms(to: .png) == true
    }
}

enum PNGPhotoPreview {
    case image(CGImage)
    case unavailable(isInCloud: Bool)
    case unsupported
    case cancelled

    @MainActor static func request(_ asset: PHAsset, using manager: PHImageManager, pixelLimit: Int,
                                   hdr: Bool, network: Bool,
                                   completion: @escaping @MainActor (PNGPhotoPreview) -> Void) -> PHImageRequestID {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = network
        options.preferHDR = true
        options.deliveryMode = .highQualityFormat
        return manager.requestImageDataAndOrientation(for: asset, options: options) { data, _, _, info in
            if info?[PHImageCancelledKey] as? Bool == true {
                Task { @MainActor in completion(.cancelled) }
            } else if let data {
                Task.detached(priority: .userInitiated) {
                    let bitmap = decode(data, pixelLimit: pixelLimit, hdr: hdr)
                    await completion(bitmap.map(Self.image) ?? .unsupported)
                }
            } else {
                let isInCloud = info?[PHImageResultIsInCloudKey] as? Bool == true
                Task { @MainActor in completion(.unavailable(isInCloud: isInCloud)) }
            }
        }
    }

    private nonisolated static func decode(_ data: Data, pixelLimit: Int, hdr: Bool) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) == UTType.png.identifier as CFString else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixelLimit,
            kCGImageSourceDecodeRequest: hdr ? kCGImageSourceDecodeToHDR : kCGImageSourceDecodeToSDR,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }
}

struct LoadedPhoto<Content: View>: View {
    @Environment(\.displayScale) private var displayScale
    let photos: PortalPhotos
    let asset: PHAsset?
    let size: CGSize
    var placeholder: UIImage?
    var onlyHDR = false
    @ViewBuilder let content: (UIImage?) -> Content

    @State private var image: UIImage?
    @State private var request: PHImageRequestID?
    @State private var generation = UUID()

    private var requestSize: CGSize {
        let scale = min(displayScale, 3072 / max(1, max(size.width, size.height)))
        return CGSize(width: ceil(size.width * scale), height: ceil(size.height * scale))
    }

    var body: some View {
        content(image ?? placeholder)
            .onAppear { load() }
            .onChange(of: requestSize) { _, _ in load() }
            .onChange(of: asset?.localIdentifier) { _, _ in
                image = nil
                load()
            }
            .onDisappear(perform: cancel)
    }

    private func load() {
        cancel()
        guard let asset else { return }
        let target = requestSize
        guard target.width > 0, target.height > 0 else { return }
        let token = generation
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.preferHDR = true
        options.targetHDRHeadroom = 0
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast

        if asset.isPNG {
            request = PNGPhotoPreview.request(asset, using: photos.images, pixelLimit: Int(max(target.width, target.height)),
                                              hdr: true, network: true) { preview in
                guard generation == token else { return }
                switch preview {
                case .image(let bitmap):
                    let result = UIImage(cgImage: bitmap)
                    if !onlyHDR || result.isHighDynamicRange { image = result }
                case .unavailable, .unsupported:
                    requestPhoto(asset, target: target, options: options, token: token)
                case .cancelled:
                    break
                }
            }
        } else {
            requestPhoto(asset, target: target, options: options, token: token)
        }
    }

    private func requestPhoto(_ asset: PHAsset, target: CGSize, options: PHImageRequestOptions, token: UUID) {
        request = photos.images.requestImage(for: asset, targetSize: target, contentMode: .aspectFit, options: options) { result, info in
            guard let result, info?[PHImageResultIsDegradedKey] as? Bool != true else { return }
            let display: @Sendable (UIImage) -> Void = { ready in
                DispatchQueue.main.async {
                    guard generation == token, !onlyHDR || ready.isHighDynamicRange else { return }
                    image = ready
                }
            }
            if result.isHighDynamicRange {
                display(result)
            } else {
                result.prepareForDisplay { display($0 ?? result) }
            }
        }
    }

    private func cancel() {
        generation = UUID()
        if let request { photos.images.cancelImageRequest(request) }
        request = nil
    }
}
