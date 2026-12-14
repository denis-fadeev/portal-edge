import Combine
import CryptoKit
import Network
import OSLog
import SwiftUI

@MainActor
final class PhonePeerPairing: ObservableObject {
    struct Offer: Identifiable, Equatable {
        enum ReversePull: Equatable {
            case unavailable, preferred, fallback
        }

        let endpoint: NWEndpoint
        var alternativeEndpoints: [NWEndpoint] = []
        let key: Data
        let height: CGFloat
        let name: String
        let parkedAt: Date
        var expiresAt: Date
        let pose: PortalFilePreview.Pose?
        let pull: Double
        let supportsLivePull: Bool
        let confirmsPairing: Bool
        var reversePull: ReversePull = .unavailable

        var id: Data { key }
    }

    struct NearbyPhone: Identifiable, Equatable {
        let id: UUID
        let name: String
        fileprivate let key: Data
        fileprivate var previewEndpoints: [NWEndpoint] = []
    }

    struct HeldPreview: Equatable {
        let id: Data
        let pull: Double
        let pose: PortalLink.TrialEdgePose
        let fraction: CGFloat
        let width: CGFloat?
        let angle: CGFloat?
    }

    struct CubeReceipt: Identifiable, Equatable {
        let id: Data
        let height: CGFloat
        let outgoing: Bool
        var releasePose: PortalFilePreview.Pose? = nil
        var closeAt: Date? = nil
    }

    struct Departure: Identifiable, Equatable {
        enum Reason: String {
            case withdrawn, declined, expired, noNearbyPhones
        }

        let id = UUID()
        let offerID: Data
        let reason: Reason
        let height: CGFloat
        let parkedAt: Date
        let outgoing: Bool
        var pose: PortalFilePreview.Pose? = nil
    }

    private struct ParkedOffer {
        let serviceName = UUID().uuidString
        var key = Curve25519.KeyAgreement.PrivateKey()
        let height: CGFloat
        let pose: PortalFilePreview.Pose?
        let pull: Double
        let parkedAt = Date.now

        var id: Data { key.publicKey.rawRepresentation }
    }

    private struct OutgoingOffer {
        let parking: ParkedOffer
        let target: NearbyPhone
        var expiresAt: Date
    }

    private enum PullMessage {
        static let commit: UInt8 = 251
        static let decline: UInt8 = 252
    }

    private struct PairingProof {
        enum Message: String {
            case claim, decline, acknowledgment, pull, pullAcknowledgment
            case confirmedPull, ready, finish, finished, rejected
            case reverseRequest, reverseSource, reversePull, reversePullAcknowledgment
        }

        let secret: String
        let key: SymmetricKey

        func token(_ message: Message, payload: Data = Data()) -> Data {
            Data(HMAC<SHA256>.authenticationCode(for: Data(message.rawValue.utf8) + payload, using: key))
        }

        func matches(_ data: Data?, _ message: Message, payload: Data = Data()) -> Bool {
            guard let data else { return false }
            return HMAC<SHA256>.isValidAuthenticationCode(data, authenticating: Data(message.rawValue.utf8) + payload,
                                                          using: key)
        }

        func listenerReply(port: NWEndpoint.Port?) -> Data {
            let value = port?.rawValue ?? 0
            let payload = Data([UInt8(value >> 8), UInt8(truncatingIfNeeded: value)])
            return payload + token(port == nil ? .rejected : .acknowledgment, payload: payload)
        }

        func confirmation(_ message: Message, closeAt: Date? = nil) -> Data {
            let payload = Self.timestampPayload(closeAt)
            return payload + token(message, payload: payload)
        }

        func matchesConfirmation(_ data: Data?, _ message: Message, closeAt: Date? = nil) -> Bool {
            guard let data, data.count == 40 else { return false }
            let payload = Self.timestampPayload(closeAt)
            return data.prefix(8) == payload && matches(Data(data.dropFirst(8)), message, payload: payload)
        }

        private static func timestampPayload(_ date: Date?) -> Data {
            let value = date?.timeIntervalSinceReferenceDate.bitPattern ?? 0
            return Data((0..<8).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
        }

        func finishDate(from data: Data?) -> Date? {
            guard let data, data.count == 40 else { return nil }
            let payload = Data(data.prefix(8))
            guard matches(Data(data.dropFirst(8)), .finish, payload: payload) else { return nil }
            let bits = payload.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            let time = Double(bitPattern: bits)
            guard time.isFinite, time > 0 else { return nil }
            return Date(timeIntervalSinceReferenceDate: time)
        }
    }

    private struct ClaimConfirmation {
        let proof: PairingProof
        let outgoing: Bool
        var locallyReady = false
        var peerReady = false
        var closeAt: Date?
    }

    private static let service = "_portal-cube._tcp"
    private static let offerDuration: TimeInterval = 30
    private static let nearbySearchDuration: TimeInterval = 30
    private static let prefersReversePull = {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }()
    nonisolated fileprivate static let log = Logger(subsystem: "local.portal-edge.ios", category: "PhonePairing")
    private static let discoveryID = UUID()

    @Published private var parking: ParkedOffer?
    var offeredHeight: CGFloat? { parking?.height }
    var offeredAt: Date? { parking?.parkedAt }
    var offeredPose: PortalFilePreview.Pose? { parking?.pose }
    var offeredPull: Double { parking?.pull ?? 0.84 }
    var offeredID: Data? { parking?.id }
    var awaitingNearbyPull: Bool { outgoing != nil }
    @Published private(set) var offers: [Offer] = []
    @Published private(set) var completing = false
    @Published private(set) var remotePull: Double?
    @Published private(set) var pullingOffer: Offer?
    @Published private(set) var issue: String?
    @Published private(set) var receivedCube: CubeReceipt?
    @Published private(set) var incomingPreview: HeldPreview?
    @Published private(set) var departure: Departure?
    @Published private(set) var searchingNearby = false
    @Published private(set) var nearbyChoices: [NearbyPhone] = []

    private let link: PortalLink
    private var discoveryActive = false
    private var browser: NWBrowser?
    private var presenceListener: NWListener?
    private var presenceKey: Curve25519.KeyAgreement.PrivateKey?
    private var nearbyPhones: [NearbyPhone] = []
    private var outgoingPreview: PhoneCubePreviewConnection?
    private var outgoingPreviewKey: Curve25519.KeyAgreement.PrivateKey?
    private var outgoingPreviewTarget: NearbyPhone?
    private var outgoingPreviewSample: HeldPreview?
    private var outgoingPreviewHandoff: Task<Void, Never>?
    private var outgoingPreviewRetry: Task<Void, Never>?
    private var outgoingPreviewRoute = 0
    private var incomingPreviewConnection: PhoneCubePreviewConnection?
    private var incomingPreviewTimeout: Task<Void, Never>?
    private var nearbySearchTimeout: Task<Void, Never>?
    private var nearbyCollection: Task<Void, Never>?
    private var listener: NWListener?
    private var outgoing: OutgoingOffer?
    private var claim: NWConnection?
    private var pendingClaims: [ObjectIdentifier: NWConnection] = [:]
    private var declineConnection: NWConnection?
    private var endingOfferListeners: [ObjectIdentifier: NWListener] = [:]
    private var claimTimeout: Task<Void, Never>?
    private var offerTimeout: Task<Void, Never>?
    private var discoveryTimeout: Task<Void, Never>?
    private var discoveryRetry: Task<Void, Never>?
    private var claimConfirmation: ClaimConfirmation?
    private var pullConnection: NWConnection?
    private var pullSetupTimeout: Task<Void, Never>?
    private var reversePullListener: NWListener?
    private var reversePullDial: NWConnection?
    private var reversePullDialTimeout: Task<Void, Never>?
    private var attemptedReversePullRequests: Set<Data> = []
    private var pullUsesReverseRoute = false
    private var pendingPullMessage: UInt8?
    private var lastPullMessage: UInt8?
    private var restoringOffer: Offer?
    private var pullAcknowledged = false
    private var acceptedOffer: Offer?
    private var acceptedReleasePose: PortalFilePreview.Pose?
    private var visibleOfferID: Offer.ID?
    private var dismissedOffers: [Offer.ID: Date] = [:]
    private var completed: AnyCancellable?
    private var status: AnyCancellable?

    init(link: PortalLink) {
        self.link = link
        completed = link.pairingCompleted.sink { [weak self] in
            guard let self else { return }
            if let confirmation = self.claimConfirmation, let connection = self.claim {
                self.claimConfirmation?.locallyReady = true
                self.sendConfirmation(.ready, on: connection, proof: confirmation.proof)
                self.finishIfReady(on: connection)
            } else {
                self.completePairing()
            }
        }
        status = link.$status.sink { [weak self] state in
            guard let self else { return }
            switch state {
            case .unpaired:
                if self.completing { self.failClaim(message: self.link.issue, cancelLink: false) }
                self.startDiscovery()
            case .connected, .disconnected:
                if self.claimConfirmation == nil { self.stopDiscovery() }
            case .pairing:
                if self.claimConfirmation == nil { self.pausePresence() }
            }
        }
    }

    private func completePairing() {
        if let confirmation = claimConfirmation { link.confirmPhonePairing(secret: confirmation.proof.secret) }
        if let offer = acceptedOffer {
            receivedCube = CubeReceipt(id: offer.id, height: offer.height, outgoing: false, releasePose: acceptedReleasePose,
                                       closeAt: claimConfirmation?.closeAt)
        } else if let outgoing, completing {
            receivedCube = CubeReceipt(id: outgoing.parking.id, height: outgoing.parking.height, outgoing: true,
                                       closeAt: claimConfirmation?.closeAt)
        }
        resetOutgoing()
        resetAcceptance()
        stopDiscovery()
    }

    func setDiscoveryActive(_ active: Bool, announcesWithdrawal: Bool = true) {
        if !active, !announcesWithdrawal {
            receivedCube = nil
            closeDeclineConnection(declineConnection)
            endingOfferListeners.values.forEach { $0.cancel() }
            endingOfferListeners.removeAll()
        }
        guard discoveryActive != active else { return }
        discoveryActive = active
        if active {
            startDiscovery()
        } else {
            if parking != nil { departOutgoing(.withdrawn, announcesWithdrawal: announcesWithdrawal) }
            else if let offer = acceptedOffer ?? pullingOffer { departIncoming(offer, reason: .withdrawn, remote: false) }
            resetAcceptance()
            stopDiscovery()
            if link.status == .pairing { link.cancelPairing() }
        }
    }

    func preparePresentation() {
        visibleOfferID = nil
        issue = nil
        departure = nil
        startDiscovery()
    }

    func dismissPresentation() {
        if parking != nil {
            withdrawOffer()
        } else if let acceptedOffer {
            departIncoming(acceptedOffer, reason: .declined, remote: false)
        } else if let offer = observedOffer {
            decline(offer)
        }
        visibleOfferID = nil
    }

    func warmNearbyDiscovery() {
        if case .failed = browser?.state { stopBrowsing() }
        startDiscovery()
    }

    func updateNearbyPreview(_ pull: Double?, height: CGFloat = 0.5, fraction: CGFloat = 0,
                             width: CGFloat? = nil, angle: CGFloat? = nil) {
        guard let pull else {
            if parking == nil { stopOutgoingPreview() }
            return
        }
        guard discoveryActive, link.needsPairing, parking == nil, !completing else { return }
        warmNearbyDiscovery()
        let key = outgoingPreviewKey ?? Curve25519.KeyAgreement.PrivateKey()
        outgoingPreviewKey = key
        let pose = PortalLink.TrialEdgePose(height: PhoneCubePreviewConnection.coordinate(height),
                                           fraction: PhoneCubePreviewConnection.coordinate(fraction))
        let sample = HeldPreview(id: key.publicKey.rawRepresentation, pull: min(1, max(0, pull)), pose: pose,
                                 fraction: fraction, width: width, angle: angle)
        outgoingPreviewSample = sample
        if let outgoingPreview {
            outgoingPreview.publish(sample)
        } else {
            connectNearbyPreviewIfPossible()
        }
    }

    private func connectNearbyPreviewIfPossible() {
        guard outgoingPreview == nil, outgoingPreviewRetry == nil, parking == nil,
              let key = outgoingPreviewKey, let sample = outgoingPreviewSample,
              nearbyPhones.count == 1, let target = nearbyPhones.first,
              !target.previewEndpoints.isEmpty else { return }
        let endpoint = target.previewEndpoints[outgoingPreviewRoute % target.previewEndpoints.count]
        guard let preview = PhoneCubePreviewConnection(to: endpoint, localKey: key, targetKey: target.key) else { return }
        Self.log.info("Trying held cube preview (route: \(endpoint.pairingRouteKind, privacy: .public), attempt: \(self.outgoingPreviewRoute + 1, privacy: .public))")
        outgoingPreviewTarget = target
        outgoingPreview = preview
        preview.onClose = { [weak self, weak preview] in
            guard let self, self.outgoingPreview === preview else { return }
            self.outgoingPreview = nil
            self.outgoingPreviewTarget = nil
            self.outgoingPreviewRoute += 1
            self.retryOutgoingPreview()
        }
        preview.publish(sample)
        preview.start()
    }

    private func retryOutgoingPreview() {
        guard parking == nil, outgoingPreviewSample != nil else { return }
        let delay = Duration.milliseconds(min(1000, outgoingPreviewRoute * 150))
        outgoingPreviewRetry = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self else { return }
            self.outgoingPreviewRetry = nil
            self.connectNearbyPreviewIfPossible()
        }
    }

    private func acceptNearbyPreview(_ connection: NWConnection, key: Curve25519.KeyAgreement.PrivateKey) {
        guard PortalLink.hasPhonePhotoAccess else { connection.cancel(); return }
        guard incomingPreviewConnection == nil, parking == nil, !completing else {
            connection.cancel()
            return
        }
        let preview = PhoneCubePreviewConnection(connection: connection, localKey: key)
        incomingPreviewConnection = preview
        preview.onSample = { [weak self, weak preview] sample in
            guard let self, self.incomingPreviewConnection === preview,
                  self.parking == nil, !self.completing,
                  !self.offers.contains(where: { $0.id == sample.id }) else { return }
            self.incomingPreview = sample
        }
        preview.onClose = { [weak self, weak preview] in
            guard let self, self.incomingPreviewConnection === preview else { return }
            self.stopIncomingPreview()
        }
        preview.start()
        incomingPreviewTimeout = Task { [weak self, weak preview] in
            do { try await Task.sleep(for: .seconds(75)) } catch { return }
            guard let self, self.incomingPreviewConnection === preview else { return }
            self.stopIncomingPreview()
        }
    }

    private func stopIncomingPreview() {
        incomingPreviewTimeout?.cancel()
        incomingPreviewTimeout = nil
        let preview = incomingPreviewConnection
        incomingPreviewConnection = nil
        if incomingPreview != nil { incomingPreview = nil }
        preview?.close()
    }

    private func stopOutgoingPreview() {
        outgoingPreviewHandoff?.cancel()
        outgoingPreviewHandoff = nil
        outgoingPreviewRetry?.cancel()
        outgoingPreviewRetry = nil
        outgoingPreviewRoute = 0
        let preview = outgoingPreview
        outgoingPreview = nil
        outgoingPreviewTarget = nil
        outgoingPreviewKey = nil
        outgoingPreviewSample = nil
        preview?.close()
    }

    private func startDiscovery() {
        guard discoveryActive, PortalLink.hasPhonePhotoAccess, link.needsPairing else { return }
        startBrowsing()
        startPresence()
    }

    private func retryDiscovery() {
        guard discoveryActive, discoveryRetry == nil else { return }
        discoveryRetry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard let self else { return }
            self.discoveryRetry = nil
            self.startDiscovery()
        }
    }

    private func startPresence() {
        guard presenceListener == nil else { return }
        let key = presenceKey ?? Curve25519.KeyAgreement.PrivateKey()
        do {
            let listener = try NWListener(using: PhonePeerDiscovery.tcpParameters())
            presenceListener = listener
            presenceKey = key
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                MainActor.assumeIsolated {
                    guard let self, let listener, self.presenceListener === listener else {
                        connection.cancel()
                        return
                    }
                    self.acceptNearbyPreview(connection, key: key)
                }
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                MainActor.assumeIsolated {
                    guard let self, let listener, self.presenceListener === listener else { return }
                    switch state {
                    case .ready:
                        var metadata = Self.deviceMetadata
                        metadata["kind"] = "phone"
                        metadata["key"] = key.publicKey.rawRepresentation.base64EncodedString()
                        if let port = listener.port {
                            metadata["preview"] = "1"
                            metadata["port"] = String(port.rawValue)
                            metadata["lan4"] = PhonePeerDiscovery.simulatorLANHint()
                        }
                        listener.service = NWListener.Service(name: Self.discoveryID.uuidString,
                                                              type: Self.service, txtRecord: NWTXTRecord(metadata))
                    case .failed:
                        self.pausePresence()
                        self.retryDiscovery()
                    default:
                        break
                    }
                }
            }
            listener.start(queue: .main)
        } catch {
            Self.log.error("Could not announce iPhone availability: \(String(describing: error), privacy: .public)")
            retryDiscovery()
        }
    }

    private func pausePresence() {
        let listener = presenceListener
        presenceListener = nil
        listener?.cancel()
    }

    private static var deviceMetadata: [String: String] {
        [
            "instance": discoveryID.uuidString,
            "name": String(PortalLink.localDeviceDisplayName.prefix(48))
        ]
    }

    private func startBrowsing() {
        guard discoveryActive, browser == nil, link.needsPairing else { return }
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.service, domain: "local."), using: PhonePeerDiscovery.tcpParameters())
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            MainActor.assumeIsolated {
                guard let self, self.browser === browser else { return }
                self.updateNearbyPhones(results)
                self.updateOffers(results)
                self.findReversePullRequest(in: results)
            }
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            MainActor.assumeIsolated {
                guard let self, self.browser === browser else { return }
                if case .waiting = state { self.issue = String(localized: "Check that Local Network access is enabled.") }
                if case let .failed(error) = state {
                    Self.log.error("iPhone discovery failed: \(String(describing: error), privacy: .public)")
                    self.issue = String(localized: "Couldn’t look for nearby iPhones.")
                    self.browser = nil
                    browser?.cancel()
                    self.retryDiscovery()
                }
                if case .ready = state, self.searchingNearby { self.issue = nil }
            }
        }
        browser.start(queue: .main)
    }

    func showIncomingOffer(_ offer: Offer?) {
        visibleOfferID = offer?.id
    }

    private func updateNearbyPhones(_ results: Set<NWBrowser.Result>) {
        var phones: [UUID: NearbyPhone] = [:]
        for result in results {
            guard case let .bonjour(txt) = result.metadata,
                  txt.getEntry(for: "kind") == .string("phone"),
                  var phone = Self.nearbyPhone(from: txt) else { continue }
            if txt.getEntry(for: "preview") == .string("1") {
                phone.previewEndpoints = PhonePeerDiscovery.routedEndpoints(for: result)
            }
            if let known = phones[phone.id], known.key == phone.key {
                phone.previewEndpoints = PhonePeerDiscovery.orderedRoutes(known.previewEndpoints + phone.previewEndpoints)
            }
            phones[phone.id] = phone
        }

        let names = Dictionary(grouping: phones.values, by: \.name)
        nearbyPhones = phones.values.map { phone in
            guard names[phone.name, default: []].count > 1 else { return phone }
            let suffix = phone.id.uuidString.suffix(4)
            return NearbyPhone(id: phone.id, name: "\(phone.name) · \(suffix)", key: phone.key,
                               previewEndpoints: phone.previewEndpoints)
        }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }

        if !nearbyChoices.isEmpty {
            // Once the sender sees the picker, a shrinking browse result must never choose a target for them.
            if !nearbyPhones.isEmpty { nearbyChoices = nearbyPhones }
        }
        collectNearbyPhones()
        connectNearbyPreviewIfPossible()
    }

    private static func nearbyPhone(from txt: NWTXTRecord) -> NearbyPhone? {
        guard case let .string(instance)? = txt.getEntry(for: "instance"),
              let owner = UUID(uuidString: instance), owner != discoveryID,
              case let .string(encoded)? = txt.getEntry(for: "key"),
              let key = Data(base64Encoded: encoded), key.count == 32 else { return nil }
        let name: String
        if case let .string(value)? = txt.getEntry(for: "name"), !value.isEmpty {
            name = String(value.prefix(48))
        } else {
            name = "iPhone"
        }
        return NearbyPhone(id: owner, name: name, key: key)
    }

    private func updateOffers(_ results: Set<NWBrowser.Result>) {
        let now = Date.now
        dismissedOffers = dismissedOffers.filter { $0.value > now }
        var active: [Offer.ID: Offer] = [:]
        var ended: [Offer.ID: Departure.Reason] = [:]
        var staleDeadlines: Set<Offer.ID> = []
        let localTarget = presenceKey?.publicKey.rawRepresentation.base64EncodedString()
        for result in results {
            guard let localTarget,
                  case let .bonjour(txt) = result.metadata,
                  txt.getEntry(for: "kind") == .string("phone-offer"),
                  txt.getEntry(for: "target") == .string(localTarget),
                  let sender = Self.nearbyPhone(from: txt),
                  dismissedOffers[sender.key] == nil else { continue }
            let key = sender.key
            if case let .string(value)? = txt.getEntry(for: "ended"),
               let reason = Departure.Reason(rawValue: value) {
                ended[key] = reason
                continue
            }
            guard case let .string(height)? = txt.getEntry(for: "y"),
                  let y = Double(height), (0...1).contains(y),
                  case let .string(deadline)? = txt.getEntry(for: "deadline"),
                  let timestamp = Double(deadline), timestamp.isFinite else { continue }
            let announcedDeadline = Date(timeIntervalSince1970: timestamp)
            let parkedAt: Date
            if case let .string(value)? = txt.getEntry(for: "parked"),
               let started = Double(value), started.isFinite,
               started <= timestamp {
                parkedAt = Date(timeIntervalSince1970: started)
            } else {
                parkedAt = announcedDeadline.addingTimeInterval(-Self.offerDuration)
            }
            let isPulling = pullingOffer?.id == key || acceptedOffer?.id == key
            let expiresAt = min(announcedDeadline, now.addingTimeInterval(Self.offerDuration))
            if let restoringOffer, restoringOffer.id == key {
                if expiresAt < restoringOffer.expiresAt && restoringOffer.expiresAt > now {
                    active[key] = restoringOffer
                    continue
                }
                self.restoringOffer = nil
            }
            guard announcedDeadline > now || isPulling else {
                staleDeadlines.insert(key)
                continue
            }
            let pose = Self.decodePose(from: txt, height: y)
            let pull = Self.number(from: txt, key: "pull", in: 0...1) ?? 0.84
            let supportsLivePull = txt.getEntry(for: "live-pull") == .string("1")
            let confirmsPairing = txt.getEntry(for: "pairing-confirmation") == .string("1")
            let reversePull: Offer.ReversePull
            if supportsLivePull, confirmsPairing {
                switch txt.getEntry(for: "reverse-pull") {
                case .string("1") where !Self.prefersReversePull: reversePull = .preferred
                case .string("1"), .string("fallback"): reversePull = .fallback
                default: reversePull = .unavailable
                }
            } else {
                reversePull = .unavailable
            }
            var routes = PhonePeerDiscovery.routedEndpoints(for: result)
            if let known = active[key] {
                if known.expiresAt > expiresAt { continue }
                if known.expiresAt == expiresAt {
                    routes = PhonePeerDiscovery.orderedRoutes([known.endpoint] + known.alternativeEndpoints + routes)
                }
            }
            guard let endpoint = routes.first else { continue }
            active[key] = Offer(endpoint: endpoint, alternativeEndpoints: Array(routes.dropFirst()),
                                key: key, height: y, name: sender.name, parkedAt: parkedAt, expiresAt: expiresAt,
                                pose: pose, pull: pull, supportsLivePull: supportsLivePull, confirmsPairing: confirmsPairing,
                                reversePull: reversePull)
        }

        // A stale deadline on one interface can arrive alongside a renewed offer on another.
        for key in staleDeadlines where active[key] == nil && ended[key] == nil { ended[key] = .expired }
        for key in ended.keys {
            active.removeValue(forKey: key)
            rememberDeparture(key)
        }
        if let observed = observedOffer, outgoing == nil, active[observed.id] == nil,
           ended[observed.id] != nil || (pullingOffer == nil && restoringOffer?.id != observed.id && !completing) {
            let reason = ended[observed.id] ?? (observed.expiresAt <= now ? .expired : .withdrawn)
            departIncoming(observed, reason: reason, remote: true)
        }
        if let restoringOffer, active[restoringOffer.id] == nil, ended[restoringOffer.id] == nil,
           restoringOffer.expiresAt > now {
            active[restoringOffer.id] = restoringOffer
        }
        offers = active.values.sorted { $0.key.lexicographicallyPrecedes($1.key) }
        if let preview = incomingPreview, active[preview.id] != nil { stopIncomingPreview() }
        monitorIncomingDeadline()
    }

    private var observedOffer: Offer? {
        if let acceptedOffer { return acceptedOffer }
        if let pullingOffer { return pullingOffer }
        return offers.first(where: { $0.id == visibleOfferID })
    }

    private func monitorIncomingDeadline() {
        discoveryTimeout?.cancel()
        discoveryTimeout = nil
        let reserved = pullingOffer?.id ?? acceptedOffer?.id
        guard let nextDeadline = offers.filter({ $0.id != reserved }).map(\.expiresAt).min() else { return }
        discoveryTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, nextDeadline.timeIntervalSinceNow))) } catch { return }
            guard let self else { return }
            let now = Date.now
            if let observed = self.observedOffer, observed.id != reserved, self.outgoing == nil, observed.expiresAt <= now {
                self.departIncoming(observed, reason: .expired, remote: true)
            }
            let expired = self.offers.filter { $0.id != reserved && $0.expiresAt <= now }
            for offer in expired { self.rememberDeparture(offer.id) }
            self.offers.removeAll { $0.id != reserved && $0.expiresAt <= now }
            self.monitorIncomingDeadline()
        }
    }

    @discardableResult
    func beginNearbyPairing(at height: CGFloat, pose: PortalFilePreview.Pose? = nil, pull: Double = 0.84) -> Bool {
        guard PortalLink.hasPhonePhotoAccess else { return false }
        guard discoveryActive, parking == nil, claim == nil, !completing, link.needsPairing else { return false }
        warmNearbyDiscovery()
        stopIncomingPreview()
        var parked = ParkedOffer(height: min(1, max(0, height)), pose: pose, pull: min(1, max(0, pull)))
        if let key = outgoingPreviewKey { parked.key = key }
        parking = parked
        searchingNearby = true
        issue = nil
        departure = nil
        if nearbyPhones.count == 1, let target = outgoingPreviewTarget, let current = nearbyPhones.first(where: {
            $0.id == target.id && $0.key == target.key
        }) {
            chooseNearbyPhone(current)
            outgoingPreviewHandoff = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                self?.stopOutgoingPreview()
            }
            return true
        }
        stopOutgoingPreview()
        nearbySearchTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(Self.nearbySearchDuration)) } catch { return }
            guard let self else { return }
            self.nearbySearchTimeout = nil
            if self.nearbyPhones.isEmpty { self.departOutgoing(.noNearbyPhones) }
        }
        collectNearbyPhones()
        return true
    }

    private func collectNearbyPhones() {
        guard searchingNearby, !nearbyPhones.isEmpty, nearbyCollection == nil else { return }
        nearbyCollection = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            guard let self else { return }
            self.nearbyCollection = nil
            guard !self.nearbyPhones.isEmpty else {
                if self.nearbySearchTimeout == nil { self.departOutgoing(.noNearbyPhones) }
                return
            }
            if self.nearbyPhones.count == 1, let phone = self.nearbyPhones.first {
                self.chooseNearbyPhone(phone)
            } else {
                self.searchingNearby = false
                self.nearbyChoices = self.nearbyPhones
            }
        }
    }

    @discardableResult
    func chooseNearbyPhone(_ phone: NearbyPhone) -> Bool {
        guard let parking,
              let target = nearbyPhones.first(where: { $0.id == phone.id && $0.key == phone.key }) else { return false }
        cancelNearbySelection()
        offer(to: target, parking: parking)
        return true
    }

    private func cancelNearbySelection() {
        nearbySearchTimeout?.cancel()
        nearbySearchTimeout = nil
        nearbyCollection?.cancel()
        nearbyCollection = nil
        searchingNearby = false
        if !nearbyChoices.isEmpty { nearbyChoices = [] }
    }

    private func offer(to target: NearbyPhone, parking: ParkedOffer) {
        guard outgoing == nil, claim == nil, link.needsPairing else { return }
        let invitation = OutgoingOffer(parking: parking, target: target, expiresAt: .now.addingTimeInterval(Self.offerDuration))
        do {
            let listener = try NWListener(using: PhonePeerDiscovery.tcpParameters())
            self.listener = listener
            outgoing = invitation
            issue = nil
            departure = nil
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                MainActor.assumeIsolated {
                    guard let self, self.listener === listener, self.claim == nil, !self.completing,
                          self.pendingClaims.count < 8 else {
                        connection.cancel()
                        return
                    }
                    self.receiveClaim(on: connection, invitation: invitation)
                }
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                MainActor.assumeIsolated {
                    guard let self, let listener, self.listener === listener else { return }
                    switch state {
                    case .ready:
                        if let outgoing = self.outgoing { self.advertise(outgoing, on: listener) }
                    case .failed:
                        self.departOutgoing(.withdrawn, message: String(localized: "Couldn’t open the iPhone portal."))
                    default: break
                    }
                }
            }
            listener.start(queue: .main)
            scheduleOfferTimeout(invitation)
        } catch {
            departOutgoing(.withdrawn, message: String(localized: "Couldn’t open the iPhone portal."))
        }
    }

    private func scheduleOfferTimeout(_ invitation: OutgoingOffer) {
        offerTimeout?.cancel()
        offerTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, invitation.expiresAt.timeIntervalSinceNow))) } catch { return }
            guard let self, self.outgoing?.parking.id == invitation.parking.id,
                  self.pullConnection == nil, !self.completing else { return }
            self.departOutgoing(.expired, message: String(localized: "Pairing timed out."))
        }
    }

    private static func number(from txt: NWTXTRecord, key: String, in range: ClosedRange<Double>) -> Double? {
        guard case let .string(value)? = txt.getEntry(for: key),
              let number = Double(value), range.contains(number) else { return nil }
        return number
    }

    private static func decodePose(from txt: NWTXTRecord, height: Double) -> PortalFilePreview.Pose? {
        guard let fraction = number(from: txt, key: "depth", in: -8...1),
              let width = number(from: txt, key: "width", in: 1...1024),
              let angle = number(from: txt, key: "angle", in: -15...15) else { return nil }
        return .init(y: height, fraction: fraction, width: width, aspect: 1344.0 / 1170, angle: angle)
    }

    private func advertise(_ invitation: OutgoingOffer, on listener: NWListener, ended: Departure.Reason? = nil) {
        guard let port = listener.port else { return }
        var metadata = Self.deviceMetadata
        metadata["kind"] = "phone-offer"
        metadata["key"] = invitation.parking.id.base64EncodedString()
        metadata["target"] = invitation.target.key.base64EncodedString()
        metadata["y"] = String(Double(invitation.parking.height))
        metadata["pull"] = String(invitation.parking.pull)
        metadata["live-pull"] = "1"
        metadata["pairing-confirmation"] = "1"
        metadata["reverse-pull"] = Self.prefersReversePull ? "1" : "fallback"
        if let pose = invitation.parking.pose {
            metadata["depth"] = String(Double(pose.fraction))
            metadata["width"] = String(Double(pose.width))
            metadata["angle"] = String(Double(pose.angle))
        }
        metadata["port"] = String(port.rawValue)
        metadata["lan4"] = PhonePeerDiscovery.simulatorLANHint()
        metadata["parked"] = String(invitation.parking.parkedAt.timeIntervalSince1970)
        metadata["deadline"] = String(invitation.expiresAt.timeIntervalSince1970)
        if let ended { metadata["ended"] = ended.rawValue }
        listener.service = NWListener.Service(name: invitation.parking.serviceName, type: Self.service,
                                              txtRecord: NWTXTRecord(metadata))
    }

    func withdrawOffer(_ expectedID: Data? = nil) {
        guard expectedID == nil || offeredID == expectedID else { return }
        departOutgoing(.withdrawn)
    }

    @discardableResult
    func decline(_ selected: Offer) -> Bool {
        guard !completing, outgoing == nil else { return false }
        if pullingOffer?.id == selected.id, let connection = pullConnection, pullAcknowledged {
            connection.send(content: Data([PullMessage.decline]), contentContext: .finalMessage,
                            isComplete: true, completion: .contentProcessed { [weak self, weak connection] _ in
                MainActor.assumeIsolated {
                    guard let self, let connection, self.pullConnection === connection else { return }
                    self.departIncoming(selected, reason: .declined, remote: false)
                }
            })
            return true
        }
        guard let offer = offers.first(where: { $0.id == selected.id }), let proof = proof(for: offer) else { return false }
        cancelIncomingPull()
        departIncoming(offer, reason: .declined, remote: false)
        let connection = NWConnection(to: offer.endpoint, using: PhonePeerDiscovery.tcpParameters())
        declineConnection?.cancel()
        declineConnection = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            MainActor.assumeIsolated {
                guard let self, let connection, self.declineConnection === connection else { return }
                switch state {
                case .ready:
                    connection.send(content: proof.token(.decline), contentContext: .finalMessage,
                                    isComplete: true, completion: .contentProcessed { _ in })
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self, weak connection] _, _, _, _ in
                        MainActor.assumeIsolated { self?.closeDeclineConnection(connection) }
                    }
                case .failed, .cancelled:
                    self.closeDeclineConnection(connection)
                default: break
                }
            }
        }
        connection.start(queue: .main)
        Task { [weak self, weak connection] in
            try? await Task.sleep(for: .seconds(4))
            self?.closeDeclineConnection(connection)
        }
        return true
    }

    private func closeDeclineConnection(_ connection: NWConnection?) {
        guard let connection, declineConnection === connection else { return }
        declineConnection = nil
        connection.cancel()
    }

    private func departOutgoing(_ reason: Departure.Reason, message: String? = nil, cancelLink: Bool = true,
                                announcesWithdrawal: Bool = true) {
        guard let parking else { return }
        let invitation = outgoing
        let retiredListener = listener
        listener = nil
        departure = Departure(offerID: parking.id, reason: reason, height: parking.height,
                              parkedAt: parking.parkedAt, outgoing: true, pose: parking.pose)
        let confirmation = claimConfirmation
        resetOutgoing()
        if let retiredListener {
            if announcesWithdrawal, let invitation {
                let id = ObjectIdentifier(retiredListener)
                endingOfferListeners[id] = retiredListener
                advertise(invitation, on: retiredListener, ended: reason)
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(2))
                    self?.endingOfferListeners.removeValue(forKey: id)?.cancel()
                }
            } else {
                retiredListener.cancel()
            }
        }
        if cancelLink { cancelPairing(confirmation) }
        issue = message
        startDiscovery()
    }

    private func departIncoming(_ offer: Offer, reason: Departure.Reason, remote: Bool, cancelLink: Bool = true) {
        rememberDeparture(offer.id)
        if restoringOffer?.id == offer.id { restoringOffer = nil }
        departure = Departure(offerID: offer.id, reason: reason, height: offer.height,
                              parkedAt: offer.parkedAt, outgoing: false, pose: offer.pose)
        offers.removeAll { $0.id == offer.id }
        if acceptedOffer?.id == offer.id || pullingOffer?.id == offer.id {
            let confirmation = claimConfirmation
            resetAcceptance()
            if cancelLink { cancelPairing(confirmation) }
        }
        issue = switch (reason, remote) {
        case (.expired, _): String(localized: "Pairing timed out.")
        case (.withdrawn, true): String(localized: "Other iPhone took back cube.")
        case (.declined, true): String(localized: "Other iPhone sent cube back.")
        default: nil
        }
        startDiscovery()
    }

    private func rememberDeparture(_ key: Offer.ID) {
        dismissedOffers[key] = .now.addingTimeInterval(Self.offerDuration * 2)
    }

    @discardableResult
    func beginIncomingPull(_ selected: Offer) -> Bool {
        guard PortalLink.hasPhonePhotoAccess, link.needsPairing, !completing, outgoing == nil, claim == nil, pullingOffer == nil,
              let offer = offers.first(where: { $0.id == selected.id }),
              offer.supportsLivePull, offer.expiresAt > .now,
              let proof = proof(for: offer) else { return false }
        pullingOffer = offer
        monitorIncomingDeadline()
        if offer.reversePull == .preferred {
            listenForReversePull(offer, proof: proof, tryDirectOnFailure: true)
        } else {
            connectIncomingPull(offer, proof: proof, endpoints: ([offer.endpoint] + offer.alternativeEndpoints)[...],
                                tryReverseOnFailure: offer.reversePull == .fallback)
        }
        return true
    }

    private func listenForReversePull(_ offer: Offer, proof: PairingProof, tryDirectOnFailure: Bool) {
        let nonce = Data(ChaChaPoly.Nonce())
        let listener: NWListener
        do {
            listener = try NWListener(using: PhonePeerDiscovery.tcpParameters())
        } catch {
            reversePullFailed(offer, proof: proof, tryDirect: tryDirectOnFailure)
            return
        }
        reversePullListener = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            MainActor.assumeIsolated {
                guard let self, let listener, self.reversePullListener === listener else { return }
                switch state {
                case .ready:
                    guard let port = listener.port, let key = self.presenceKey else { return }
                    var metadata = Self.deviceMetadata
                    metadata["kind"] = "phone-pull"
                    metadata["key"] = key.publicKey.rawRepresentation.base64EncodedString()
                    metadata["offer"] = offer.id.base64EncodedString()
                    metadata["port"] = String(port.rawValue)
                    let payload = Self.reverseRequestPayload(nonce: nonce, port: port)
                    metadata["request"] = (nonce + proof.token(.reverseRequest, payload: payload)).base64EncodedString()
                    listener.service = .init(name: UUID().uuidString, type: Self.service, txtRecord: NWTXTRecord(metadata))
                    Self.log.notice("Waiting for source to connect to the reverse cube pull listener")
                case .failed:
                    self.reversePullFailed(offer, proof: proof, tryDirect: tryDirectOnFailure)
                default:
                    break
                }
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            MainActor.assumeIsolated {
                guard let self, let listener, self.reversePullListener === listener else {
                    connection.cancel()
                    return
                }
                self.authenticateReversePull(connection, listener: listener, offer: offer, proof: proof, nonce: nonce,
                                             tryDirectOnFailure: tryDirectOnFailure)
            }
        }
        pullSetupTimeout = Task { [weak self, weak listener] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self, let listener, self.reversePullListener === listener else { return }
            self.reversePullFailed(offer, proof: proof, tryDirect: tryDirectOnFailure)
        }
        listener.start(queue: .main)
    }

    private func authenticateReversePull(_ connection: NWConnection, listener: NWListener,
                                         offer: Offer, proof: PairingProof, nonce: Data, tryDirectOnFailure: Bool) {
        guard pendingClaims.count < 4 else { connection.cancel(); return }
        let id = ObjectIdentifier(connection)
        pendingClaims[id] = connection
        connection.receive(minimumIncompleteLength: 32, maximumLength: 32) { [weak self, weak listener, weak connection] data, _, _, _ in
            MainActor.assumeIsolated {
                guard let self, let connection, self.pendingClaims.removeValue(forKey: id) != nil else { return }
                guard let listener, self.reversePullListener === listener, self.pullingOffer?.id == offer.id,
                      self.pullConnection == nil, proof.matches(data, .reverseSource, payload: nonce) else {
                    connection.cancel()
                    return
                }
                self.pullSetupTimeout?.cancel()
                self.stopReversePullListener()
                self.pullConnection = connection
                Self.log.notice("Authenticated source on the reverse cube pull listener")
                self.pullSetupTimeout = Task { [weak self, weak connection] in
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                    guard let self, let connection, self.pullConnection === connection else { return }
                    self.reversePullFailed(offer, proof: proof, tryDirect: tryDirectOnFailure)
                }
                connection.send(content: proof.token(.reversePull, payload: nonce), completion: .contentProcessed { _ in })
                self.waitForPullAcknowledgment(on: connection, offer: offer, proof: proof, reverseNonce: nonce) {
                    self.reversePullFailed(offer, proof: proof, tryDirect: tryDirectOnFailure)
                }
            }
        }
        connection.start(queue: .main)
        Task { [weak self, weak connection] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard let self, let connection, self.pendingClaims.removeValue(forKey: id) != nil else { return }
            connection.cancel()
        }
    }

    private func stopReversePullListener() {
        guard let listener = reversePullListener else { return }
        reversePullListener = nil
        listener.cancel()
        let pending = pendingClaims.values
        pendingClaims.removeAll()
        for connection in pending { connection.cancel() }
    }

    private func reversePullFailed(_ offer: Offer, proof: PairingProof, tryDirect: Bool) {
        pullSetupTimeout?.cancel()
        pullSetupTimeout = nil
        stopReversePullListener()
        let connection = pullConnection
        pullConnection = nil
        connection?.cancel()
        guard pullingOffer?.id == offer.id else { return }
        guard tryDirect else { pullConnectionEnded(); return }
        Self.log.notice("Falling back to direct control TCP for the cube pull")
        connectIncomingPull(offer, proof: proof, endpoints: ([offer.endpoint] + offer.alternativeEndpoints)[...])
    }

    private static func reverseRequestPayload(nonce: Data, port: NWEndpoint.Port) -> Data {
        nonce + Data([UInt8(port.rawValue >> 8), UInt8(truncatingIfNeeded: port.rawValue)])
    }

    private func findReversePullRequest(in results: Set<NWBrowser.Result>) {
        guard let invitation = outgoing, !completing,
              pullConnection == nil,
              let proof = Self.proof(using: invitation.parking.key, remoteKey: invitation.target.key,
                                     offerKey: invitation.parking.id, targetKey: invitation.target.key) else { return }
        let offerID = invitation.parking.id.base64EncodedString()
        let targetKey = invitation.target.key.base64EncodedString()
        var requests: [Data: [NWEndpoint]] = [:]
        for result in results {
            guard case let .bonjour(txt) = result.metadata,
                  txt.getEntry(for: "kind") == .string("phone-pull"),
                  txt.getEntry(for: "offer") == .string(offerID), txt.getEntry(for: "key") == .string(targetKey),
                  case let .string(instance)? = txt.getEntry(for: "instance"), UUID(uuidString: instance) == invitation.target.id,
                  case let .string(portValue)? = txt.getEntry(for: "port"), let number = UInt16(portValue),
                  number != 0, let port = NWEndpoint.Port(rawValue: number),
                  case let .string(encoded)? = txt.getEntry(for: "request"),
                  let request = Data(base64Encoded: encoded), request.count == 44 else { continue }
            let nonce = Data(request.prefix(12))
            let payload = Self.reverseRequestPayload(nonce: nonce, port: port)
            guard !attemptedReversePullRequests.contains(nonce),
                  proof.matches(Data(request.dropFirst(12)), .reverseRequest, payload: payload) else { continue }
            requests[nonce, default: []] += PhonePeerDiscovery.routedEndpoints(for: result)
        }
        guard let (nonce, routes) = requests.first else { return }
        attemptedReversePullRequests.insert(nonce)
        cancelReversePullDial()
        dialReversePull(invitation, proof: proof, nonce: nonce, routes: PhonePeerDiscovery.orderedRoutes(routes)[...])
    }

    private func dialReversePull(_ invitation: OutgoingOffer, proof: PairingProof, nonce: Data,
                                 routes: ArraySlice<NWEndpoint>) {
        guard let endpoint = routes.first else {
            if let browser { findReversePullRequest(in: browser.browseResults) }
            return
        }
        let connection = NWConnection(to: endpoint, using: PhonePeerDiscovery.tcpParameters())
        reversePullDial = connection
        Self.log.info("Dialing the reverse cube pull listener (route: \(endpoint.pairingRouteKind, privacy: .public))")
        let retry: @MainActor () -> Void = { [weak self, weak connection] in
            guard let self, let connection, self.reversePullDial === connection else { return }
            self.cancelReversePullDial()
            self.dialReversePull(invitation, proof: proof, nonce: nonce, routes: routes.dropFirst())
        }
        reversePullDialTimeout = Task {
            do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
            retry()
        }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            MainActor.assumeIsolated {
                guard let self, let connection, self.reversePullDial === connection else { return }
                switch state {
                case .ready:
                    connection.send(content: proof.token(.reverseSource, payload: nonce), completion: .contentProcessed { _ in })
                    connection.receive(minimumIncompleteLength: 32, maximumLength: 32) { data, _, _, _ in
                        MainActor.assumeIsolated {
                            guard self.reversePullDial === connection else { return }
                            guard proof.matches(data, .reversePull, payload: nonce) else { retry(); return }
                            guard self.outgoing?.parking.id == invitation.parking.id,
                                  self.pullConnection == nil, self.claim == nil, !self.completing else {
                                self.cancelReversePullDial()
                                return
                            }
                            self.cancelReversePullDial(keepingConnection: true)
                            self.activateOutgoingPull(on: connection, invitation: invitation, proof: proof,
                                                      confirmsPairing: true, reverseNonce: nonce)
                        }
                    }
                case .failed, .cancelled:
                    retry()
                default:
                    break
                }
            }
        }
        connection.start(queue: .main)
    }

    private func cancelReversePullDial(keepingConnection: Bool = false) {
        let connection = reversePullDial
        reversePullDial = nil
        reversePullDialTimeout?.cancel()
        reversePullDialTimeout = nil
        connection?.stateUpdateHandler = nil
        if !keepingConnection { connection?.cancel() }
    }

    private func connectIncomingPull(_ offer: Offer, proof: PairingProof, endpoints: ArraySlice<NWEndpoint>,
                                     tryReverseOnFailure: Bool = false) {
        guard let endpoint = endpoints.first else {
            if tryReverseOnFailure {
                Self.log.notice("Falling back to reverse control TCP for the cube pull")
                listenForReversePull(offer, proof: proof, tryDirectOnFailure: false)
            } else {
                pullConnectionEnded()
            }
            return
        }
        let alternatives = endpoints.dropFirst()
        let connection = NWConnection(to: endpoint, using: PhonePeerDiscovery.tcpParameters())
        Self.log.notice("Trying cube pull (route: \(endpoint.pairingRouteKind, privacy: .public), alternatives: \(alternatives.count, privacy: .public))")
        pullConnection = connection
        pullSetupTimeout = Task { [weak self, weak connection] in
            do { try await Task.sleep(for: alternatives.isEmpty ? .seconds(3) : .milliseconds(1300)) } catch { return }
            guard let self, let connection, self.pullConnection === connection else { return }
            Self.log.error("Cube pull did not receive an acknowledgment on this route")
            self.retryIncomingPull(on: connection, offer: offer, proof: proof, endpoints: alternatives,
                                   tryReverseOnFailure: tryReverseOnFailure)
        }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            MainActor.assumeIsolated {
                guard let self, let connection, self.pullConnection === connection else { return }
                switch state {
                case .ready:
                    Self.log.info("Cube pull TCP connected")
                    connection.send(content: proof.token(offer.confirmsPairing ? .confirmedPull : .pull),
                                    completion: .contentProcessed { _ in })
                    self.waitForPullAcknowledgment(on: connection, offer: offer, proof: proof) {
                        self.retryIncomingPull(on: connection, offer: offer, proof: proof, endpoints: alternatives,
                                               tryReverseOnFailure: tryReverseOnFailure)
                    }
                case let .failed(error):
                    Self.log.error("Cube pull connection failed: \(String(describing: error), privacy: .public)")
                    self.retryIncomingPull(on: connection, offer: offer, proof: proof, endpoints: alternatives,
                                           tryReverseOnFailure: tryReverseOnFailure)
                case .cancelled:
                    self.retryIncomingPull(on: connection, offer: offer, proof: proof, endpoints: alternatives,
                                           tryReverseOnFailure: tryReverseOnFailure)
                default: break
                }
            }
        }
        connection.start(queue: .main)
    }

    private func waitForPullAcknowledgment(on connection: NWConnection, offer: Offer, proof: PairingProof,
                                           reverseNonce: Data? = nil, failed: @escaping @MainActor () -> Void) {
        connection.receive(minimumIncompleteLength: 32, maximumLength: 32) { [weak self, weak connection] data, _, ended, error in
            MainActor.assumeIsolated {
                guard let self, let connection, self.pullConnection === connection else { return }
                let authenticated = if let reverseNonce { proof.matches(data, .reversePullAcknowledgment, payload: reverseNonce) }
                    else { proof.matches(data, .pullAcknowledgment) }
                guard authenticated else {
                    Self.log.error("Cube pull acknowledgment missing (bytes: \(data?.count ?? 0), EOF: \(ended), error: \(String(describing: error), privacy: .public))")
                    failed()
                    return
                }
                self.pullSetupTimeout?.cancel()
                self.pullSetupTimeout = nil
                self.pullAcknowledged = true
                self.pullUsesReverseRoute = reverseNonce != nil
                Self.log.notice("Received cube pull acknowledgment (reverse: \(reverseNonce != nil, privacy: .public))")
                if let pending = self.pendingPullMessage { self.sendPull(pending, on: connection) }
                if self.completing {
                    self.commitIncomingPull(on: connection, proof: proof, confirmsPairing: offer.confirmsPairing)
                }
            }
        }
    }

    private func retryIncomingPull(on connection: NWConnection, offer: Offer, proof: PairingProof,
                                   endpoints: ArraySlice<NWEndpoint>, tryReverseOnFailure: Bool) {
        guard !pullAcknowledged else { pullConnectionEnded(); return }
        pullSetupTimeout?.cancel()
        pullSetupTimeout = nil
        pullConnection = nil
        connection.cancel()
        connectIncomingPull(offer, proof: proof, endpoints: endpoints, tryReverseOnFailure: tryReverseOnFailure)
    }

    func trackIncomingPull(_ pull: Double) {
        guard pullingOffer != nil, !completing else { return }
        let value = UInt8((min(1, max(0, pull)) * 250).rounded())
        if pullAcknowledged, let connection = pullConnection { sendPull(value, on: connection) }
        else { pendingPullMessage = value }
    }

    func cancelIncomingPull() {
        guard var offer = pullingOffer, !completing else { return }
        if pullAcknowledged {
            // The sender will advertise a fresh deadline after the held connection closes.
            offer.expiresAt = max(offer.expiresAt, .now.addingTimeInterval(4))
            restoringOffer = offer
            if let index = offers.firstIndex(where: { $0.id == offer.id }) { offers[index] = offer }
            else { offers.append(offer) }
        }
        clearPullConnection()
        monitorIncomingDeadline()
    }

    @discardableResult
    func accept(_ offer: Offer, releasePose: PortalFilePreview.Pose?) -> Bool {
        guard PortalLink.hasPhonePhotoAccess else { return false }
        guard link.needsPairing, !completing, outgoing == nil, claim == nil,
              let proof = proof(for: offer) else { return false }
        if offer.supportsLivePull {
            guard pullingOffer?.id == offer.id || beginIncomingPull(offer) else { return false }
        } else {
            guard offers.contains(where: { $0.id == offer.id && $0.expiresAt > .now }) else {
                departIncoming(offer, reason: .expired, remote: true)
                return false
            }
        }
        departure = nil
        acceptedOffer = offer
        acceptedReleasePose = releasePose
        completing = true
        if !offer.supportsLivePull {
            beginLegacyClaim(offer, proof: proof)
        } else if pullAcknowledged, let connection = pullConnection {
            commitIncomingPull(on: connection, proof: proof, confirmsPairing: offer.confirmsPairing)
        }
        return true
    }

    private func beginLegacyClaim(_ offer: Offer, proof: PairingProof) {
        let connection = NWConnection(to: offer.endpoint, using: PhonePeerDiscovery.tcpParameters())
        reserve(connection)
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            MainActor.assumeIsolated {
                guard let self, let connection, self.claim === connection else { return }
                switch state {
                case .ready:
                    self.requestClaim(on: connection, message: proof.token(.claim), proof: proof)
                case .failed, .cancelled:
                    self.failClaim()
                default: break
                }
            }
        }
        connection.start(queue: .main)
    }

    private func commitIncomingPull(on connection: NWConnection, proof: PairingProof, confirmsPairing: Bool) {
        Self.log.notice("Committing cube pull")
        let reverse = pullUsesReverseRoute
        takeClaim(from: connection, keepPortal: confirmsPairing)
        if reverse {
            startConfirmedPairingListener(on: connection, proof: proof, outgoing: false)
        } else if confirmsPairing {
            claimConfirmation = ClaimConfirmation(proof: proof, outgoing: false)
            connection.send(content: Data([PullMessage.commit]), completion: .contentProcessed { _ in })
            receiveConfirmedListenerReply(on: connection, proof: proof)
        } else {
            requestClaim(on: connection, message: Data([PullMessage.commit]), proof: proof)
        }
    }

    private func receiveConfirmedListenerReply(on connection: NWConnection, proof: PairingProof) {
        connection.receive(minimumIncompleteLength: 34, maximumLength: 34) { [weak self, weak connection] data, _, ended, error in
            MainActor.assumeIsolated {
                guard let self, let connection, self.claim === connection else { return }
                guard let data, data.count == 34 else {
                    Self.log.error("iPhone pairing listener response ended before its acknowledgment (bytes: \(data?.count ?? 0), EOF: \(ended), error: \(String(describing: error), privacy: .public))")
                    self.failClaim()
                    return
                }
                let payload = Data(data.prefix(2))
                if proof.matches(Data(data.dropFirst(2)), .rejected, payload: payload) {
                    self.failClaim(message: String(localized: "The other iPhone couldn’t start pairing. Try again."))
                    return
                }
                let value = payload.reduce(UInt16(0)) { ($0 << 8) | UInt16($1) }
                guard value != 0, let port = NWEndpoint.Port(rawValue: value),
                      proof.matches(Data(data.dropFirst(2)), .acknowledgment, payload: payload) else {
                    Self.log.error("iPhone pairing listener returned an invalid acknowledgment")
                    self.failClaim()
                    return
                }
                let endpoint = PhonePeerDiscovery.endpoint(for: connection, port: port)
                Self.log.info("Starting iPhone pairing TLS client (route: \(endpoint?.pairingRouteKind ?? "discovery", privacy: .public))")
                guard self.link.beginPhonePairing(secret: proof.secret, listens: false, requiresConfirmation: true,
                                                  endpoint: endpoint) else {
                    self.failClaim(message: self.link.issue)
                    return
                }
                self.receiveConfirmation(on: connection, proof: proof)
            }
        }
    }

    private func requestClaim(on connection: NWConnection, message: Data, proof: PairingProof) {
        connection.send(content: message, completion: .contentProcessed { _ in })
        connection.receive(minimumIncompleteLength: 32, maximumLength: 32) { data, _, ended, error in
            MainActor.assumeIsolated {
                guard self.claim === connection else { return }
                guard proof.matches(data, .acknowledgment) else {
                    Self.log.error("Legacy cube acknowledgment missing (bytes: \(data?.count ?? 0), EOF: \(ended), error: \(String(describing: error), privacy: .public))")
                    self.failClaim()
                    return
                }
                if self.link.beginPhonePairing(secret: proof.secret, listens: false) {
                    self.clearClaim()
                } else {
                    self.failClaim(message: self.link.issue)
                }
            }
        }
    }

    private func sendPull(_ value: UInt8, on connection: NWConnection) {
        guard value != lastPullMessage else { return }
        lastPullMessage = value
        connection.send(content: Data([value]), completion: .contentProcessed { _ in })
    }

    private func clearPullConnection(cancel: Bool = true, keepPortal: Bool = false) {
        stopReversePullListener()
        let connection = pullConnection
        pullConnection = nil
        if cancel { connection?.cancel() }
        pullSetupTimeout?.cancel()
        pullSetupTimeout = nil
        pullAcknowledged = false
        pullUsesReverseRoute = false
        pendingPullMessage = nil
        lastPullMessage = nil
        pullingOffer = nil
        if !keepPortal { remotePull = nil }
    }

    private func takeClaim(from connection: NWConnection, keepPortal: Bool) {
        clearPullConnection(cancel: false, keepPortal: keepPortal)
        reserve(connection, timeout: keepPortal ? 24 : 8)
    }

    private func pullConnectionEnded() {
        if completing {
            failClaim()
        } else if var invitation = outgoing, let listener {
            clearPullConnection()
            invitation.expiresAt = .now.addingTimeInterval(Self.offerDuration)
            outgoing = invitation
            advertise(invitation, on: listener)
            scheduleOfferTimeout(invitation)
            if let browser { findReversePullRequest(in: browser.browseResults) }
        } else {
            cancelIncomingPull()
        }
    }

    private func receiveClaim(on connection: NWConnection, invitation: OutgoingOffer) {
        guard PortalLink.hasPhonePhotoAccess else { connection.cancel(); return }
        guard let proof = Self.proof(using: invitation.parking.key, remoteKey: invitation.target.key,
                                     offerKey: invitation.parking.id, targetKey: invitation.target.key) else {
            connection.cancel()
            return
        }
        let id = ObjectIdentifier(connection)
        pendingClaims[id] = connection
        connection.receive(minimumIncompleteLength: 32, maximumLength: 32) { [weak self, weak connection] data, _, _, _ in
            MainActor.assumeIsolated {
                guard let self, let connection, self.pendingClaims.removeValue(forKey: id) != nil else { return }
                guard self.outgoing?.parking.id == invitation.parking.id, self.claim == nil, !self.completing else {
                    connection.cancel()
                    return
                }
                if proof.matches(data, .decline) {
                    connection.cancel()
                    self.departOutgoing(.declined, message: String(localized: "Other iPhone sent cube back."))
                    return
                }
                // A decline on a second connection may arrive before EOF on the pull connection.
                guard self.pullConnection == nil else {
                    connection.cancel()
                    return
                }
                let confirmsPairing = proof.matches(data, .confirmedPull)
                if confirmsPairing || proof.matches(data, .pull) {
                    self.activateOutgoingPull(on: connection, invitation: invitation, proof: proof,
                                              confirmsPairing: confirmsPairing)
                } else if proof.matches(data, .claim) {
                    self.offerTimeout?.cancel()
                    self.offerTimeout = nil
                    self.reserve(connection)
                    self.acknowledgeClaim(on: connection, proof: proof)
                } else {
                    connection.cancel()
                }
            }
        }
        connection.start(queue: .main)
        Task { [weak self, weak connection] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            guard let self, let connection, self.pendingClaims[id] === connection else { return }
            self.pendingClaims.removeValue(forKey: id)
            connection.cancel()
        }
    }

    private func activateOutgoingPull(on connection: NWConnection, invitation: OutgoingOffer, proof: PairingProof,
                                      confirmsPairing: Bool, reverseNonce: Data? = nil) {
        Self.log.notice("Authenticated incoming cube pull on the source (reverse: \(reverseNonce != nil, privacy: .public))")
        cancelReversePullDial()
        offerTimeout?.cancel()
        offerTimeout = nil
        pullConnection = connection
        remotePull = invitation.parking.pull
        let acknowledgment = if let reverseNonce { proof.token(.reversePullAcknowledgment, payload: reverseNonce) }
            else { proof.token(.pullAcknowledgment) }
        connection.send(content: acknowledgment, completion: .contentProcessed { _ in })
        receivePull(on: connection, proof: proof, confirmsPairing: confirmsPairing, reverse: reverseNonce != nil)
    }

    private func receivePull(on connection: NWConnection, proof: PairingProof, confirmsPairing: Bool, reverse: Bool) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self, weak connection] data, _, _, _ in
            MainActor.assumeIsolated {
                guard let self, let connection, self.pullConnection === connection else { return }
                switch data?.first {
                case PullMessage.commit:
                    Self.log.notice("Received cube pull commit on the source")
                    self.takeClaim(from: connection, keepPortal: confirmsPairing)
                    if reverse {
                        self.claimConfirmation = ClaimConfirmation(proof: proof, outgoing: true)
                        self.receiveConfirmedListenerReply(on: connection, proof: proof)
                    } else if confirmsPairing {
                        self.startConfirmedPairingListener(on: connection, proof: proof, outgoing: true)
                    } else {
                        self.acknowledgeClaim(on: connection, proof: proof)
                    }
                case PullMessage.decline:
                    self.departOutgoing(.declined, message: String(localized: "Other iPhone sent cube back."))
                case let value? where value <= 250:
                    let pull = Double(value) / 250
                    if self.remotePull != pull { self.remotePull = pull }
                    self.receivePull(on: connection, proof: proof, confirmsPairing: confirmsPairing, reverse: reverse)
                default:
                    self.pullConnectionEnded()
                }
            }
        }
    }

    private func startConfirmedPairingListener(on connection: NWConnection, proof: PairingProof, outgoing: Bool) {
        claimConfirmation = ClaimConfirmation(proof: proof, outgoing: outgoing)
        let prefix = outgoing ? Data() : Data([PullMessage.commit])
        let started = link.beginPhonePairing(secret: proof.secret, listens: true, requiresConfirmation: true) { [weak self, weak connection] port in
            guard let self, let connection, self.claim === connection else { return }
            connection.send(content: prefix + proof.listenerReply(port: port), completion: .contentProcessed { error in
                MainActor.assumeIsolated {
                    guard self.claim === connection else { return }
                    if let error {
                        Self.log.error("Could not send iPhone pairing listener acknowledgment: \(String(describing: error), privacy: .public)")
                        self.failClaim()
                    }
                }
            })
        }
        if started {
            receiveConfirmation(on: connection, proof: proof)
        } else {
            let message = link.issue
            Self.log.error("Could not prepare iPhone pairing listener: \(message ?? "unknown", privacy: .public)")
            connection.send(content: prefix + proof.listenerReply(port: nil), completion: .contentProcessed { error in
                MainActor.assumeIsolated {
                    guard self.claim === connection, error != nil else { return }
                    self.failClaim(message: message, cancelLink: false)
                }
            })
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in
                MainActor.assumeIsolated {
                    guard self.claim === connection else { return }
                    self.failClaim(message: message, cancelLink: false)
                }
            }
        }
    }

    private func acknowledgeClaim(on connection: NWConnection, proof: PairingProof) {
        guard link.beginPhonePairing(secret: proof.secret, listens: true) else {
            Self.log.error("Could not prepare legacy iPhone pairing: \(self.link.issue ?? "unknown", privacy: .public)")
            failClaim(message: link.issue)
            return
        }
        // The legacy peer closes the stream after reading the acknowledgment.
        connection.send(content: proof.token(.acknowledgment),
                        completion: .contentProcessed { [weak self, weak connection] error in
            MainActor.assumeIsolated {
                guard let self, let connection, self.claim === connection else { return }
                if let error {
                    Self.log.error("Could not acknowledge cube claim: \(String(describing: error), privacy: .public)")
                    self.failClaim()
                }
            }
        })
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self, weak connection] _, _, _, _ in
            MainActor.assumeIsolated {
                guard let self, let connection, self.claim === connection else { return }
                self.clearClaim()
            }
        }
    }

    private func receiveConfirmation(on connection: NWConnection, proof: PairingProof) {
        connection.receive(minimumIncompleteLength: 40, maximumLength: 40) { [weak self, weak connection] data, _, ended, error in
            MainActor.assumeIsolated {
                guard let self, let connection, self.claim === connection, let confirmation = self.claimConfirmation else { return }
                if proof.matchesConfirmation(data, .ready), !confirmation.peerReady {
                    self.claimConfirmation?.peerReady = true
                    self.finishIfReady(on: connection)
                    self.receiveConfirmation(on: connection, proof: proof)
                } else if !confirmation.outgoing, confirmation.locallyReady, confirmation.peerReady,
                          let closeAt = proof.finishDate(from: data) {
                    self.claimConfirmation?.closeAt = closeAt
                    self.acknowledgeCompletion(on: connection, proof: proof, closeAt: closeAt)
                } else if confirmation.outgoing, let closeAt = confirmation.closeAt,
                          proof.matchesConfirmation(data, .finished, closeAt: closeAt) {
                    self.completePairing()
                } else {
                    Self.log.error("iPhone pairing confirmation ended (bytes: \(data?.count ?? 0), EOF: \(ended), error: \(String(describing: error), privacy: .public))")
                    self.failClaim()
                }
            }
        }
    }

    private func acknowledgeCompletion(on connection: NWConnection, proof: PairingProof, closeAt: Date) {
        connection.send(content: proof.confirmation(.finished, closeAt: closeAt), completion: .contentProcessed { error in
            MainActor.assumeIsolated {
                guard self.claim === connection else { return }
                if let error {
                    Self.log.error("Could not confirm iPhone pairing completion: \(String(describing: error), privacy: .public)")
                    self.failClaim()
                } else {
                    // Keep the socket alive until the sender reads the acknowledgment and closes it.
                    self.claim = nil
                    self.completePairing()
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in
                        connection.cancel()
                    }
                }
            }
        })
    }

    private func finishIfReady(on connection: NWConnection) {
        guard let confirmation = claimConfirmation, confirmation.outgoing, confirmation.locallyReady,
              confirmation.peerReady, confirmation.closeAt == nil else { return }
        let closeAt = Date.now.addingTimeInterval(0.18)
        claimConfirmation?.closeAt = closeAt
        sendConfirmation(.finish, on: connection, proof: confirmation.proof, closeAt: closeAt)
    }

    private func sendConfirmation(_ message: PairingProof.Message, on connection: NWConnection, proof: PairingProof,
                                  closeAt: Date? = nil) {
        connection.send(content: proof.confirmation(message, closeAt: closeAt),
                        completion: .contentProcessed { [weak self, weak connection] error in
            MainActor.assumeIsolated {
                guard let self, let connection, self.claim === connection, let error else { return }
                Self.log.error("Could not send iPhone pairing confirmation: \(String(describing: error), privacy: .public)")
                self.failClaim()
            }
        })
    }

    private func proof(for offer: Offer) -> PairingProof? {
        guard let key = presenceKey else { return nil }
        return Self.proof(using: key, remoteKey: offer.key, offerKey: offer.key,
                          targetKey: key.publicKey.rawRepresentation)
    }

    private static func proof(using key: Curve25519.KeyAgreement.PrivateKey, remoteKey: Data,
                              offerKey: Data, targetKey: Data) -> PairingProof? {
        guard let publicKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: remoteKey),
              let shared = try? key.sharedSecretFromKeyAgreement(with: publicKey) else { return nil }
        let material = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data("portal-cube-v2".utf8),
                                                      sharedInfo: offerKey + targetKey, outputByteCount: 48)
        return material.withUnsafeBytes {
            PairingProof(secret: $0.prefix(16).map { String(format: "%02x", $0) }.joined(),
                         key: SymmetricKey(data: Data($0.dropFirst(16))))
        }
    }

    private func reserve(_ connection: NWConnection, timeout: Int = 8) {
        claim = connection
        completing = true
        issue = nil
        claimTimeout = Task { [weak self, weak connection] in
            do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
            guard let self, let connection, self.claim === connection else { return }
            Self.log.error("Cube claim timed out")
            self.failClaim()
        }
    }

    private func cancelPairing(_ confirmation: ClaimConfirmation?) {
        if let confirmation {
            link.abortUnconfirmedPhonePairing(secret: confirmation.proof.secret)
        } else {
            link.cancelPairing()
        }
    }

    private func failClaim(message: String? = nil, cancelLink: Bool = true) {
        Self.log.info("Cube claim ended without confirmation (committed: \(self.claim != nil, privacy: .public))")
        let message = message ?? String(localized: "Couldn’t connect. Try again.")
        if outgoing != nil {
            departOutgoing(.withdrawn, message: message, cancelLink: cancelLink)
        } else if let offer = acceptedOffer ?? pullingOffer {
            departIncoming(offer, reason: .withdrawn, remote: false, cancelLink: cancelLink)
            issue = message
        } else {
            let confirmation = claimConfirmation
            resetAcceptance()
            if cancelLink { cancelPairing(confirmation) }
            issue = message
            startDiscovery()
        }
    }

    private func clearClaim() {
        claimTimeout?.cancel()
        claimTimeout = nil
        let retiredClaim = claim
        claim = nil
        claimConfirmation = nil
        retiredClaim?.cancel()
    }

    private func resetOutgoing() {
        stopOutgoingPreview()
        cancelReversePullDial()
        attemptedReversePullRequests.removeAll()
        offerTimeout?.cancel()
        offerTimeout = nil
        clearPullConnection()
        clearClaim()
        let retiredClaims = pendingClaims.values
        pendingClaims.removeAll()
        for connection in retiredClaims { connection.cancel() }
        completing = false
        listener?.cancel()
        listener = nil
        outgoing = nil
        parking = nil
        cancelNearbySelection()
    }

    private func resetAcceptance() {
        acceptedOffer = nil
        acceptedReleasePose = nil
        restoringOffer = nil
        clearPullConnection()
        clearClaim()
        completing = false
    }

    private func stopDiscovery() {
        discoveryRetry?.cancel()
        discoveryRetry = nil
        stopIncomingPreview()
        stopOutgoingPreview()
        cancelNearbySelection()
        pausePresence()
        presenceKey = nil
        stopBrowsing()
    }

    private func stopBrowsing() {
        nearbyPhones = []
        discoveryTimeout?.cancel()
        discoveryTimeout = nil
        let previousBrowser = browser
        browser = nil
        previousBrowser?.cancel()
        if !offers.isEmpty { offers = [] }
        visibleOfferID = nil
    }
}

private extension NWEndpoint {
    var pairingRouteKind: String {
        switch self {
        case .hostPort(.ipv4, _): "IPv4"
        case .hostPort(.ipv6, _): "IPv6"
        case .service(_, _, _, .some): "scoped Bonjour"
        case .service: "Bonjour"
        default: "other"
        }
    }
}

@MainActor
private final class PhoneCubePreviewConnection {
    private let connection: NWConnection
    private let localKey: Curve25519.KeyAgreement.PrivateKey
    private let sending: Bool
    private var key: SymmetricKey?
    private var pending: PhonePeerPairing.HeldPreview?
    private var previous: PhonePeerPairing.HeldPreview?
    private var sequence: UInt64 = 0
    private var sessionNonce: Data
    private var sendTask: Task<Void, Never>?
    private var readyTimeout: Task<Void, Never>?
    private var ready = false
    private var closed = false

    var onClose: (() -> Void)?
    var onSample: ((PhonePeerPairing.HeldPreview) -> Void)?

    init?(to endpoint: NWEndpoint, localKey: Curve25519.KeyAgreement.PrivateKey, targetKey: Data) {
        guard let key = Self.sessionKey(localKey, remote: targetKey) else { return nil }
        connection = NWConnection(to: endpoint, using: PhonePeerDiscovery.tcpParameters())
        self.localKey = localKey
        self.key = key
        sessionNonce = Data(ChaChaPoly.Nonce())
        sending = true
    }

    init(connection: NWConnection, localKey: Curve25519.KeyAgreement.PrivateKey) {
        self.connection = connection
        self.localKey = localKey
        sessionNonce = Data()
        sending = false
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                switch state {
                case .ready:
                    PhonePeerPairing.log.info("Held cube preview TCP connected (sender: \(self.sending, privacy: .public))")
                    self.readyTimeout?.cancel()
                    self.readyTimeout = nil
                    if self.sending {
                        self.send(self.localKey.publicKey.rawRepresentation + self.sessionNonce)
                        self.ready = true
                        self.scheduleSample()
                        self.watchReceiver()
                    } else {
                        self.receiveHello()
                    }
                case .failed, .cancelled:
                    self.close()
                default: break
                }
            }
        }
        if sending {
            readyTimeout = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(1300)) } catch { return }
                self?.close()
            }
        }
        connection.start(queue: .main)
    }

    func publish(_ sample: PhonePeerPairing.HeldPreview) {
        pending = sample
        scheduleSample()
    }

    func close() {
        guard !closed else { return }
        closed = true
        readyTimeout?.cancel()
        readyTimeout = nil
        sendTask?.cancel()
        connection.stateUpdateHandler = nil
        connection.cancel()
        let handler = onClose
        onClose = nil
        onSample = nil
        handler?()
    }

    private func watchReceiver() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in
            MainActor.assumeIsolated { self?.close() }
        }
    }

    private func scheduleSample() {
        guard ready, !closed, sendTask == nil, let pending, previous != pending, let key else { return }
        let fraction = min(2, max(-2, pending.fraction))
        let width = min(2000, max(0, pending.width ?? 0))
        let angle = min(180, max(-180, pending.angle ?? 0))
        let encodedFraction = UInt16((fraction + 2) * 1000)
        let encodedWidth = UInt16(width * 10)
        let encodedAngle = pending.angle.map { _ in UInt16((angle + 180) * 10) + 1 } ?? 0
        let payload = Data([Self.coordinate(pending.pull), pending.pose.height])
            + Self.bytes(encodedFraction) + Self.bytes(encodedWidth) + Self.bytes(encodedAngle)
        guard let box = try? ChaChaPoly.seal(payload, using: key, authenticating: nextSequence()) else {
            close()
            return
        }
        previous = pending
        send(box.combined)
        sendTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(33)) } catch { return }
            self?.sendTask = nil
            self?.scheduleSample()
        }
    }

    private func receiveHello() {
        receive(44) { [weak self] hello in
            guard let self else { return }
            let remoteKey = Data(hello.prefix(32))
            guard let key = Self.sessionKey(self.localKey, remote: remoteKey) else { self.close(); return }
            self.sessionNonce = Data(hello.suffix(12))
            self.receiveSample(using: key, id: remoteKey)
        }
    }

    private func receiveSample(using key: SymmetricKey, id: Data) {
        // ChaChaPoly adds its 12-byte nonce and 16-byte tag to the eight pose bytes.
        receive(36) { [weak self] packet in
            guard let self else { return }
            guard let box = try? ChaChaPoly.SealedBox(combined: packet),
                  let payload = try? ChaChaPoly.open(box, using: key, authenticating: self.nextSequence()),
                  payload.count == 8 else { self.close(); return }
            let fraction = CGFloat(Self.decode(payload, at: 2)) / 1000 - 2
            let width = Self.decode(payload, at: 4)
            let angle = Self.decode(payload, at: 6)
            guard (-2...2).contains(fraction), width <= 20_000, angle <= 3601 else { self.close(); return }
            self.onSample?(.init(id: id, pull: Double(payload[0]) / 255,
                                 pose: .init(height: payload[1], fraction: Self.coordinate(fraction)),
                                 fraction: fraction, width: width == 0 ? nil : CGFloat(width) / 10,
                                 angle: angle == 0 ? nil : CGFloat(angle - 1) / 10 - 180))
            if !self.closed { self.receiveSample(using: key, id: id) }
        }
    }

    private static func bytes(_ value: UInt16) -> Data {
        Data([UInt8(value >> 8), UInt8(truncatingIfNeeded: value)])
    }

    private static func decode(_ data: Data, at index: Int) -> UInt16 {
        UInt16(data[index]) << 8 | UInt16(data[index + 1])
    }

    private func nextSequence() -> Data {
        var value = sequence.bigEndian
        sequence += 1
        return sessionNonce + withUnsafeBytes(of: &value) { Data($0) }
    }

    private func send(_ payload: Data) {
        connection.send(content: payload, completion: .contentProcessed { [weak self] error in
            MainActor.assumeIsolated { if error != nil { self?.close() } }
        })
    }

    private func receive(_ count: Int, handler: @escaping (Data) -> Void) {
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self] data, _, _, error in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                guard let data, data.count == count, error == nil else { self.close(); return }
                handler(data)
            }
        }
    }

    static func coordinate<T: BinaryFloatingPoint>(_ value: T) -> UInt8 {
        UInt8((min(1, max(0, value)) * 255).rounded())
    }

    private static func sessionKey(_ local: Curve25519.KeyAgreement.PrivateKey, remote: Data) -> SymmetricKey? {
        guard let publicKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: remote),
              let shared = try? local.sharedSecretFromKeyAgreement(with: publicKey) else { return nil }
        return shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data("portal-cube-held-v1".utf8),
                                             sharedInfo: Data(), outputByteCount: 32)
    }
}

struct PhonePeerCube: View {
    enum Mode {
        case sending, receiving
    }

    @ObservedObject var pairing: PhonePeerPairing
    let portal: PortalControls
    let effects: PortalEffects
    let mode: Mode
    let closing: Bool
    var heldPreview: PhonePeerPairing.HeldPreview? = nil
    var allowsIncomingGrip = false
    let close: () -> Void
    let dismiss: () -> Void
    let requestClose: () -> Void
    var onIncomingRelease: (PhonePeerPairing.Offer.ID, CGPoint, CGFloat, Double) -> Void = { _, _, _, _ in }
    var onIncomingAbort: (PhonePeerPairing.Offer.ID) -> (center: CGPoint, width: CGFloat, angle: Double)? = { _ in nil }
    var onOutgoingReturn: (Data, CGPoint, CGFloat, Double) -> Bool = { _, _, _, _ in false }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var drag: Grip?
    @State private var offset = CGSize.zero
    @State private var flight: Flight?
    @State private var selectedOffer: Data?
    @State private var acceptedOffer: PhonePeerPairing.Offer?
    @State private var releasedOffer: PhonePeerPairing.Offer.ID?
    @State private var revealedIncoming: Data?
    @State private var announcedOffers: Set<Data> = []
    @State private var visibleHeldPreview: Data?
    @State private var senderCubeAway = false
    @State private var visibleOutgoingOffer: Data?
    @State private var parkedSince = Date.now
    @State private var releasedPortalPull: Double?
    @State private var closingPresentation: ClosingPresentation?
    @State private var nearbyPickerPresented = false
    @ScaledMetric(relativeTo: .subheadline) private var waitingCueFontSize = 15 * TrialPortalCue.labelSizeScale
    @State private var closingDrop: CGFloat = 0
    @State private var closingOpacity = 1.0

    private static let parkedPreviewID = UUID()
    private static let incomingReleaseDistance: CGFloat = 55
    private static let aspect = 1344.0 / 1170
    private static let image = Bundle.main.url(forResource: "Portal Cube", withExtension: "png")
        .flatMap { UIImage(contentsOfFile: $0.path) }

    private enum Aperture: Equatable {
        case entering, exiting
    }

    private final class Grip {
        let outgoingID: Data?
        let incoming: PhonePeerPairing.Offer?
        let startedAt: Date
        let incomingLayout: PortalFilePreview.Layout?
        var leftmost: CGFloat = 0
        var lastIncomingPull: Double?
        var thresholdFeedbackReady = false

        init(outgoingID: Data? = nil, incoming: PhonePeerPairing.Offer? = nil,
             incomingLayout: PortalFilePreview.Layout? = nil, startedAt: Date = .now) {
            self.outgoingID = outgoingID
            self.incoming = incoming
            self.incomingLayout = incomingLayout
            self.startedAt = startedAt
        }
    }

    private enum IncomingDrop {
        case accept, returnToSender
    }

    private struct Flight {
        var position: CGPoint
        var width: CGFloat
        var angle: Double
        var opacity = 1.0
        var fall: Fall? = nil
    }

    private struct Fall {
        static let duration: TimeInterval = 0.56
        let startedAt: Date
        let displacement: CGSize

        func position(from start: CGPoint, at date: Date) -> CGPoint {
            let progress = CGFloat(min(1, max(0, date.timeIntervalSince(startedAt) / Self.duration)))
            return CGPoint(x: start.x + displacement.width * (2 * progress - progress * progress),
                           y: start.y + displacement.height * progress * progress)
        }
    }

    private struct CuePose {
        enum Kind {
            case receiving(name: String, restingOriginX: CGFloat)
            case waiting
        }

        let kind: Kind
        let exiting: Bool
    }

    private struct CubePose {
        let position: CGPoint
        let width: CGFloat
        let angle: Double
        let opacity: Double
        let cue: CuePose?
    }

    private struct ClosingPresentation {
        let cube: CubePose?
        let waitingForPeer: Bool
        let issue: String?
        let incoming: PhonePeerPairing.Offer?
        let offers: [PhonePeerPairing.Offer]
    }

    private var incoming: PhonePeerPairing.Offer? {
        guard mode == .receiving else { return nil }
        if let drag { return drag.incoming }
        if pairing.departure?.outgoing == false { return nil }
        let preferredOffer = selectedOffer ?? visibleHeldPreview
        return acceptedOffer ?? pairing.offers.first(where: { $0.id == preferredOffer }) ?? pairing.offers.first
    }

    private var offeredHeight: CGFloat? {
        mode == .sending ? pairing.offeredHeight : nil
    }

    private var parkedHeight: CGFloat? { offeredHeight ?? incoming?.height }
    private var isHeldPreview: Bool {
        heldPreview != nil && drag?.incoming == nil && releasedOffer == nil && flight == nil
    }
    private var senderIsWaiting: Bool { mode == .sending && (pairing.remotePull != nil || pairing.completing) }

    private var confirmedReceipt: PhonePeerPairing.CubeReceipt? {
        guard let receipt = pairing.receivedCube else { return nil }
        let id = mode == .sending ? visibleOutgoingOffer : releasedOffer
        return receipt.id == id ? receipt : nil
    }

    private var aperture: Aperture? {
        if offeredHeight != nil { return .entering }
        if incoming != nil || heldPreview != nil { return .exiting }
        return nil
    }

    private var portalPull: Double? {
        switch aperture {
        case .entering: pairing.remotePull ?? pairing.offeredPull
        case .exiting: releasedPortalPull ?? heldPreview?.pull ?? incoming?.pull
        case nil: nil
        }
    }

    private var activeDeparture: PhonePeerPairing.Departure? {
        guard let departure = pairing.departure, departure.outgoing == (mode == .sending) else { return nil }
        return departure
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let bounds = geometry.frame(in: .global)
            let width = min(215, size.width * 0.54)
            ZStack {
                let wasSending = mode == .sending && (offeredHeight != nil || activeDeparture != nil || confirmedReceipt != nil)
                let sending = closingPresentation?.waitingForPeer ?? wasSending
                Color.black.opacity(isHeldPreview ? 0 : (sending ? 0.87 : 0.62) * closingOpacity)
                    .allowsHitTesting(!isHeldPreview)
                if !isHeldPreview {
                    effects.environment(\.portalTabActive, true)
                    controls
                        .opacity(closingOpacity)
                        .allowsHitTesting(!closing && !pairing.completing)
                        .accessibilityHidden(closing)
                        .zIndex(3)
                }
                if let image = Self.image {
                    let staticPose = (drag != nil || flight != nil || releasedOffer != nil) && flight?.fall == nil
                    TimelineView(.animation(minimumInterval: 1.0 / 60, paused: closing || reduceMotion || staticPose)) { tick in
                        let pose = if let closingPresentation {
                            closingPresentation.cube
                        } else {
                            cubePose(in: size, width: width, at: tick.date)
                        }
                        if let pose {
                            ZStack {
                                cube(image, pose: pose, bounds: bounds)
                                    .zIndex(1)
                                if let cuePose = pose.cue {
                                    cue(for: pose, in: size, cuePose: cuePose)
                                        .zIndex(2)
                                }
                            }
                            .frame(width: size.width, height: size.height)
                            .offset(y: closingDrop)
                            .opacity(closing && reduceMotion ? closingOpacity : 1)
                        }
                    }
                }
                if mode == .receiving {
                    IncomingCubeTouches(hitFrame: incomingGripFrame(in: size, width: width)) { state, translation in
                        handleIncomingPan(state, translation: translation, bounds: bounds, width: width)
                    }
                    .frame(width: size.width, height: size.height)
                    .accessibilityHidden(true)
                    .zIndex(2)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.26), value: offeredHeight)
            .onChange(of: isHeldPreview ? nil : portalPull, initial: true) { _, value in
                guard !isHeldPreview, !closing, flight == nil, activeDeparture == nil, confirmedReceipt == nil,
                      releasedOffer == nil, drag == nil else { return }
                portal.trackInvitation(value.flatMap { $0 > 0 ? $0 : nil }, aperture == .exiting)
            }
            .onChange(of: senderIsWaiting, initial: true) { _, waiting in
                guard activeDeparture == nil, confirmedReceipt == nil else { return }
                if waiting {
                    cancelSenderHold()
                    portal.trackInvitation(portalPull, false)
                }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) { senderCubeAway = waiting }
            }
            .onChange(of: pairing.offeredID, initial: true) { _, id in
                if mode == .sending, let id {
                    visibleOutgoingOffer = id
                    parkedSince = .now
                }
            }
            .onChange(of: heldPreview?.id, initial: true) { _, id in
                if isHeldPreview, let id { visibleHeldPreview = id }
            }
            .onChange(of: incoming, initial: true) { _, offer in
                if !closing { pairing.showIncomingOffer(offer) }
            }
            .onDisappear {
                abortReleasedCube()
                endSenderHold()
                if mode == .receiving { pairing.cancelIncomingPull() }
                portal.endInvitationDrag(false)
                portal.trackInvitation(nil, false)
            }
            .task(id: closing) {
                if closing { await animateClose(in: bounds, width: width) }
            }
            .task(id: confirmedReceipt?.id) {
                guard let receipt = confirmedReceipt else { return }
                await finishConfirmedPairing(receipt)
            }
            .task(id: closing ? nil : incoming?.id) {
                guard !closing, let incoming else { return }
                selectedOffer = incoming.id
                parkedSince = .now
                do {
                    if !reduceMotion && visibleHeldPreview != incoming.id { try await Task.sleep(for: .milliseconds(35)) }
                    if announcedOffers.insert(incoming.id).inserted { portal.trialLiftFeedback() }
                    withAnimation(reduceMotion || visibleHeldPreview == incoming.id ? nil : .easeOut(duration: 0.28)) {
                        revealedIncoming = incoming.id
                    }
                } catch {}
            }
            .task(id: closing || drag?.incoming != nil ? nil : activeDeparture?.id) {
                guard !closing, drag?.incoming == nil, let departure = activeDeparture else { return }
                await animateDeparture(departure, in: bounds, width: width)
            }
            .onChange(of: pairing.completing) { _, value in
                if value {
                    cancelSenderHold()
                    return
                }
                guard activeDeparture == nil, confirmedReceipt == nil else { return }
                abortReleasedCube()
                acceptedOffer = nil
                if drag?.incoming == nil, incoming != nil, releasedOffer == nil { portal.trackInvitation(portalPull, true) }
            }
            .onChange(of: scenePhase) { _, phase in
                guard phase != .active else { return }
                if let layout = drag?.incomingLayout {
                    cancelIncomingGrip(layout, translation: offset)
                } else {
                    cancelSenderHold()
                }
            }
            .alert("Choose an iPhone", isPresented: $nearbyPickerPresented, presenting: pairing.nearbyChoices) { phones in
                ForEach(phones) { phone in
                    Button {
                        if !pairing.chooseNearbyPhone(phone) { retryNearbyPicker() }
                    } label: {
                        Text(verbatim: phone.name)
                    }
                }
                Button("Cancel", role: .cancel, action: requestClose)
            }
            .onChange(of: canChooseNearbyPhone, initial: true) { _, canChoose in
                nearbyPickerPresented = canChoose
            }
        }
    }

    private func retryNearbyPicker() {
        Task { @MainActor in
            // Let the native alert finish dismissing before presenting the latest results.
            try? await Task.sleep(for: .milliseconds(400))
            if canChooseNearbyPhone { nearbyPickerPresented = true }
        }
    }

    private var canChooseNearbyPhone: Bool {
        mode == .sending && !closing && !pairing.nearbyChoices.isEmpty
    }

    private var controls: some View {
        let offers = closingPresentation?.offers ?? pairing.offers
        let current = closingPresentation.map { $0.incoming } ?? incoming
        let issue = closingPresentation.map { $0.issue } ?? pairing.issue
        return VStack(spacing: 12) {
            Spacer()
            if offers.count > 1, current != nil {
                Picker("Cube from", selection: Binding(
                    get: { current?.id }, set: { selectedOffer = $0 }
                )) {
                    ForEach(offers) { offer in
                        Text(offer.name).tag(Optional(offer.id))
                    }
                }
                .tint(TrialPortalCue.pink)
            }
            if let issue {
                Text(issue).font(.footnote).multilineTextAlignment(.center)
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 110)
        .foregroundStyle(.white)
    }

    private func cubePose(in size: CGSize, width: CGFloat, at date: Date) -> CubePose? {
        guard releasedOffer == nil else { return nil }
        if let flight {
            return CubePose(position: flight.fall?.position(from: flight.position, at: date) ?? flight.position,
                            width: flight.width, angle: flight.angle, opacity: flight.opacity, cue: nil)
        }
        if let layout = drag?.incomingLayout, let incoming {
            return CubePose(position: CGPoint(x: layout.rect.midX + offset.width, y: layout.rect.midY + offset.height),
                            width: layout.rect.width, angle: layout.angle, opacity: 1,
                            cue: receivingCue(for: incoming, in: size, width: width))
        }
        if isHeldPreview, let heldPreview {
            let y = CGFloat(heldPreview.pose.height) / 255
            let pose = PortalFilePreview.Pose(y: y, fraction: heldPreview.fraction,
                                              width: heldPreview.width ?? width, aspect: Self.aspect,
                                              angle: heldPreview.angle ?? PortalFilePreview.heldAngle)
            let layout = parkedLayout(at: y, pose: pose, in: size, width: width)
            return CubePose(position: CGPoint(x: layout.rect.midX, y: layout.rect.midY),
                            width: layout.rect.width, angle: layout.angle, opacity: 1, cue: nil)
        }
        guard let height = parkedHeight else { return nil }
        let awaitingReveal = incoming.map { $0.id != revealedIncoming && $0.id != visibleHeldPreview } ?? false
        if awaitingReveal {
            return CubePose(position: CGPoint(x: size.width + width * 0.57, y: size.height * height),
                            width: width, angle: 0, opacity: 1, cue: nil)
        }
        let parked = parkedLayout(at: height, pose: incoming?.pose ?? pairing.offeredPose,
                                  in: size, width: width, swayingAt: drag?.startedAt ?? date)
        let x = senderCubeAway ? size.width + parked.rect.width * 0.7 : parked.rect.midX + offset.width
        let position = CGPoint(x: x, y: parked.rect.midY + offset.height)
        let cue: CuePose?
        if let incoming {
            cue = receivingCue(for: incoming, in: size, width: width)
        } else if pairing.awaitingNearbyPull && !senderCubeAway {
            cue = CuePose(kind: .waiting, exiting: drag != nil)
        } else {
            cue = nil
        }
        return CubePose(position: position, width: parked.rect.width, angle: parked.angle,
                        opacity: senderCubeAway && reduceMotion ? 0 : 1, cue: cue)
    }

    private func cube(_ image: UIImage, pose: CubePose, bounds: CGRect) -> some View {
        let width = pose.width
        return Image(uiImage: image).resizable().scaledToFit().allowedDynamicRange(.high)
            .frame(width: width)
            .rotationEffect(.degrees(pose.angle))
            .contentShape(Rectangle())
            .position(pose.position)
            .opacity(pose.opacity)
            .animation(isHeldPreview && !reduceMotion ? .easeOut(duration: 0.075) : nil, value: heldPreview)
            .allowsHitTesting(!closing && !isHeldPreview && flight == nil && !senderIsWaiting && !pairing.completing)
            .accessibilityHidden(closing || isHeldPreview || flight != nil || senderIsWaiting)
            .gesture(DragGesture(minimumDistance: 7, coordinateSpace: .global)
                .onChanged(senderDragChanged)
                .onEnded(senderDragEnded),
                including: mode == .sending ? .all : .none)
            .accessibilityLabel("Portal Cube")
            .accessibilityHint(cubeHint)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                guard !closing else { return }
                if offeredHeight != nil {
                    pairing.withdrawOffer()
                    portal.endInvitationDrag(true)
                } else if let incoming {
                    let layout = parkedLayout(at: incoming.height, pose: incoming.pose,
                                              in: bounds.size, width: width, swayingAt: .now)
                    let center = CGPoint(x: layout.rect.midX, y: layout.rect.midY)
                    _ = release(incoming, at: center, angle: layout.angle, bounds: bounds,
                                width: layout.rect.width, pull: incoming.pull)
                }
            }
            .accessibilityActions {
                if let incoming {
                    Button("Return cube to portal") {
                        guard !closing else { return }
                        portal.endInvitationDrag(pairing.decline(incoming))
                    }
                }
            }
    }

    private var cubeHint: Text {
        if let incoming { return Text("Pull me to open \(incoming.name) Portal") }
        return mode == .sending ? Text("Cancel pairing") : Text("Pull me to open the Portal")
    }

    private func receivingCue(for offer: PhonePeerPairing.Offer, in size: CGSize, width: CGFloat) -> CuePose {
        let layout = parkedLayout(at: offer.height, pose: offer.pose, in: size, width: width)
        let restingOrigin = TrialPortalCue.origin(forPullFromPortalAt: CGPoint(x: layout.rect.midX, y: layout.rect.midY),
                                                   size: layout.rect.size, angle: layout.angle)
        return CuePose(kind: .receiving(name: offer.name, restingOriginX: restingOrigin.x),
                       exiting: pairing.completing)
    }

    @ViewBuilder
    private func cue(for cube: CubePose, in size: CGSize, cuePose: CuePose) -> some View {
        if case let .receiving(name, restingOriginX) = cuePose.kind {
            let origin = TrialPortalCue.origin(forPullFromPortalAt: cube.position,
                                             size: CGSize(width: cube.width, height: cube.width / Self.aspect),
                                             angle: cube.angle)
            let length = min(180, max(40, restingOriginX - 16))
            let progress = min(1, max(0, -offset.width / Self.incomingReleaseDistance))
            TrialPortalHint(origin: origin, length: length, rightward: false,
                            lines: [String(localized: "Pull me to open"), String(localized: "\(name) Portal")],
                            exiting: cuePose.exiting, curvesDown: true,
                            dragMotion: .alongPullArc(progress))
        } else {
            waitingCue(at: cube.position, width: cube.width, in: size, exiting: cuePose.exiting)
        }
    }

    private func waitingCue(at position: CGPoint, width: CGFloat, in size: CGSize, exiting: Bool) -> some View {
        let extent = max(0, position.x - width * 0.38)
        let labelWidth = min(190, max(1, size.width - 24))
        let centerX = max(labelWidth / 2 + 12, min(size.width - labelWidth / 2 - 12, extent - labelWidth / 2))
        let label = Text("Pull me from another\niPhone")
            .font(.system(size: waitingCueFontSize, weight: .semibold))
        return Group {
            if #available(iOS 26, *) {
                label.lineHeight(.exact(points: waitingCueFontSize * TrialPortalCue.labelLineHeightRatio))
            } else {
                label
            }
        }
            .multilineTextAlignment(.center)
            .foregroundStyle(TrialPortalCue.pink)
            .allowedDynamicRange(.high)
            .lineLimit(2)
            .minimumScaleFactor(0.65)
            .frame(width: labelWidth)
            .position(x: centerX, y: max(65, position.y))
            .opacity(exiting ? 0 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: exiting)
            .allowsHitTesting(false)
            .accessibilityHidden(exiting)
    }

    private func parkedLayout(at height: CGFloat, pose: PortalFilePreview.Pose?, in size: CGSize,
                              width: CGFloat, swayingAt date: Date? = nil) -> PortalFilePreview.Layout {
        let pose = pose ?? .init(y: height, fraction: 0.5, width: width, aspect: Self.aspect)
        let preview = PortalFilePreview(id: Self.parkedPreviewID, pose: pose, image: nil, releasedAt: nil)
        let layout = preview.layout(in: size, at: .right, receiving: mode == .receiving, time: 0, animate: !reduceMotion)
        guard !reduceMotion, let date else { return layout }

        let elapsed = max(0, date.timeIntervalSince(parkedSince))
        let progress = min(1, elapsed / 0.45)
        let intensity = progress * progress * (3 - 2 * progress)
        let x = sin(elapsed * 1.3) * 2.3 * intensity
        let y = sin(elapsed * 1.9) * 6 * intensity
        let angle = sin(elapsed * 1.5) * 2.8 * intensity
        return .init(rect: layout.rect.offsetBy(dx: x, dy: y), angle: layout.angle + angle)
    }

    private func incomingDragPull(_ offer: PhonePeerPairing.Offer, layout: PortalFilePreview.Layout,
                                  horizontal: CGFloat, screenWidth: CGFloat) -> Double {
        // Narrow the portal as the trailing edge of the cube moves past the seam.
        let angle = layout.angle * .pi / 180
        let halfWidth = (abs(cos(angle)) * layout.rect.width + abs(sin(angle)) * layout.rect.height) / 2
        let outside = max(1, layout.rect.midX + halfWidth - screenWidth)
        let remaining = min(1, max(0, (outside + horizontal) / outside))
        let minimumPull = min(0.16, offer.pull)
        return ((minimumPull + (offer.pull - minimumPull) * Double(remaining)) * 250).rounded() / 250
    }

    private func senderDragChanged(_ value: DragGesture.Value) {
        guard !closing, flight == nil, !senderIsWaiting, !pairing.completing, activeDeparture == nil else { return }
        if drag == nil {
            guard let offerID = pairing.offeredID else { return }
            portal.liftFeedback()
            drag = Grip(outgoingID: offerID)
        }
        offset = value.translation
        let pull = min(1, max(0, pairing.offeredPull + Double(value.translation.width) / 420))
        portal.trackHeldFile(value.location, nil)
        portal.setFileDropReady(!portal.isOutsideFileDropZone(value.location.x))
        portal.trackInvitation(pull > 0 ? pull : nil, false)
    }

    private func senderDragEnded(_ value: DragGesture.Value) {
        guard !closing, let grip = drag else { return }
        endSenderHold()
        if let offerID = grip.outgoingID, offerID == pairing.offeredID, value.translation.width < -48 {
            offset = value.translation
            pairing.withdrawOffer(offerID)
            portal.endInvitationDrag(true)
            return
        }
        settleGrip()
    }

    private var grippableIncomingOffer: PhonePeerPairing.Offer? {
        guard allowsIncomingGrip, !closing, !isHeldPreview, flight == nil, !pairing.completing, activeDeparture == nil,
              releasedOffer == nil, let incoming, incoming.id == revealedIncoming || incoming.id == visibleHeldPreview
        else { return nil }
        return incoming
    }

    private func incomingGripFrame(in size: CGSize, width: CGFloat) -> CGRect {
        guard drag == nil, let offer = grippableIncomingOffer else { return .null }
        let layout = parkedLayout(at: offer.height, pose: offer.pose, in: size, width: width)
        let rect = layout.rect
        let hitFrame = CGRect(x: -rect.width / 2, y: -rect.height / 2, width: rect.width, height: rect.height)
            .applying(CGAffineTransform(rotationAngle: layout.angle * .pi / 180))
            .offsetBy(dx: rect.midX, dy: rect.midY)
        // The still touch region covers the idle sway without moving the recognizer with the artwork.
        return hitFrame.insetBy(dx: -8, dy: -8)
    }

    private func handleIncomingPan(_ state: UIGestureRecognizer.State, translation: CGSize, bounds: CGRect, width: CGFloat) {
        if state == .began {
            guard drag == nil, let offer = grippableIncomingOffer else { return }
            let startedAt = Date.now
            let layout = parkedLayout(at: offer.height, pose: offer.pose, in: bounds.size, width: width, swayingAt: startedAt)
            drag = Grip(incoming: offer, incomingLayout: layout, startedAt: startedAt)
            portal.trialLiftFeedback()
            // A dropped pull connection can be retried at release without taking the artwork away from the finger.
            if offer.supportsLivePull { pairing.beginIncomingPull(offer) }
        }
        guard !closing, let grip = drag, let offer = grip.incoming, let layout = grip.incomingLayout else { return }
        switch state {
        case .began, .changed:
            updateIncomingGrip(grip, offer: offer, layout: layout, translation: translation, screenWidth: bounds.width)
        case .ended:
            finishIncomingGrip(grip, offer: offer, layout: layout, translation: translation, bounds: bounds)
        case .cancelled, .failed:
            cancelIncomingGrip(layout, translation: translation)
        default:
            break
        }
    }

    private func updateIncomingGrip(_ grip: Grip, offer: PhonePeerPairing.Offer, layout: PortalFilePreview.Layout,
                                    translation: CGSize, screenWidth: CGFloat) {
        let horizontal = translation.width
        grip.leftmost = min(grip.leftmost, horizontal)
        if offset != translation { offset = translation }
        let pull = incomingDragPull(offer, layout: layout, horizontal: horizontal, screenWidth: screenWidth)
        if grip.lastIncomingPull != pull {
            grip.lastIncomingPull = pull
            pairing.trackIncomingPull(pull)
            // Receiving moves the portal without starting the outgoing drag's repeated haptic cadence.
            portal.trackInvitation(pull, true)
        }
        if incomingDrop(at: horizontal, grip: grip) != nil {
            if !grip.thresholdFeedbackReady {
                grip.thresholdFeedbackReady = true
                portal.invitationThresholdFeedback()
            }
        } else if grip.thresholdFeedbackReady, horizontal > -Self.incomingReleaseDistance + 7, horizontal < 5 {
            grip.thresholdFeedbackReady = false
            portal.invitationThresholdFeedback()
        }
    }

    private func finishIncomingGrip(_ grip: Grip, offer: PhonePeerPairing.Offer, layout: PortalFilePreview.Layout,
                                    translation: CGSize, bounds: CGRect) {
        guard !closing else { return }
        if activeDeparture != nil {
            cancelIncomingGrip(layout, translation: translation)
            return
        }
        offset = translation
        let horizontal = translation.width
        let offer = pairing.offers.first(where: { $0.id == offer.id }) ?? offer
        let drop = incomingDrop(at: horizontal, grip: grip)
        PhonePeerPairing.log.notice("Incoming cube release (final dx: \(Double(horizontal.rounded()), privacy: .public), leftmost dx: \(Double(grip.leftmost.rounded()), privacy: .public), accepted by gesture: \(drop == .accept, privacy: .public), live pull active: \(pairing.pullingOffer?.id == offer.id, privacy: .public))")
        switch drop {
        case .accept:
            let center = CGPoint(x: layout.rect.midX + horizontal, y: layout.rect.midY + translation.height)
            let pull = incomingDragPull(offer, layout: layout, horizontal: horizontal, screenWidth: bounds.width)
            if release(offer, at: center, angle: layout.angle, bounds: bounds, width: layout.rect.width, pull: pull) {
                return
            }
            if activeDeparture != nil {
                cancelIncomingGrip(layout, translation: translation)
                return
            }
        case .returnToSender:
            if pairing.decline(offer) {
                drag = nil
                portal.endInvitationDrag(true)
                return
            }
        case nil:
            break
        }
        settleGrip()
    }

    private func cancelIncomingGrip(_ layout: PortalFilePreview.Layout, translation: CGSize) {
        guard !closing else { return }
        if activeDeparture != nil {
            let position = CGPoint(x: layout.rect.midX + translation.width, y: layout.rect.midY + translation.height)
            flight = Flight(position: position, width: layout.rect.width, angle: layout.angle)
            drag = nil
            offset = .zero
        } else {
            settleGrip()
        }
    }

    private func incomingDrop(at horizontal: CGFloat, grip: Grip) -> IncomingDrop? {
        if horizontal <= -Self.incomingReleaseDistance { return .accept }
        if horizontal >= 12 || (grip.leftmost < -18 && horizontal - grip.leftmost >= 24 && horizontal >= -6) {
            return .returnToSender
        }
        return nil
    }

    private func settleGrip() {
        drag = nil
        pairing.cancelIncomingPull()
        portal.endInvitationDrag(false)
        portal.trackInvitation(portalPull, aperture == .exiting)
        withAnimation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.79)) { offset = .zero }
    }

    private func endSenderHold() {
        guard mode == .sending else { return }
        portal.setFileDropReady(false)
        portal.endFileHold()
    }

    private func cancelSenderHold() {
        guard mode == .sending, drag != nil else { return }
        endSenderHold()
        drag = nil
        offset = .zero
    }

    private func release(_ offer: PhonePeerPairing.Offer, at center: CGPoint, angle: CGFloat,
                         bounds: CGRect, width: CGFloat, pull: Double) -> Bool {
        guard bounds.height > 0, width > 0 else { return false }
        let releasePose = PortalFilePreview.Pose(y: center.y / bounds.height,
                                                 fraction: 0.5 + (bounds.width - center.x) / width,
                                                 width: width, aspect: 1344.0 / 1170, angle: angle)
        if offer.supportsLivePull, pairing.pullingOffer?.id != offer.id {
            guard pairing.beginIncomingPull(offer) else { return false }
        }
        pairing.trackIncomingPull(pull)
        guard pairing.accept(offer, releasePose: releasePose) else { return false }
        acceptedOffer = offer
        releasedOffer = offer.id
        releasedPortalPull = pull
        drag = nil
        offset = .zero
        portal.endInvitationDrag(true)
        portal.trackInvitation(pull, true)
        onIncomingRelease(offer.id, CGPoint(x: bounds.minX + center.x, y: bounds.minY + center.y), width, angle)
        return true
    }

    @discardableResult
    private func abortReleasedCube() -> (center: CGPoint, width: CGFloat, angle: Double)? {
        guard let releasedOffer, pairing.receivedCube?.id != releasedOffer else { return nil }
        let pose = onIncomingAbort(releasedOffer)
        self.releasedOffer = nil
        releasedPortalPull = nil
        return pose
    }

    @MainActor
    private func finishConfirmedPairing(_ receipt: PhonePeerPairing.CubeReceipt) async {
        if let closeAt = receipt.closeAt {
            do {
                try await Task.sleep(for: .seconds(max(0, min(1, closeAt.timeIntervalSinceNow))))
            } catch { return }
        }
        guard confirmedReceipt?.id == receipt.id else { return }
        portal.endInvitationDrag(false)
        portal.trackInvitation(nil, mode == .receiving)
        withAnimation(.easeOut(duration: reduceMotion ? 0.18 : 0.36)) { closingOpacity = 0 }
        do {
            try await Task.sleep(for: .milliseconds(560))
        } catch { return }
        dismiss()
    }

    @MainActor
    private func animateClose(in bounds: CGRect, width: CGFloat) async {
        guard closingPresentation == nil, confirmedReceipt == nil else { return }
        let size = bounds.size
        let incoming = incoming
        let pose = cubePose(in: size, width: width, at: .now)
        let visiblePose: CubePose? = pose.flatMap { pose in
            let cubeOnScreen = pose.position.y + width / 2 > 0 && pose.position.x - width / 2 < size.width
            return cubeOnScreen || pose.cue != nil ? pose : nil
        }
        withTransaction(Transaction(animation: nil)) {
            closingPresentation = ClosingPresentation(cube: visiblePose, waitingForPeer: offeredHeight != nil,
                                                      issue: pairing.issue, incoming: incoming, offers: pairing.offers)
            drag = nil
        }
        let returnsToTile = mode == .sending && pairing.offeredID.map { id in
            visiblePose.map { returnToSource(id, from: $0.position, in: bounds, width: $0.width, angle: $0.angle) } ?? false
        } == true
        if let incoming { pairing.showIncomingOffer(incoming) }
        abortReleasedCube()
        endSenderHold()
        close()
        portal.endInvitationDrag(false)
        portal.trackInvitation(nil, false)
        if returnsToTile {
            dismiss()
            return
        }
        do {
            try await Task.sleep(for: .milliseconds(16))
            withAnimation(.easeOut(duration: reduceMotion ? 0.18 : 0.34)) { closingOpacity = 0 }
            if !reduceMotion, let visiblePose {
                withAnimation(.easeIn(duration: 0.42)) {
                    closingDrop = max(width, size.height + width - visiblePose.position.y)
                }
            }
            try await Task.sleep(for: .milliseconds(reduceMotion ? 180 : 420))
            dismiss()
        } catch {}
    }

    @MainActor
    private func animateDeparture(_ departure: PhonePeerPairing.Departure, in bounds: CGRect, width: CGFloat) async {
        let size = bounds.size
        let parked = parkedLayout(at: departure.height, pose: departure.pose, in: size, width: width,
                                  swayingAt: drag?.startedAt ?? .now)
        let width = parked.rect.width
        let edge = CGPoint(x: parked.rect.midX, y: parked.rect.midY)
        let moved = CGPoint(x: edge.x + offset.width, y: edge.y + offset.height)
        endSenderHold()
        let sourcePosition = senderCubeAway ? CGPoint(x: size.width + width * 0.7, y: moved.y) : moved
        if departure.outgoing, departure.reason != .noNearbyPhones, departure.reason != .expired,
           returnToSource(departure.offerID, from: sourcePosition, in: bounds, width: width, angle: parked.angle) {
            portal.endInvitationDrag(false)
            portal.trackInvitation(nil, false)
            dismiss()
            return
        }
        withTransaction(Transaction(animation: nil)) {
            if let released = abortReleasedCube() {
                let position = CGPoint(x: released.center.x - bounds.minX, y: released.center.y - bounds.minY)
                flight = Flight(position: position, width: released.width, angle: released.angle)
            } else if flight == nil, ((departure.outgoing && !senderCubeAway) || revealedIncoming == departure.offerID) {
                flight = Flight(position: moved, width: width, angle: parked.angle)
            }
            drag = nil
            offset = .zero
            acceptedOffer = nil
        }
        portal.endInvitationDrag(false)
        if departure.outgoing, departure.reason != .expired {
            await sinkOutgoingCube(in: size, width: width, drifting: departure.reason == .noNearbyPhones)
            return
        }
        withAnimation(.easeOut(duration: reduceMotion ? 0.18 : 0.34)) { closingOpacity = 0 }
        do {
            if flight != nil {
                // Hold the aperture until the cube clears the screen.
                try await Task.sleep(for: .milliseconds(20))
                withAnimation(reduceMotion ? .easeOut(duration: 0.18) : .easeInOut(duration: 0.32)) {
                    if !reduceMotion {
                        flight?.position = CGPoint(x: size.width + width, y: edge.y)
                        flight?.width = width
                        flight?.angle = 0
                    }
                    if reduceMotion { flight?.opacity = 0 }
                }
                try await Task.sleep(for: .milliseconds(reduceMotion ? 180 : 320))
            }
            portal.trackInvitation(nil, false)
            try await Task.sleep(for: .milliseconds(pairing.issue == nil ? 240 : 560))
            dismiss()
        } catch {}
    }

    private func returnToSource(_ offerID: Data, from center: CGPoint, in bounds: CGRect,
                                width: CGFloat, angle: Double) -> Bool {
        onOutgoingReturn(offerID, CGPoint(x: center.x + bounds.minX, y: center.y + bounds.minY), width, angle)
    }

    private func sinkOutgoingCube(in size: CGSize, width: CGFloat, drifting: Bool) async {
        portal.trackInvitation(nil, false)
        do {
            try await Task.sleep(for: .milliseconds(20))
            if reduceMotion {
                withAnimation(.easeOut(duration: 0.18)) {
                    flight?.opacity = 0
                    closingOpacity = 0
                }
            } else if let start = flight?.position {
                let movement = CGSize(width: drifting ? -min(size.width * 0.42, width * 0.9) : 0,
                                      height: max(width, size.height + width - start.y))
                flight?.fall = Fall(startedAt: .now, displacement: movement)
                withAnimation(.easeIn(duration: Fall.duration)) { closingOpacity = 0 }
            } else {
                withAnimation(.easeOut(duration: 0.26)) { closingOpacity = 0 }
            }
            try await Task.sleep(for: .seconds(reduceMotion ? 0.18 : Fall.duration))
            dismiss()
        } catch {}
    }
}


// Keep the incoming touch recognizer outside the cube's animated artwork hierarchy.
private struct IncomingCubeTouches: UIViewRepresentable {
    let hitFrame: CGRect
    let onPan: (UIGestureRecognizer.State, CGSize) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPan) }

    func makeUIView(context: Context) -> HitView {
        let view = HitView()
        view.accessibilityElementsHidden = true
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pan(_:)))
        pan.maximumNumberOfTouches = 1
        view.addGestureRecognizer(pan)
        return view
    }

    func updateUIView(_ view: HitView, context: Context) {
        view.hitFrame = hitFrame
        context.coordinator.onPan = onPan
    }

    final class HitView: UIView {
        var hitFrame: CGRect = .null

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            hitFrame.contains(point)
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var onPan: (UIGestureRecognizer.State, CGSize) -> Void

        init(_ onPan: @escaping (UIGestureRecognizer.State, CGSize) -> Void) {
            self.onPan = onPan
        }

        @objc func pan(_ gesture: UIPanGestureRecognizer) {
            let delta = gesture.translation(in: nil)
            onPan(gesture.state, CGSize(width: delta.x, height: delta.y))
        }
    }
}
