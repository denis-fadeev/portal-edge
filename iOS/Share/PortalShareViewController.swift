import Combine
import QuartzCore
import SwiftUI
import UIKit

@MainActor
final class PortalShareViewController: UIViewController {
    private var session: PortalShareSession?
    private var hostBackground: AnyCancellable?

    override func viewDidLoad() {
        super.viewDidLoad()
        guard let extensionContext else { return }
        let session = PortalShareSession(context: extensionContext)
        self.session = session
        let host = UIHostingController(rootView: PortalShareView(session: session))
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        host.didMove(toParent: self)
        preferredContentSize = CGSize(width: 420, height: 410)
        hostBackground = NotificationCenter.default.publisher(for: .NSExtensionHostDidEnterBackground)
            .sink { [weak session] _ in Task { @MainActor in session?.cancel() } }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        session?.start()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        session?.cancel()
    }
}

@MainActor
final class PortalShareSession: ObservableObject {
    enum Phase: Equatable { case preparing, ready, sending, confirmed, leaving, transferFailed, failed(String) }
    enum Route: Equatable { case unpaired, looking, ready(String), unavailable(String) }

    @Published private(set) var phase = Phase.preparing
    @Published private(set) var route = Route.looking
    @Published private(set) var files: [PortalSharePayload.File] = []
    @Published private(set) var previewImage: CGImage?
    @Published private(set) var sentCount = 0
    @Published private(set) var sentPercent: Int?
    private(set) var sendingStartedAt: TimeInterval?

    private weak var context: NSExtensionContext?
    private var payload: PortalSharePayload?
    private let link = PortalLink(role: .phone, sharingOnly: true)
    private var linkUpdates: AnyCancellable?
    private var preparation: Task<Void, Never>?
    private var preparationDeadline: Task<Void, Never>?
    private var connectionDeadline: Task<Void, Never>?
    private var scheduledSend: Task<Void, Never>?
    private var transfer: Task<Void, Never>?
    private var confirmation: Task<Void, Never>?
    private var started = false
    private var didStartTransfer = false
    private var finished = false

    init(context: NSExtensionContext) {
        self.context = context
        linkUpdates = link.$status.combineLatest(link.$shareDestinationName).sink { [weak self] status, name in
            self?.handleLink(status, name: name)
        }
    }

    private var canScheduleSend: Bool {
        guard !finished, !didStartTransfer, phase == .ready, case .ready = route else { return false }
        return true
    }

    func start() {
        guard !started, !finished, let context else { return }
        started = true
        guard checkPhotoAccess() else { return }
        let input = context.inputItems
        preparation = Task {
            do {
                let payload = try await PortalSharePayload.receive(input)
                try Task.checkCancellation()
                self.payload = payload
                files = payload.files
                phase = .ready
                preparationDeadline?.cancel()
                scheduleSendIfReady()
                let thumbnail = await payload.leadingThumbnail()
                if !Task.isCancelled, !finished { previewImage = thumbnail }
            } catch is CancellationError {
                return
            } catch {
                let message = (error as? LocalizedError)?.errorDescription
                    ?? String(localized: "The shared items couldn’t be opened.")
                phase = .failed(message)
                preparationDeadline?.cancel()
                connectionDeadline?.cancel()
                link.setActive(false)
            }
        }
        preparationDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            guard let self, phase == .preparing else { return }
            preparation?.cancel()
            phase = .failed(String(localized: "The shared items didn’t finish loading."))
            connectionDeadline?.cancel()
            link.setActive(false)
        }
        connect()
    }

    func retry() {
        guard !finished, !didStartTransfer, case .unavailable = route else { return }
        connect()
    }

    private func checkPhotoAccess() -> Bool {
        guard PortalLink.hasPhonePhotoAccess else {
            cancelScheduledSend()
            connectionDeadline?.cancel()
            phase = .failed(String(localized: "Allow Photos access in Portal before sharing."))
            link.setActive(false)
            return false
        }
        return true
    }

    private func connect() {
        guard checkPhotoAccess() else { return }
        cancelScheduledSend()
        connectionDeadline?.cancel()
        link.setActive(false)
        link.clearIssue()
        route = .looking
        link.setActive(true)
        guard link.pairedTransferQueueID != nil else {
            route = .unpaired
            link.setActive(false)
            return
        }
        if route == .looking { waitForMac() }
    }

    private func waitForMac() {
        connectionDeadline?.cancel()
        connectionDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            guard let self, route == .looking else { return }
            let message: String
            if link.issue != nil {
                message = String(localized: "Allow local network access for Portal in iPhone Settings, then share again.")
            } else if link.foundSharePeer {
                message = String(localized: "Your Mac was found. Reopen Portal on your Mac, then tap Retry.")
            } else {
                message = String(localized: "Open Portal on both devices. Once they’re connected, share again.")
            }
            route = .unavailable(message)
            link.setActive(false)
        }
    }

    private func handleLink(_ status: PortalLink.Status, name: String?) {
        guard started, !finished, !didStartTransfer, phase == .preparing || phase == .ready else { return }
        if case .unavailable = route { return }
        if status == .connected, let name {
            connectionDeadline?.cancel()
            route = .ready(name)
            scheduleSendIfReady()
        } else if status == .unpaired, link.pairedTransferQueueID == nil, route == .looking {
            connectionDeadline?.cancel()
            route = .unpaired
        } else if case .ready = route {
            cancelScheduledSend()
            route = .looking
            waitForMac()
        }
    }

    private func scheduleSendIfReady() {
        guard canScheduleSend, scheduledSend == nil else { return }
        scheduledSend = Task { [weak self] in
            // Let the published route settle and give the preview its first frames.
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            guard let self else { return }
            scheduledSend = nil
            sendIfReady()
        }
    }

    private func cancelScheduledSend() {
        scheduledSend?.cancel()
        scheduledSend = nil
    }

    private func sendIfReady() {
        guard canScheduleSend, checkPhotoAccess(), link.status == .connected, link.shareDestinationName != nil, let payload else { return }
        didStartTransfer = true
        sendingStartedAt = CACurrentMediaTime()
        let fileSizes = payload.files.compactMap(\.byteCount)
        // An empty file earns one unit when its receipt arrives.
        let total = fileSizes.count == payload.files.count ? fileSizes.reduce(0.0) { $0 + Double(max(1, $1)) } : 0
        updateProgress(processed: 0, total: total)
        phase = .sending
        transfer = Task {
            var confirmedUnits = 0.0
            do {
                for (index, file) in payload.files.enumerated() {
                    try Task.checkCancellation()
                    var processed = confirmedUnits
                    _ = try await link.sendPhoneFile(at: file.url, named: file.url.lastPathComponent,
                                                     final: index == payload.files.count - 1) { count in
                        processed += Double(count)
                        self.updateProgress(processed: processed, total: total)
                    }
                    sentCount = index + 1
                    confirmedUnits += Double(max(1, file.byteCount ?? 0))
                    updateProgress(processed: confirmedUnits, total: total)
                }
            } catch {
                // A disconnected Mac may already have saved the item whose receipt was lost.
            }
            guard !finished else { return }
            transfer = nil
            link.abortOutgoingBatch()
            if sentCount == payload.files.count {
                showConfirmation()
            } else {
                phase = .transferFailed
                link.setActive(false)
            }
        }
    }

    private func updateProgress(processed: Double, total: Double) {
        guard total > 0 else { return }
        // Network.framework has consumed these bytes. Only the Mac can confirm a save.
        let percent = Int(min(99, processed / total * 100))
        if sentPercent != percent { sentPercent = percent }
    }

    private func showConfirmation() {
        sentPercent = 100
        phase = .confirmed
        link.setActive(false)
        UIAccessibility.post(notification: .announcement, argument: String(localized: "Received on Mac"))
        confirmation = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
            guard let self, !finished, phase == .confirmed else { return }
            phase = .leaving
        }
    }

    func completeExit() {
        guard phase == .leaving else { return }
        complete()
    }

    func cancel() {
        guard !finished else { return }
        if phase == .confirmed || phase == .leaving {
            complete()
        } else {
            finish()
            context?.cancelRequest(withError: CocoaError(.userCancelled))
        }
    }

    private func complete() {
        guard !finished else { return }
        finish()
        context?.completeRequest(returningItems: nil, completionHandler: nil)
    }

    private func finish() {
        finished = true
        preparation?.cancel()
        preparationDeadline?.cancel()
        connectionDeadline?.cancel()
        cancelScheduledSend()
        transfer?.cancel()
        confirmation?.cancel()
        link.abortOutgoingBatch()
        link.setActive(false)
        payload = nil
    }
}
