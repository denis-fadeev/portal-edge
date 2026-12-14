import Combine
import Foundation
import QuartzCore

@MainActor
final class PhoneOutgoingTransfer: ObservableObject {
    enum Phase: Equatable { case idle, waiting, sending }

    struct Failure: Identifiable {
        let id = UUID()
        let message: String
        let toPhone: Bool
    }

    struct Preview: Identifiable {
        let snapshot: PortalFilePreview
        let source: PortalLink.FileReception.Destination
        let edge: PortalFilePreview.Edge
        let releasedAt: TimeInterval
        let anchorY: CGFloat
        var departures: [UUID: TimeInterval] = [:]
        var finishedDepartures: Set<UUID> = []
        var isInterrupted = false

        var id: UUID { snapshot.id }
        var itemIDs: [UUID] { snapshot.items.isEmpty ? [id] : snapshot.items.map(\.id) }
        var visibleItemIDs: [UUID] {
            itemIDs.filter { !finishedDepartures.contains($0) && (!isInterrupted || departures[$0] != nil) }
        }
    }

    struct Retraction: Identifiable {
        let preview: Preview
        let stackIndices: [UUID: Int]
        let offset: CGSize
        let layoutTime: TimeInterval

        var id: UUID { preview.id }
        var itemIDs: Set<UUID> { Set(stackIndices.keys) }
    }

    typealias AcknowledgeItem = @MainActor (UUID, TimeInterval?) -> Void

    private struct Job {
        let id: UUID
        let link: PortalLink
        let portal: PortalControls
        let location: CGPoint
        let peer: String
        let toPhone: Bool
        let revealTiles: @MainActor (Set<UUID>) -> Void
        let send: @MainActor (AcknowledgeItem) async throws -> TimeInterval?
        let completion: @MainActor (Result<Void, Error>) -> Void
    }

    nonisolated static let stackJoinDuration: TimeInterval = 0.22
    nonisolated static let departureDuration: TimeInterval = 0.26

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var previews: [Preview] = []
    @Published private(set) var retraction: Retraction?
    @Published private(set) var failure: Failure?
    @Published private var backgrounded = false

    private var jobs: [Job] = []
    private var operation: Task<Void, Never>?
    private var interruptedInBackground = false
    private var retractionCleanup: (@MainActor (Set<UUID>) -> Void)?

    var isActive: Bool { phase != .idle }
    var sendsToPhone: Bool { jobs.first?.toPhone == true }

    func hasWork(for link: PortalLink) -> Bool {
        jobs.contains { $0.link === link }
    }

    func isSending(through link: PortalLink) -> Bool {
        phase == .sending && jobs.first?.link === link
    }

    func canCancel(_ id: UUID) -> Bool {
        jobs.contains { $0.id == id }
    }

    func needsPortalWhenRetracting(_ id: UUID, on edge: PortalFilePreview.Edge, through link: PortalLink) -> Bool {
        jobs.contains { $0.link === link && $0.id != id } || previews.contains { preview in
            preview.edge == edge && preview.visibleItemIDs.contains { preview.id != id || preview.departures[$0] != nil }
        }
    }

    func hasPresentation(for edge: PortalFilePreview.Edge) -> Bool {
        previews.contains { $0.edge == edge }
    }

    func departureEnd(for edge: PortalFilePreview.Edge) -> TimeInterval? {
        previews.filter { $0.edge == edge }.flatMap { $0.departures.values }.max()
            .map { $0 + Self.departureDuration }
    }

    @discardableResult
    func start(link: PortalLink, portal: PortalControls, at location: CGPoint, preview: PortalFilePreview?,
               source: PortalLink.FileReception.Destination, toPhone: Bool = false,
               revealTiles: @escaping @MainActor (Set<UUID>) -> Void,
               send: @escaping @MainActor (AcknowledgeItem) async throws -> TimeInterval?,
               completion: @escaping @MainActor (Result<Void, Error>) -> Void) -> Bool {
        guard let peer = link.pairedTransferQueueID, link.status == .connected || link.status == .disconnected else {
            reportFailure(FileTransferError.disconnected, toPhone: toPhone)
            return false
        }

        if jobs.isEmpty { clearFailure() }
        let id = preview?.id ?? UUID()
        jobs.append(Job(id: id, link: link, portal: portal, location: location, peer: peer,
                        toPhone: toPhone, revealTiles: revealTiles, send: send, completion: completion))
        let releasedAt = portal.release()
        if let preview {
            let edge: PortalFilePreview.Edge = toPhone ? .right : .left
            let anchor = previews.first(where: { $0.edge == edge })?.anchorY ?? preview.pose.y
            previews.append(Preview(snapshot: preview, source: source, edge: edge,
                                    releasedAt: releasedAt, anchorY: anchor))
        }
        startNext()
        return true
    }

    func retract(_ id: UUID, stackIndices: [UUID: Int], offset: CGSize, layoutTime: TimeInterval) -> Bool {
        guard retraction == nil, let job = jobs.first(where: { $0.id == id }),
              let preview = previews.first(where: { $0.id == id }) else { return false }
        let returning = stackIndices.filter { preview.departures[$0.key] == nil }
        guard !returning.isEmpty else { return false }
        retractionCleanup = job.revealTiles
        retraction = Retraction(preview: preview, stackIndices: returning, offset: offset, layoutTime: layoutTime)
        cancel(id: id)
        return true
    }

    func finishRetraction(_ id: UUID) {
        guard let retraction, retraction.id == id else { return }
        retractionCleanup?(retraction.itemIDs)
        retractionCleanup = nil
        self.retraction = nil
    }

    func cancel(id: UUID? = nil) {
        guard let first = jobs.first, let index = jobs.firstIndex(where: { $0.id == (id ?? first.id) }) else { return }
        if index == 0, let operation {
            operation.cancel()
        } else {
            cancelPendingJobs(at: [index])
        }
    }

    func cancel(for link: PortalLink, toPhone: Bool) {
        if failure?.toPhone == toPhone { clearFailure() }
        let indices = jobs.indices.filter { jobs[$0].link === link }
        cancelPendingJobs(at: indices.filter { $0 != 0 || operation == nil })
        if indices.first == 0 { operation?.cancel() }
    }

    func reportFailure(_ error: Error, toPhone: Bool = false) {
        failure = Failure(message: error.localizedDescription, toPhone: toPhone)
    }

    func clearFailure() {
        failure = nil
    }

    func appDidEnterBackground() {
        backgrounded = true
        guard phase == .sending, operation?.isCancelled == false else { return }
        interruptedInBackground = true
        operation?.cancel()
    }

    func appDidEnterForeground() {
        backgrounded = false
        startNext()
    }

    private func cancelPendingJobs(at indices: [Int]) {
        for index in indices.reversed() {
            let job = jobs.remove(at: index)
            discardUnsentPreview(for: job.id)
            job.completion(.failure(CancellationError()))
        }
        if jobs.isEmpty { phase = .idle }
    }

    private func startNext() {
        guard operation == nil, let job = jobs.first else { return }
        phase = job.link.status == .connected && !job.link.isTransferring && !backgrounded ? .sending : .waiting
        interruptedInBackground = false
        operation = Task { await run(job) }
    }

    private func run(_ job: Job) async {
        var didStart = false
        var confirmationAt: TimeInterval?
        let result: Result<Void, Error>
        do {
            try Task.checkCancellation()
            if !isAvailable(job) {
                phase = .waiting
                try await waitForAvailability(of: job)
            }
            try Task.checkCancellation()
            guard isAvailable(job) else { throw FileTransferError.disconnected }
            if let snapshot = previews.first(where: { $0.id == job.id })?.snapshot {
                publish(snapshot, through: job.link)
            } else {
                job.link.clearFilePreview()
            }
            phase = .sending
            didStart = true
            job.portal.beginSending(job.location)
            confirmationAt = try await job.send { [weak self] id, receiptAt in
                self?.acknowledge(id, in: job.id, at: receiptAt)
            }
            result = .success(())
        } catch {
            result = .failure(interruptedInBackground ? InterruptedTransfer.background : error)
        }

        jobs.removeFirst()
        switch result {
        case .success:
            if let preview = previews.first(where: { $0.id == job.id }) {
                for id in preview.itemIDs where preview.departures[id] == nil {
                    acknowledge(id, in: job.id, at: confirmationAt)
                }
            }
            job.portal.finish(true, confirmationAt)
        case let .failure(error):
            discardUnsentPreview(for: job.id)
            if didStart { job.portal.finish(false, nil) }
            if interruptedInBackground || (!Task.isCancelled && !(error is CancellationError)) {
                reportFailure(error, toPhone: job.toPhone)
            }
        }
        job.completion(result)
        operation = nil
        if jobs.isEmpty { phase = .idle }
        startNext()
    }

    private func isAvailable(_ job: Job) -> Bool {
        !backgrounded && job.link.pairedTransferQueueID == job.peer &&
            job.link.status == .connected && !job.link.isTransferring
    }

    private func waitForAvailability(of job: Job) async throws {
        let changes = job.link.$status.combineLatest(job.link.$isTransferring, $backgrounded)
        for await _ in changes.values {
            try Task.checkCancellation()
            guard job.link.pairedTransferQueueID == job.peer else { throw FileTransferError.disconnected }
            if isAvailable(job) { return }
        }
        try Task.checkCancellation()
        throw FileTransferError.disconnected
    }

    private func acknowledge(_ id: UUID, in groupID: UUID, at receiptAt: TimeInterval?) {
        guard let index = previews.firstIndex(where: { $0.id == groupID }),
              previews[index].itemIDs.contains(id), previews[index].departures[id] == nil else { return }
        let now = CACurrentMediaTime()
        let edge = previews[index].edge
        let previous = previews.filter { $0.edge == edge }.flatMap { $0.departures.values }.max() ?? 0
        let startsAt = max(now, receiptAt ?? now, previews[index].releasedAt + Self.stackJoinDuration, previous + 0.08)
        previews[index].departures[id] = startsAt
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, startsAt + Self.departureDuration - CACurrentMediaTime())))
            self?.removeDepartedItem(id, in: groupID)
        }
    }

    private func removeDepartedItem(_ id: UUID, in groupID: UUID) {
        guard let index = previews.firstIndex(where: { $0.id == groupID }) else { return }
        previews[index].finishedDepartures.insert(id)
        if previews[index].visibleItemIDs.isEmpty { previews.remove(at: index) }
    }

    private func discardUnsentPreview(for id: UUID) {
        // A partial batch may already have acknowledged cards in flight.
        guard let index = previews.firstIndex(where: { $0.id == id }) else { return }
        previews[index].isInterrupted = true
        if previews[index].visibleItemIDs.isEmpty { previews.remove(at: index) }
    }

    private func publish(_ snapshot: PortalFilePreview, through link: PortalLink) {
        guard link.canPreviewFiles else { return }
        if link.localFilePreview?.id != snapshot.id {
            link.trackFilePreview(id: snapshot.id, pose: snapshot.pose)
        }
        link.setFilePreviewImage(snapshot.image, for: snapshot.id)
        link.setFilePreviewItems(snapshot.items, for: snapshot.id)
        for item in snapshot.items {
            link.setFilePreviewItemImage(item.image, itemID: item.id, for: snapshot.id)
        }
    }

    private enum InterruptedTransfer: LocalizedError {
        case background

        var errorDescription: String? {
            "The transfer stopped when Portal went into the background."
        }
    }
}
