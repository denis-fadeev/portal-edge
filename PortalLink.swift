import Combine
import CryptoKit
import Darwin
import Foundation
import ImageIO
import Network
import OSLog
import QuartzCore
import Security
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import Photos
import UIKit
#endif

@MainActor
final class PortalLink: ObservableObject {
    enum Role: String { case mac, phone }
    enum Status { case unpaired, pairing, disconnected, connected }

    struct PhoneTrial: Codable, Equatable {
        enum Stage: String, Codable { case ready, sending, onMac, returned }
        var peer: String
        let id: UUID
        var stage: Stage
        var cubePairing: Bool?

        var isPairing: Bool { cubePairing == true }
        var launchHeight: UInt8 = 128
        var returnHeight: UInt8 = 128
        var returnEdgePose: TrialEdgePose?
        var returnAssetID: String?
    }

    struct TrialEdgePose: Codable, Equatable {
        let height: UInt8
        let fraction: UInt8

        func center(in size: CGSize, width: CGFloat, at edge: PortalFilePreview.Edge) -> CGPoint {
            let offset = (CGFloat(fraction) / 255 - 0.5) * width
            return CGPoint(x: edge == .left ? offset : size.width - offset,
                           y: size.height * CGFloat(height) / 255)
        }
    }

    struct MacTrial: Equatable {
        let id: UUID
        let launchHeight: UInt8
        var returnHeight: UInt8?
        var arrivalEdgePose: TrialEdgePose?
        var isPairing = false
    }

    struct MacCubeTarget: Identifiable, Equatable {
        let id: UUID
        let name: String
    }

    private struct TrialMotion: Equatable {
        let id: UUID
        let pull: UInt8
        let edge: TrialEdgePose?
    }

    private enum TrialMessage: Codable {
        case offer(id: UUID, height: UInt8)
        case received(id: UUID)
        case motion(id: UUID, pull: UInt8, edge: TrialEdgePose? = nil)
        case returnCube(id: UUID, height: UInt8)
        case accepted(id: UUID)
    }
    enum FileReception {
        enum Destination { case files, photos }

        case started(at: TimeInterval?)
        case saved(name: String, to: Destination, assetID: String? = nil, confirmationAt: TimeInterval? = nil, final: Bool = true)
        case photoSaveFailed(name: String, permissionDenied: Bool)
        case interrupted
    }

    struct PreviewArrival {
        let preview: PortalFilePreview
        let destination: FileReception.Destination
        let assetID: String?
        let fileURL: URL?
        let stackIndex: Int
        let startsAt: TimeInterval
        var localArtworkURL: URL? = nil
        var edge: PortalFilePreview.Edge = .left
        var revealsPhotoInGrid = true
    }

    private enum PreviewMessage: Codable {
        case pose(UUID, PortalFilePreview.Pose, releasedAt: TimeInterval?, sentAt: TimeInterval?)
        case image(UUID, Data)
        case items(UUID, [PortalFilePreview.Item], photosOnly: Bool?)
        case itemImage(UUID, UUID, Data)
        case clear(UUID)
        case clockRequest(TimeInterval)
        case clockReply(sentAt: TimeInterval, macTime: TimeInterval)

        func allowedInShare(from sender: Role) -> Bool {
            switch self {
            case .clockReply: sender == .mac
            default: sender == .phone
            }
        }
    }

    private(set) var localFilePreview: PortalFilePreview?
    @MainActor final class RemotePreview: ObservableObject {
        @Published fileprivate(set) var value: PortalFilePreview?
        @Published fileprivate(set) var landingImages: [UUID: Data] = [:]
        private var landingDragID: UUID?
        private var missing: Set<UUID> = []

        fileprivate func begin(_ id: UUID?) {
            guard id != landingDragID else { return }
            landingDragID = id
            missing.removeAll()
            if !landingImages.isEmpty { landingImages.removeAll() }
        }

        fileprivate func expectImage(for itemID: UUID, in dragID: UUID) {
            guard dragID == landingDragID, missing.count + landingImages.count < PortalFilePreview.maxStackItems else { return }
            missing.insert(itemID)
        }

        fileprivate func receiveLandingImage(_ image: Data, for itemID: UUID, in dragID: UUID) {
            guard dragID == landingDragID, missing.remove(itemID) != nil else { return }
            landingImages[itemID] = image
        }
    }

    let remotePreview = RemotePreview()
    private(set) var remoteFilePreview: PortalFilePreview? {
        didSet {
            if oldValue?.id != remoteFilePreview?.id { emptyIncomingStack = nil }
            if let previous = oldValue, previous.id != remoteFilePreview?.id, !receivingBatch {
                incomingRoute = nil
            }
            presentRemoteDrag()
        }
    }
    // A Mac can send motion and even release before its drag source provides the filenames.
    // Hold both the glow and its cards until the destination tab has been selected.
    private var receivedPull: Double?
    private var incomingRoute: FileReception.Destination?
    private var emptyIncomingStack: UUID?
    private var waitsForIncomingRoute: Bool { role == .phone && supportsMacFileTransfer && !shareSession }

    private func selectIncomingRoute(_ destination: FileReception.Destination) {
        guard role == .phone, incomingRoute == nil else { return }
        incomingRoute = destination
        receiving.send(destination)
        presentRemoteDrag()
    }

    private var canPresentRemoteDrag: Bool { !waitsForIncomingRoute || incomingRoute != nil }

    private func updatePresentedPull() {
        let pull = canPresentRemoteDrag ? receivedPull : nil
        if remotePortalPull != pull { remotePortalPull = pull }
    }

    private func presentRemoteDrag() {
        updatePresentedPull()
        let preview = canPresentRemoteDrag ? remoteFilePreview.flatMap {
            $0.id == emptyIncomingStack && $0.items.isEmpty ? nil : $0
        } : nil
        if remotePreview.value != preview { remotePreview.value = preview }
    }

    private let batches = PassthroughSubject<[PreviewArrival], Never>()
    var previewArrivals: AnyPublisher<[PreviewArrival], Never> {
        guard let shareReceiver else { return batches.eraseToAnyPublisher() }
        return batches.merge(with: shareReceiver.batches).eraseToAnyPublisher()
    }
    private let receiving = PassthroughSubject<FileReception.Destination, Never>()
    var incomingDestination: AnyPublisher<FileReception.Destination, Never> { receiving.eraseToAnyPublisher() }
    @Published private(set) var isTransferring = false
    @Published private(set) var supportsBatches = false
    @Published private(set) var supportsClipboardDrag = false
    private var supportsClipboardShortcuts = false
    @Published private(set) var clipboardNotice: ClipboardNotice?
    @Published private(set) var clipboardActivity: ClipboardActivity?
    @Published private(set) var phoneClipboardCard: PhoneClipboardCard?
    @Published private(set) var macClipboardOffer: ClipboardOffer?
    @Published private(set) var clipboardDrag: ClipboardDrag?
    private let clipboardMotion = PassthroughSubject<ClipboardDrag, Never>()
    var clipboardDragMotion: AnyPublisher<ClipboardDrag, Never> { clipboardMotion.eraseToAnyPublisher() }
    @Published private(set) var clipboardTabVisible = false

    struct ClipboardPreview: Codable, Equatable {
        enum Kind: String, Codable { case text, link, image, document }
        let kind: Kind
        var text: String? = nil
        var image: Data? = nil

        // A 480 pt media card at 3×, including the enlargement while it is held.
        nonisolated static let pixelLimit = 1440
        nonisolated static let imageLimit = 768 * 1024
        static let legacyImageLimit = 24 * 1024

        static func decode(_ data: Data?) -> CGImage? {
            PortalFilePreview.decode(data, pixelLimit: pixelLimit, byteLimit: imageLimit)
        }

        func legacyOfferPreview() -> Self {
            var legacy = self
            if let bitmap = Self.decode(image) {
                legacy.image = PortalFilePreview.artwork(of: bitmap, pixelLimit: PortalFilePreview.legacyPixelLimit,
                                                         byteLimit: Self.legacyImageLimit)
            }
            return legacy
        }

        var isValid: Bool { (text?.utf8.count ?? 0) <= 512 && (image?.count ?? 0) <= Self.imageLimit }
        var isMedia: Bool { kind == .image || kind == .document }

        var symbol: String {
            switch kind {
            case .text: "text.alignleft"
            case .link: "link"
            case .image: "photo"
            case .document: "doc"
            }
        }
    }

    struct PhoneClipboardCard {
        let id = UUID()
        let preview: ClipboardPreview
        #if os(iOS)
        let displayImage: UIImage?
        let pasteboardChangeCount: Int
        #endif
    }

    struct ClipboardOffer: Codable, Equatable {
        let id: UUID
        let preview: ClipboardPreview
    }

    enum ClipboardDirection: String, Codable { case toMac, toPhone }

    struct ClipboardDrag: Equatable, Identifiable {
        let id: UUID
        let direction: ClipboardDirection
        let preview: ClipboardPreview
        let offerID: UUID?
        let beganAt: TimeInterval
        var pose = PortalFilePreview.Pose(y: 0.5, fraction: 0.5, width: 106, aspect: 1.35)
        var pull = 0.0
        var releasedAt: TimeInterval?
        var confirmationAt: TimeInterval?
    }

    struct ClipboardNotice: Identifiable {
        let id = UUID()
        let text: String
        let success: Bool
    }

    enum ClipboardActivity: Equatable {
        case waiting, copyingFromMac, writingToMac

        var canCancel: Bool { self != .writingToMac }
    }

    private struct PendingClipboard {
        let peer: String
        let contents: [[String: Data]]
    }

    private enum ClipboardMessage: Codable {
        case request(UUID)
        case shortcutCopy(UUID)
        case shortcutContents(UUID, [[String: Data]]?)
        case contents(UUID, [[String: Data]])
        case receipt(UUID, Bool)
        case offerRequest(knownID: UUID?, presentationVersion: Int? = nil)
        case offer(ClipboardOffer?)
        case dragBegin(UUID, ClipboardDirection, ClipboardPreview?, offerID: UUID?)
        case dragMove(UUID, Double, PortalFilePreview.Pose)
        case dragCancel(UUID)
        case dragDrop(UUID, [[String: Data]]?)
        case dragContents(UUID, [[String: Data]])
        case dragReceipt(UUID, Bool, confirmedAt: TimeInterval?)
    }

    private var clipboardRequest: UUID?
    private var clipboardRequestMacVersion: Int?
    private var clipboardTimeout: Task<Void, Never>?
    private var pendingClipboard: PendingClipboard?
    private var phoneClipboardContents: [[String: Data]]?
    // A nil readability flag means this preview came from data we wrote ourselves.
    private var offeredMacClipboard: (version: Int, readable: Bool?, offer: ClipboardOffer?)?
    private var phoneDragSample: ClipboardDrag?
    private var consumedMacClipboardVersion: Int?
    // Version 2 phones retain the edge card and accept a Retina-sized offer.
    private var usesRetainedClipboardOffers = false
    private var lastClipboardMotionAt = -TimeInterval.infinity
    private var receivingBatch = false
    private var nextBatchFileBy: TimeInterval?
    private var sendingBatch = false
    private var sentPartialBatch = false
    private var preparingLocalTransfer = false
    private var outgoingReservation: UUID?

    func setPreparingLocalTransfer(_ preparing: Bool) {
        preparingLocalTransfer = preparing
        updateTransferActivity()
    }
    private func updateTransferActivity() {
        let active = incomingFile != nil || outgoingFile != nil || receivingBatch || sendingBatch || preparingLocalTransfer
        if isTransferring != active { isTransferring = active }
    }

    var pairedTransferQueueID: String? { pairedKey?.serviceName }

    @Published private(set) var status: Status = .unpaired
    @Published private(set) var peerDisplayName: String?
    @Published private(set) var shareDestinationName: String?
    private(set) var foundSharePeer = false
    @Published private(set) var remotePortalPull: Double?
    @Published private(set) var issue: String?
    @Published private(set) var supportsPhotoTransfer = false
    @Published private(set) var supportsMacFileTransfer = false
    @Published private(set) var supportsTwoWayTrial = false
    @Published private(set) var phoneTrial: PhoneTrial?
    @Published private(set) var macTrial: MacTrial?
    @Published private(set) var trialPull: Double?
    @Published private(set) var trialDragActive = false
    @Published private(set) var trialEdgePose: TrialEdgePose?
    private var incomingTrialID: UUID?
    private var pendingTrialReturn: (peer: String, id: UUID, height: UInt8)?
    private var lastTrialMotion: (sample: TrialMotion, time: TimeInterval)?
    private var queuedTrialMotion: TrialMotion?
    private var pendingTrialMotion: Task<Void, Never>?
    @Published private(set) var macCubeTargets: [MacCubeTarget] = []
    @Published private(set) var macCubeIssue: String?
    private var macCubeDiscoveryActive = false
    private var macCubeListener: NWListener?
    private var macCubeBrowser: NWBrowser?
    private var macCubeCandidates: [UUID: MacCubeCandidate] = [:]
    private var macCubeDiscoveryTimeout: Task<Void, Never>?
    private var macCubeSession: MacCubeSession?
    private var macCubeAttemptTimeout: Task<Void, Never>?
    private var macCubePairingKey: PairingKey?
    private var macCubeLaunchEdge: TrialEdgePose?
    private var macCubePreviewPull: Double?
    private var macCubePreviewSentAt: TimeInterval?
    private var macCubePreviewTarget: UUID?
    private var macCubeBrowserReadyAt: TimeInterval?
    private var macCubeAcceptedByPhone = false
    private static let trialStatePreference = "pendingTrialState"
    private static let finishedTrialPreference = "finishedTrialState"
    static let trialIdlePull = 0.32
    #if os(iOS) && !PORTAL_SHARE_EXTENSION
    let photoFallbackNotices = PassthroughSubject<(name: String, permissionDenied: Bool), Never>()
    #endif
    let pairingCompleted = PassthroughSubject<Void, Never>()
    let setupRequested = PassthroughSubject<Void, Never>()
    let pairingForgotten = PassthroughSubject<String, Never>()
    let pairingForgottenLocally = PassthroughSubject<Void, Never>()
    private(set) var supportsWebPushSetup = false
    var registerWebPush: ((Data, String) -> Bool)?
    let webPushSetupResult = PassthroughSubject<(id: UUID, accepted: Bool), Never>()

    private enum WebPushSetup: Codable {
        case registration(id: UUID, data: Data)
        case result(id: UUID, accepted: Bool)
    }

    var needsPairing: Bool { pairedKey == nil }
    private var completingPairing = false
    private let receptionEvents = PassthroughSubject<FileReception, Never>()

    var fileReception: AnyPublisher<FileReception, Never> {
        guard let shareReceiver else { return receptionEvents.eraseToAnyPublisher() }
        return receptionEvents.merge(with: shareReceiver.receptionEvents).eraseToAnyPublisher()
    }

    var remotePortalOpen: Bool { remotePortalPull != nil }
    var canPreviewFiles: Bool { supportsFilePreview && status == .connected && (!shareSession || role == .phone) }

    var previewPixelLimit: Int { supportsHighResolutionPreview ? PortalFilePreview.pixelLimit : PortalFilePreview.legacyPixelLimit }

    func synchronizedTime(_ time: TimeInterval) -> TimeInterval { time + clockOffset }

    static let pairingCodeLength = 4
    private static let serviceType = "_portal-edge._tcp"
    private static let snapshotInterval: TimeInterval = 1.0 / 30
    private static let previewInterval: TimeInterval = 0.05
    private static let previewLog = Logger(subsystem: "local.portal-edge", category: "PreviewTiming")
    private nonisolated static let shareLog = Logger(subsystem: "local.portal-edge", category: "ShareTransport")
    private nonisolated static let phonePairingLog = Logger(subsystem: "local.portal-edge.ios", category: "PhonePairing")
    private static let shareListenerPortPreference = "PortalShareListenerPort"
    private let role: Role
    private let sharingOnly: Bool
    // The Mac keeps its regular iPhone connection while accepting shares independently.
    private lazy var shareReceiver: PortalLink? = role == .mac && !sharingOnly
        ? PortalLink(role: .mac, sharingOnly: true) : nil
    private var pairedKey: PairingKey?
    private var pin: PairingKey?
    private var offeredKey: PairingKey?
    private var revocations: [PairingKey] = []
    private var revocationListener: NWListener?
    private var revocationListenerKey: String?
    private var revocationConnections: [String: NWConnection] = [:]
    private var incomingRevocation: NWConnection?
    private var active = false
    #if os(iOS)
    private var receivesTrustedFilesOnly = false
    #endif
    private var localSnapshot: UInt8 = 0
    private var pairingDeadline: TimeInterval?
    private var timer: Timer?
    private var listener: NWListener?
    #if os(iOS) && !PORTAL_SHARE_EXTENSION
    private var incomingSave: Task<Void, Never>?
    #endif
    private var browser: NWBrowser?
    private var endpoints: [NWEndpoint] = []
    private var shareDiscoveryStartedAt: TimeInterval = 0
    private var triedCachedShareRoute = false
    private var triedNamedShareService = false
    private var shouldReuseSharePort = true
    private var lastPairingEndpoint: NWEndpoint?
    private var directPairingEndpoint: NWEndpoint?
    private weak var pairingHandoff: NWConnection?
    private var connection: NWConnection?
    private var shareSession = false
    private var supportsPeerDisplayName = false
    private var supportsShareRoute = false
    private var lastAdvertisedSharePort: (port: UInt16, at: TimeInterval)?
    private var nextLegacyShareAttempt: TimeInterval = 0
    private var supportsPortalPull = false
    private var supportsFilePreview = false
    private var supportsHighResolutionPreview = false
    private var lastPreviewSent: TimeInterval = 0
    private var lastPreviewLatencyLog: TimeInterval = -.infinity
    private var pendingPreview: Task<Void, Never>?
    private struct SavedPreview {
        let preview: PortalFilePreview
        let destination: FileReception.Destination
        let assetID: String?
        let fileURL: URL?
        let stackIndex: Int
    }
    private var savedPreviews: [SavedPreview] = []
    private var clockOffset: TimeInterval = 0
    private var clockRTT: TimeInterval = .infinity
    private var lastClockProbe: TimeInterval = -.infinity
    private var pendingSnapshot: Task<Void, Never>?
    private var lastReceived: TimeInterval = 0
    private var lastSent: TimeInterval = 0
    private var retryAfter: TimeInterval = 0
    private var outgoingFile: OutgoingFile? { didSet { updateTransferActivity() } }
    private var incomingFile: IncomingFile? { didSet { updateTransferActivity() } }

    private let phonePeer: Bool
    private var phonePeerEndpoints: [String: [NWEndpoint]] = [:]
    private var phonePeerEndpointOffset = 0
    private var phonePairingRequiresConfirmation = false
    private var phonePairingListenerReady: ((NWEndpoint.Port) -> Void)?

    init(role: Role, sharingOnly: Bool = false, phonePeer: Bool = false) {
        self.role = role
        self.phonePeer = phonePeer
        #if PORTAL_SHARE_EXTENSION
        self.sharingOnly = true
        #else
        self.sharingOnly = sharingOnly
        #endif
    }

    #if os(iOS)
    static var hasPhonePhotoAccess: Bool {
        allowsPhonePhotoAccess(PHPhotoLibrary.authorizationStatus(for: .readWrite))
    }

    static func allowsPhonePhotoAccess(_ status: PHAuthorizationStatus) -> Bool {
        status == .authorized || status == .limited
    }
    #endif

    private var hasInteractivePhotoAccess: Bool {
        #if os(iOS)
        return role != .phone || Self.hasPhonePhotoAccess
        #else
        return true
        #endif
    }

    private var allowsInteractiveTransfer: Bool {
        #if os(iOS)
        return !receivesTrustedFilesOnly
        #else
        return true
        #endif
    }

    func setActive(_ requestedActive: Bool) {
        #if os(iOS)
        let filesOnly = requestedActive && !hasInteractivePhotoAccess
        let active = requestedActive && (!filesOnly || trustedReceptionKey != nil)
        let limited = filesOnly && active
        if self.active, active, receivesTrustedFilesOnly != limited { setActive(false) }
        receivesTrustedFilesOnly = limited
        #else
        let active = requestedActive
        #endif
        guard self.active != active else { return }
        self.active = active
        if active {
            foundSharePeer = false
            shareDiscoveryStartedAt = now
            triedCachedShareRoute = false
            triedNamedShareService = false
            shouldReuseSharePort = true
            let saved = sharingOnly && role == .phone ? readKey() : (pairedKey ?? readKey())
            if sharingOnly {
                Self.shareLog.notice("Starting transport, role: \(self.role.rawValue, privacy: .public), pairing loaded: \(saved != nil, privacy: .public)")
            }
            if let saved {
                pairedKey = saved
                if !sharingOnly {
                    peerDisplayName = UserDefaults.standard.string(forKey: Self.peerDisplayNamePreference(saved))
                }
                status = .disconnected
                #if os(iOS) && !PORTAL_SHARE_EXTENSION
                if !sharingOnly { copyPairingToShareKeychain(saved) }
                #endif
            } else if sharingOnly {
                pairedKey = nil
                status = .unpaired
            }
            if !sharingOnly { revocations = readRevocations() }
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.maintainConnection() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
            maintainConnection()
        } else {
            timer?.invalidate()
            timer = nil
            localSnapshot = 0
            setMacCubeDiscoveryActive(false)
            stopRevocationTransport()
            stopTransport()
            if pairedKey == nil { clearPendingPairing() }
        }
        updateShareReceiver()
    }

    #if os(iOS)
    private var trustedReceptionKey: PairingKey? {
        guard !sharingOnly, !completingPairing, !phonePairingRequiresConfirmation,
              let key = pairedKey ?? readKey(), readKey(matching: revocationQuery(for: key)) == nil else { return nil }
        return key
    }
    #endif

    private func updateShareReceiver() {
        guard let shareReceiver else { return }
        guard active, let pairedKey else {
            shareReceiver.setActive(false)
            shareReceiver.pairedKey = nil
            return
        }
        if shareReceiver.pairedKey?.code != pairedKey.code {
            shareReceiver.setActive(false)
            shareReceiver.pairedKey = pairedKey
        }
        shareReceiver.setActive(true)
    }

    func beginPhonePairing(secret: String, listens: Bool, requiresConfirmation: Bool = false,
                           endpoint: NWEndpoint? = nil, listenerReady: ((NWEndpoint.Port) -> Void)? = nil) -> Bool {
        guard phonePeer, active, hasInteractivePhotoAccess, pairedKey == nil, let key = PairingKey(saved: secret) else {
            Self.phonePairingLog.error("Pairing unavailable (phone peer: \(self.phonePeer, privacy: .public), active: \(self.active, privacy: .public), already paired: \(self.pairedKey != nil, privacy: .public), valid secret: \(PairingKey(saved: secret) != nil, privacy: .public))")
            issue = "This iPhone is no longer available to pair."
            return false
        }
        UserDefaults.standard.set(listens, forKey: peerSidePreference(key))
        // The peer can save the key before its snapshot reaches us.
        guard storeKey(key, matching: revocationQuery(for: key)) else {
            issue = "Couldn’t prepare iPhone pairing in Keychain."
            return false
        }
        phonePairingRequiresConfirmation = requiresConfirmation
        phonePairingListenerReady = listenerReady
        startPairing(with: key, timeout: 20, directEndpoint: endpoint)
        return true
    }

    func confirmPhonePairing(secret: String) {
        guard phonePeer, phonePairingRequiresConfirmation, let key = pairedKey, key.code == secret else { return }
        phonePairingRequiresConfirmation = false
        _ = deleteKey(matching: revocationQuery(for: key))
    }

    func abortUnconfirmedPhonePairing(secret: String) {
        guard phonePeer, phonePairingRequiresConfirmation else { return }
        if let key = pairedKey, key.code == secret {
            phonePairingRequiresConfirmation = false
            _ = revokePairing()
        } else if pin?.code == secret {
            clearPendingPairing()
        }
    }

    private func peerSidePreference(_ key: PairingKey) -> String {
        "phonePeerListens.\(key.serviceName)"
    }

    private func peerListens(_ key: PairingKey) -> Bool {
        UserDefaults.standard.bool(forKey: peerSidePreference(key))
    }

    func startPairingOnMac() -> String? {
        guard role == .mac, !sharingOnly, pairedKey == nil else { return nil }
        if let pin, let pairingDeadline, now < pairingDeadline { return pin.code }
        let code = String(format: "%04d", Int.random(in: 0...9999))
        offeredKey = .random()
        startPairing(with: PairingKey(pin: code), timeout: 300)
        return code
    }

    func pairWithMac(code: String) -> Bool {
        guard role == .phone, !sharingOnly, hasInteractivePhotoAccess,
              pairedKey == nil, code.utf8.count == Self.pairingCodeLength,
              Self.pairingDigits(in: code) == code else { return false }
        completingPairing = true
        startPairing(with: PairingKey(pin: code), timeout: 30)
        return true
    }

    static func pairingDigits(in value: String) -> String {
        String(decoding: value.utf8.filter { (48...57).contains($0) }.prefix(pairingCodeLength), as: UTF8.self)
    }

    @discardableResult
    func requestSetupIfUnpaired() -> Bool {
        guard allowsInteractiveTransfer, needsPairing, !completingPairing else { return false }
        setupRequested.send()
        return true
    }

    func cancelPairing() {
        guard completingPairing || (phonePeer && status == .pairing) else { return }
        if pairedKey != nil { revokePairing() }
        else { clearPendingPairing() }
    }

    func forget() {
        if revokePairing() { pairingForgottenLocally.send() }
    }

    @discardableResult
    private func revokePairing() -> Bool {
        guard !sharingOnly else { return false }
        guard let key = pairedKey else {
            clearPendingPairing()
            return false
        }

        // Persist the notice before clearing the active pairing.
        guard storeKey(key, matching: revocationQuery(for: key)) else {
            issue = "Couldn’t save the unpairing request in Keychain."
            return false
        }
        guard removePairing(key) else {
            _ = deleteKey(matching: revocationQuery(for: key))
            return false
        }

        if !revocations.contains(where: { $0.code == key.code }) { revocations.append(key) }
        maintainRevocations()
        return true
    }

    @discardableResult
    private func removePairing(_ key: PairingKey) -> Bool {
        guard pairedKey?.code == key.code else { return false }
        #if os(iOS) && !PORTAL_SHARE_EXTENSION
        if let query = shareKeychainQuery, !deleteKey(matching: query) {
            issue = "Couldn’t remove pairing from Keychain."
            return false
        }
        #endif
        guard deleteKey(matching: keychainQuery) else {
            #if os(iOS) && !PORTAL_SHARE_EXTENSION
            copyPairingToShareKeychain(key)
            #endif
            issue = "Couldn’t remove pairing from Keychain."
            return false
        }
        #if os(iOS) && !PORTAL_SHARE_EXTENSION
        if let query = shareRouteKeychainQuery { _ = deleteKey(matching: query) }
        #endif
        pairedKey = nil
        peerDisplayName = nil
        UserDefaults.standard.removeObject(forKey: Self.peerDisplayNamePreference(key))
        localSnapshot = 0
        if role == .phone && !phonePeer {
            updatePhoneTrial(nil)
            UserDefaults.standard.removeObject(forKey: Self.finishedTrialPreference)
        }
        pendingTrialReturn = nil
        completingPairing = false
        updateShareReceiver()
        clearPendingPairing()
        macTrial = nil
        pairingForgotten.send(key.serviceName)
        return true
    }

    private var revocationItems: [String: Any] {
        var query = keychainQuery
        query[kSecAttrService as String] = "\(Bundle.main.bundleIdentifier ?? "local.portal-edge.test").revoked.\(phonePeer ? "phone-peer" : role.rawValue)"
        query.removeValue(forKey: kSecAttrAccount as String)
        return query
    }

    private func revocationQuery(for key: PairingKey) -> [String: Any] {
        revocationItems.merging([kSecAttrAccount as String: key.serviceName]) { _, account in account }
    }

    private func readRevocations() -> [PairingKey] {
        var query = revocationItems
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let records = result as? [[String: Any]] else { return [] }
        return records.compactMap { record in
            guard let account = record[kSecAttrAccount as String] as? String else { return nil }
            return readKey(matching: revocationItems.merging([kSecAttrAccount as String: account]) { _, account in account })
        }
    }

    private func revocationService(for key: PairingKey, role: Role) -> String {
        "forget-\(role.rawValue)-\(key.serviceName)"
    }

    // Revocation uses the old key only on this dedicated, authenticated service.
    // It can reach either platform even after the regular connection has closed.
    private func maintainRevocations() {
        guard active, !sharingOnly, hasInteractivePhotoAccess else { return }
        if revocationListenerKey != pairedKey?.code {
            revocationListener?.cancel()
            revocationListener = nil
            revocationListenerKey = nil
        }
        if let key = pairedKey, revocations.contains(where: { $0.code == key.code }) {
            // Resume a forget interrupted between writing the notice and clearing the pair.
            guard removePairing(key) else { return }
        }
        if let key = pairedKey, revocationListener == nil {
            listenForRevocation(key)
        }
        for key in revocations where revocationConnections[key.serviceName] == nil {
            sendRevocation(key)
        }
    }

    private func listenForRevocation(_ key: PairingKey) {
        guard let listener = try? NWListener(using: key.parameters(revoking: true, phonePeer: phonePeer)) else { return }
        revocationListener = listener
        revocationListenerKey = key.code
        listener.service = NWListener.Service(name: revocationService(for: key, role: phonePeer && peerListens(key) ? .mac : role), type: Self.serviceType)
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            MainActor.assumeIsolated {
                guard case .failed = state, let self, let listener, self.revocationListener === listener else { return }
                listener.cancel()
                self.revocationListener = nil
                self.revocationListenerKey = nil
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            MainActor.assumeIsolated {
                guard let self, let listener, self.revocationListener === listener, self.incomingRevocation == nil else {
                    connection.cancel()
                    return
                }
                self.incomingRevocation = connection
                self.exchangeRevocation(on: connection, key: key, sending: false)
            }
        }
        listener.start(queue: .main)
    }

    private func sendRevocation(_ key: PairingKey) {
        let localRole: Role = phonePeer && peerListens(key) ? .mac : role
        let service = revocationService(for: key, role: localRole == .mac ? .phone : .mac)
        let endpoint = NWEndpoint.service(name: service, type: Self.serviceType, domain: "local.", interface: nil)
        let connection = NWConnection(to: endpoint, using: key.parameters(revoking: true, phonePeer: phonePeer))
        revocationConnections[key.serviceName] = connection
        exchangeRevocation(on: connection, key: key, sending: true)
    }

    private func exchangeRevocation(on connection: NWConnection, key: PairingKey, sending: Bool) {
        let close: @MainActor () -> Void = { [weak self, weak connection] in
            guard let self, let connection else { return }
            if self.revocationConnections[key.serviceName] === connection {
                self.revocationConnections.removeValue(forKey: key.serviceName)
            }
            if self.incomingRevocation === connection { self.incomingRevocation = nil }
            connection.cancel()
        }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            MainActor.assumeIsolated {
                guard let self, let connection else { return }
                switch state {
                case .ready:
                    guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
                          sec_protocol_metadata_get_negotiated_tls_ciphersuite(tls.securityProtocolMetadata) == key.cipherSuite,
                          PortalSnapshot.negotiatedProtocol(in: tls.securityProtocolMetadata) == PairingKey.revocationProtocol else {
                        close()
                        return
                    }
                    if sending {
                        connection.send(content: Data([1]), completion: .contentProcessed { error in
                            if error != nil { MainActor.assumeIsolated { close() } }
                        })
                    }
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self, weak connection] data, _, _, _ in
                        MainActor.assumeIsolated {
                            guard let self, let connection else { return }
                            if sending {
                                guard self.revocationConnections[key.serviceName] === connection else { return }
                                if data == Data([2]), self.deleteKey(matching: self.revocationQuery(for: key)) {
                                    self.revocations.removeAll { $0.code == key.code }
                                }
                                close()
                            } else {
                                guard self.incomingRevocation === connection else { return }
                                guard data == Data([1]), self.removePairing(key) else { close(); return }
                                connection.send(content: Data([2]), isComplete: true, completion: .contentProcessed { _ in
                                    MainActor.assumeIsolated { close() }
                                })
                            }
                        }
                    }
                case .failed, .cancelled: close()
                default: break
                }
            }
        }
        connection.start(queue: .main)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            close()
        }
    }

    private func stopRevocationTransport() {
        revocationListener?.cancel()
        revocationListener = nil
        revocationListenerKey = nil
        incomingRevocation?.cancel()
        incomingRevocation = nil
        for connection in revocationConnections.values { connection.cancel() }
        revocationConnections.removeAll()
    }

    func clearIssue() { issue = nil }

    @discardableResult
    func preparePhoneTrial(for peer: String) -> Bool {
        guard role == .phone, !sharingOnly, allowsInteractiveTransfer,
              pairedTransferQueueID == peer else { return false }
        if phoneTrial?.peer == peer { return true }
        if completedPhoneTrial?.peer == peer { return false }
        let saved = UserDefaults.standard.data(forKey: Self.trialStatePreference)
            .flatMap { try? JSONDecoder().decode(PhoneTrial.self, from: $0) }
        updatePhoneTrial(saved.flatMap { $0.peer == peer ? $0 : nil }
                         ?? PhoneTrial(peer: peer, id: UUID(), stage: .ready))
        resumePhoneTrial()
        return true
    }

    func sendPhoneTrial(height: CGFloat) -> Bool {
        guard allowsInteractiveTransfer else { return false }
        if phoneTrial?.isPairing == true { return sendMacCubeTrial(height: height) }
        guard var trial = phoneTrial, trial.stage == .ready, supportsTwoWayTrial,
              status == .connected, let connection else { return false }
        flushTrialMotion(on: connection)
        resetTrialMotion()
        trial.stage = .sending
        trial.launchHeight = Self.trialCoordinate(height)
        updatePhoneTrial(trial)
        sendTrial(.offer(id: trial.id, height: trial.launchHeight), on: connection)
        return true
    }

    func recordTrialAsset(_ assetID: String, for id: UUID) {
        guard var trial = phoneTrial, trial.id == id, trial.stage == .returned else { return }
        trial.returnAssetID = assetID
        updatePhoneTrial(trial)
    }

    func finishPhoneTrial() {
        guard let trial = phoneTrial, trial.stage == .returned,
              let data = try? JSONEncoder().encode(trial) else { return }
        UserDefaults.standard.set(data, forKey: Self.finishedTrialPreference)
        updatePhoneTrial(nil)
    }

    private var outgoingTrialID: UUID? {
        switch role {
        case .phone: phoneTrial?.stage == .ready ? phoneTrial?.id : nil
        case .mac: macTrial?.returnHeight == nil ? macTrial?.id : nil
        }
    }

    func publishTrialMotion(_ pull: Double, position: (height: CGFloat, fraction: CGFloat)? = nil) {
        let edge = position.map {
            TrialEdgePose(height: Self.trialCoordinate($0.height), fraction: Self.trialCoordinate($0.fraction))
        }
        if phoneTrial?.isPairing == true, phoneTrial?.stage == .ready {
            macCubeLaunchEdge = edge
            return
        }
        if let trial = macTrial, trial.isPairing, trial.returnHeight == nil, let session = macCubeSession {
            let sample = TrialMotion(id: trial.id, pull: PortalSnapshot.encode(pull), edge: edge)
            guard sample != lastTrialMotion?.sample else {
                queuedTrialMotion = nil
                return
            }
            queuedTrialMotion = sample
            if now - (lastTrialMotion?.time ?? 0) >= Self.snapshotInterval {
                flushMacCubeMotion(on: session)
            }
            return
        }
        guard let id = outgoingTrialID, supportsTwoWayTrial, status == .connected,
              let connection else { return }
        let sample = TrialMotion(id: id, pull: PortalSnapshot.encode(pull), edge: edge)
        if queuedTrialMotion == sample || (queuedTrialMotion == nil && lastTrialMotion?.sample == sample) { return }
        queuedTrialMotion = sample
        let delay = Self.snapshotInterval - (now - (lastTrialMotion?.time ?? 0))
        if delay <= 0 {
            pendingTrialMotion?.cancel()
            pendingTrialMotion = nil
            flushTrialMotion(on: connection)
        } else if pendingTrialMotion == nil {
            pendingTrialMotion = Task { [weak self, weak connection] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard let self, let connection, self.connection === connection else { return }
                self.pendingTrialMotion = nil
                self.flushTrialMotion(on: connection)
            }
        }
    }

    private func flushTrialMotion(on connection: NWConnection) {
        guard let sample = queuedTrialMotion else { return }
        queuedTrialMotion = nil
        guard sample.id == outgoingTrialID, sample != lastTrialMotion?.sample else { return }
        lastTrialMotion = (sample, now)
        sendTrial(.motion(id: sample.id, pull: sample.pull, edge: sample.edge), on: connection)
    }

    private func resetTrialMotion() {
        pendingTrialMotion?.cancel()
        pendingTrialMotion = nil
        queuedTrialMotion = nil
        lastTrialMotion = nil
    }

    func returnMacTrial(id: UUID, height: CGFloat) -> Bool {
        if macTrial?.isPairing == true { return returnMacCubeTrial(id: id, height: height) }
        guard var trial = macTrial, trial.id == id, trial.returnHeight == nil,
              let peer = pairedTransferQueueID,
              status == .disconnected || (status == .connected && supportsTwoWayTrial) else { return false }
        let releaseHeight = Self.trialCoordinate(height)
        trial.returnHeight = releaseHeight
        // If the iPhone is offline, its next offer for this trial resumes the return.
        pendingTrialReturn = (peer, id, releaseHeight)
        if status == .connected, let connection { flushTrialMotion(on: connection) }
        resetTrialMotion()
        macTrial = trial
        if status == .connected, let connection {
            sendTrial(.returnCube(id: id, height: releaseHeight), on: connection)
        }
        return true
    }

    private static func trialCoordinate(_ height: CGFloat) -> UInt8 {
        UInt8((min(1, max(0, height)) * 255).rounded())
    }

    private func updatePhoneTrial(_ trial: PhoneTrial?) {
        if let trial, (!trial.isPairing || trial.stage == .returned), let data = try? JSONEncoder().encode(trial) {
            UserDefaults.standard.set(data, forKey: Self.trialStatePreference)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.trialStatePreference)
            updateTrialPull(nil)
        }
        if trial?.stage == .onMac, trialPull == nil { trialPull = Self.trialIdlePull }
        phoneTrial = trial
    }

    private func resumePhoneTrial() {
        guard role == .phone, supportsTwoWayTrial, status == .connected, let connection,
              let trial = phoneTrial ?? completedPhoneTrial, !trial.isPairing, trial.peer == pairedTransferQueueID else { return }
        switch trial.stage {
        case .ready: publishTrialMotion(Self.trialIdlePull)
        case .sending, .onMac: sendTrial(.offer(id: trial.id, height: trial.launchHeight), on: connection)
        case .returned: sendTrial(.accepted(id: trial.id), on: connection)
        }
    }

    private var completedPhoneTrial: PhoneTrial? {
        UserDefaults.standard.data(forKey: Self.finishedTrialPreference)
            .flatMap { try? JSONDecoder().decode(PhoneTrial.self, from: $0) }
    }

    private func sendTrial(_ message: TrialMessage, on connection: NWConnection) {
        guard allowsInteractiveTransfer, let payload = try? JSONEncoder().encode(message) else { return }
        send(FileMessage.framed(.trial, payload: payload), on: connection)
    }

    private func receiveTrial(on connection: NWConnection, key: PairingKey) {
        receive(on: connection, count: 3) { [weak self, weak connection] header in
            guard let self, let connection else { return }
            let size = header.reduce(0) { ($0 << 8) | Int($1) }
            guard (1...FileMessage.maxTrialSize).contains(size) else { self.disconnect(); return }
            self.receive(on: connection, count: size) { [weak self, weak connection] payload in
                guard let self, let connection else { return }
                guard let message = try? JSONDecoder().decode(TrialMessage.self, from: payload) else {
                    self.disconnect()
                    return
                }
                self.handleTrial(message, on: connection, key: key)
                self.receiveMessage(on: connection, key: key)
            }
        }
    }

    private func handleTrial(_ message: TrialMessage, on connection: NWConnection, key: PairingKey) {
        guard allowsInteractiveTransfer else { return }
        switch message {
        case let .offer(id, height) where role == .mac:
            sendTrial(.received(id: id), on: connection)
            if let pendingTrialReturn, pendingTrialReturn.peer == key.serviceName, pendingTrialReturn.id == id {
                sendTrial(.returnCube(id: id, height: pendingTrialReturn.height), on: connection)
            } else if macTrial?.id != id {
                pendingTrialReturn = nil
                let arrival = incomingTrialID == id ? trialEdgePose : nil
                incomingTrialID = nil
                updateTrialPull(nil)
                resetTrialMotion()
                macTrial = MacTrial(id: id, launchHeight: height, arrivalEdgePose: arrival)
            }
        case let .received(id) where role == .phone:
            guard var trial = phoneTrial, trial.id == id, trial.stage == .sending else { return }
            updateTrialPull(Self.trialIdlePull)
            trial.stage = .onMac
            updatePhoneTrial(trial)
        case let .motion(id, pull, edge):
            switch role {
            case .phone:
                guard phoneTrial?.id == id, phoneTrial?.stage == .onMac else { return }
            case .mac:
                guard macTrial == nil, pendingTrialReturn == nil else { return }
                incomingTrialID = id
            }
            let target = PortalSnapshot.decode(pull) ?? 0
            let idle = PortalSnapshot.decode(PortalSnapshot.encode(Self.trialIdlePull)) ?? Self.trialIdlePull
            let dragging = target > idle
            updateTrialPull(dragging ? target : Self.trialIdlePull, dragging: dragging, edge: edge)
        case let .returnCube(id, height) where role == .phone:
            let pending = phoneTrial.flatMap { $0.id == id && $0.peer == key.serviceName ? $0 : nil }
            if var trial = pending, trial.stage == .onMac {
                trial.stage = .returned
                trial.returnHeight = height
                trial.returnEdgePose = trialEdgePose
                updatePhoneTrial(trial)
                updateTrialPull(nil)
            } else if pending?.stage != .returned {
                guard let completedPhoneTrial, completedPhoneTrial.peer == key.serviceName,
                      completedPhoneTrial.id == id else { return }
            }
            sendTrial(.accepted(id: id), on: connection)
        case let .accepted(id) where role == .mac:
            guard pendingTrialReturn?.id == id, pendingTrialReturn?.peer == key.serviceName else { return }
            pendingTrialReturn = nil
            macTrial = nil
        default:
            break
        }
    }

    private func updateTrialPull(_ pull: Double?, dragging: Bool = false, edge: TrialEdgePose? = nil) {
        if trialPull != pull { trialPull = pull }
        if trialDragActive != dragging { trialDragActive = dragging }
        if trialEdgePose != edge { trialEdgePose = edge }
    }

    func setPortalPull(_ pull: Double?) {
        let snapshot = PortalSnapshot.encode(pull)
        guard localSnapshot != snapshot else { return }
        let openingChanged = (localSnapshot == 0) != (snapshot == 0)
        let dropZoneChanged = PortalAppearance.isInDropZone(at: PortalSnapshot.decode(localSnapshot) ?? 0)
            != PortalAppearance.isInDropZone(at: PortalSnapshot.decode(snapshot) ?? 0)
        localSnapshot = snapshot
        guard status == .connected, !shareSession, let connection, openingChanged || supportsPortalPull else { return }

        let delay = Self.snapshotInterval - (now - lastSent)
        if openingChanged || dropZoneChanged || delay <= 0 {
            sendSnapshot(on: connection)
        } else if pendingSnapshot == nil {
            pendingSnapshot = Task { [weak self, weak connection] in
                do {
                    try await Task.sleep(for: .seconds(delay))
                } catch {
                    return
                }
                guard let self, let connection, self.connection === connection else { return }
                self.pendingSnapshot = nil
                self.sendSnapshot(on: connection)
            }
        }
    }

    func trackFilePreview(id: UUID, pose: PortalFilePreview.Pose) {
        guard canPreviewFiles, let connection, pose.isValid else { return }
        let isNew = localFilePreview?.id != id
        guard isNew || localFilePreview?.releasedAt == nil else { return }
        guard isNew || localFilePreview?.pose != pose else { return }
        localFilePreview = PortalFilePreview(id: id, pose: pose,
                                            image: isNew ? nil : localFilePreview?.image, releasedAt: nil,
                                            items: isNew ? [] : localFilePreview?.items ?? [])
        let delay = Self.previewInterval - (now - lastPreviewSent)
        if isNew || delay <= 0 {
            sendPreviewPose(on: connection)
        } else if pendingPreview == nil {
            pendingPreview = Task { [weak self, weak connection] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard let self, let connection, self.connection === connection else { return }
                self.sendPreviewPose(on: connection)
            }
        }
    }

    func setFilePreviewImage(_ image: Data?, for id: UUID) {
        guard let image, image.count <= PortalFilePreview.imageLimit, let connection,
              localFilePreview?.id == id, localFilePreview?.image == nil else { return }
        if localFilePreview?.releasedAt != nil { objectWillChange.send() }
        localFilePreview?.image = image
        sendPreview(.image(id, image), on: connection)
    }

    func setFilePreviewItems(_ items: [PortalFilePreview.Item], for id: UUID, photosOnly: Bool? = nil) {
        guard supportsBatches, let connection, localFilePreview?.id == id else { return }
        let items = items.prefix(PortalFilePreview.maxStackItems).map { item in
            let image = localFilePreview?.items.first(where: { $0.id == item.id })?.image
            return PortalFilePreview.Item(id: item.id, name: String(item.name.prefix(120)), isPhoto: item.isPhoto, image: image)
        }
        guard localFilePreview?.items != items else { return }
        let metadata = items.map { PortalFilePreview.Item(id: $0.id, name: $0.name, isPhoto: $0.isPhoto) }
        localFilePreview?.items = items
        sendPreview(.items(id, metadata, photosOnly: photosOnly), on: connection)
    }

    func setFilePreviewItemImage(_ image: Data?, itemID: UUID, for id: UUID, forLanding: Bool = false) {
        guard supportsBatches, let connection, let image, image.count <= PortalFilePreview.imageLimit,
              let preview = localFilePreview, preview.id == id else { return }
        if let index = preview.items.firstIndex(where: { $0.id == itemID }) {
            guard preview.items[index].image == nil else { return }
            if preview.releasedAt != nil { objectWillChange.send() }
            localFilePreview?.items[index].image = image
        } else {
            guard forLanding, preview.releasedAt != nil else { return }
        }
        sendPreview(.itemImage(id, itemID, image), on: connection)
    }

    func releaseFilePreview(at time: TimeInterval) {
        guard let connection, var preview = localFilePreview, preview.releasedAt == nil else { return }
        preview.releasedAt = time
        objectWillChange.send()
        localFilePreview = preview
        sendPreviewPose(on: connection)
    }

    func finishFilePreview(at time: TimeInterval?) {
        let currentTime = now
        guard let time, let preview = localFilePreview, time > currentTime else { clearFilePreview(); return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(time - currentTime))
            guard let self, self.localFilePreview?.id == preview.id else { return }
            self.clearFilePreview()
        }
    }

    func clearFilePreview(onlyWhileDragging: Bool = false) {
        guard let preview = localFilePreview, !onlyWhileDragging || preview.releasedAt == nil else { return }
        pendingPreview?.cancel()
        pendingPreview = nil
        if preview.releasedAt != nil { objectWillChange.send() }
        localFilePreview = nil
        sendingBatch = false
        updateTransferActivity()
        if let connection { sendPreview(.clear(preview.id), on: connection) }
    }

    private func sendPreviewPose(on connection: NWConnection) {
        pendingPreview?.cancel()
        pendingPreview = nil
        guard let preview = localFilePreview else { return }
        lastPreviewSent = now
        sendPreview(.pose(preview.id, preview.pose,
                          releasedAt: preview.releasedAt.map(synchronizedTime),
                          sentAt: supportsHighResolutionPreview ? synchronizedTime(lastPreviewSent) : nil), on: connection)
    }

    private func sendPreview(_ preview: PreviewMessage, on connection: NWConnection) {
        guard allowsInteractiveTransfer, !shareSession || preview.allowedInShare(from: role) else { return }
        guard let data = try? JSONEncoder().encode(preview), data.count <= FileMessage.maxPreviewSize else { return }
        send(FileMessage.framed(.preview, payload: data), on: connection)
    }

    private func receivePreview(on connection: NWConnection, key: PairingKey) {
        receive(on: connection, count: 3) { [weak self, weak connection] length in
            guard let self, let connection else { return }
            let count = length.reduce(0) { $0 * 256 + Int($1) }
            guard (1...FileMessage.maxPreviewSize).contains(count) else { self.disconnect(); return }
            self.receive(on: connection, count: count) { [weak self, weak connection] data in
                guard let self, let connection else { return }
                guard let message = try? JSONDecoder().decode(PreviewMessage.self, from: data),
                      !self.shareSession || message.allowedInShare(from: self.role == .mac ? .phone : .mac) else {
                    self.disconnect()
                    return
                }
                self.handlePreview(message, on: connection)
                self.receiveMessage(on: connection, key: key)
            }
        }
    }

    private func handlePreview(_ message: PreviewMessage, on connection: NWConnection) {
        switch message {
        case let .pose(id, pose, releasedAt, sentAt):
            let receivedAt = now
            if let sentAt, role == .mac || clockRTT.isFinite {
                let latency = synchronizedTime(receivedAt) - sentAt
                if (0.15...5).contains(latency), receivedAt - lastPreviewLatencyLog >= 1 {
                    lastPreviewLatencyLog = receivedAt
                    Self.previewLog.notice("Preview position arrived \(Int(latency * 1000), privacy: .public) ms after send on \(self.role.rawValue, privacy: .public)")
                }
            }
            guard pose.isValid, remoteFilePreview?.id != id || remoteFilePreview?.releasedAt == nil else { return }
            remotePreview.begin(id)
            let localTime = releasedAt.map { self.localTime(nearNow: $0) }
            if var preview = remoteFilePreview, preview.id == id {
                preview.receivePose(pose, releasedAt: localTime, at: receivedAt)
                remoteFilePreview = preview
            } else {
                remoteFilePreview = PortalFilePreview(id: id, pose: pose, image: nil, releasedAt: localTime)
            }
        case let .image(id, image):
            guard image.count <= PortalFilePreview.imageLimit, remoteFilePreview?.id == id else { return }
            remoteFilePreview?.image = image
        case let .items(id, items, photosOnly):
            guard supportsBatches, var preview = remoteFilePreview, preview.id == id,
                  items.count <= PortalFilePreview.maxStackItems,
                  Set(items.map(\.id)).count == items.count,
                  items.allSatisfy({ $0.image == nil && $0.name.count <= 120 }) else { return }
            if !items.isEmpty {
                let media = PortalFilePreview.targetsPhotos(items, photosOnly: photosOnly)
                selectIncomingRoute(media ? .photos : .files)
            }
            preview.items = items.map { item in
                var item = item
                item.image = preview.items.first(where: { $0.id == item.id })?.image
                return item
            }
            remoteFilePreview = preview
        case let .itemImage(id, itemID, image):
            guard supportsBatches, image.count <= PortalFilePreview.imageLimit else { return }
            remotePreview.receiveLandingImage(image, for: itemID, in: id)
            guard var preview = remoteFilePreview, preview.id == id,
                  let index = preview.items.firstIndex(where: { $0.id == itemID }) else { return }
            preview.items[index].image = image
            remoteFilePreview = preview
        case let .clear(id):
            if remoteFilePreview?.id == id {
                remoteFilePreview = nil
                if incomingFile == nil { interruptIncomingBatch() }
            }
        case let .clockRequest(sentAt):
            if role == .mac || (phonePeer && pairedKey.map(peerListens) == true) { sendPreview(.clockReply(sentAt: sentAt, macTime: now), on: connection) }
        case let .clockReply(sentAt, macTime):
            let receivedAt = now
            let rtt = receivedAt - sentAt
            guard role == .phone, sentAt == lastClockProbe, (0...1).contains(rtt) else { return }
            if rtt <= clockRTT * 1.5 {
                clockOffset = macTime - (sentAt + rtt / 2)
                clockRTT = rtt
            }
        }
    }

    private func localTime(nearNow timestamp: TimeInterval) -> TimeInterval {
        let time = timestamp - clockOffset
        let current = now
        return abs(time - current) <= 5 ? time : current
    }

    private func probeClock(on connection: NWConnection) {
        guard supportsFilePreview, role == .phone,
              !phonePeer || pairedKey.map(peerListens) == false, now - lastClockProbe >= 5 else { return }
        lastClockProbe = now
        sendPreview(.clockRequest(lastClockProbe), on: connection)
    }

    private func startPairing(with pin: PairingKey, timeout: TimeInterval, directEndpoint: NWEndpoint? = nil) {
        stopTransport()
        self.pin = pin
        directPairingEndpoint = directEndpoint
        pairingDeadline = now + timeout
        issue = nil
        status = .pairing
        maintainConnection()
    }

    private func clearPendingPairing(issue: String? = nil) {
        phonePairingRequiresConfirmation = false
        phonePairingListenerReady = nil
        if let key = macCubePairingKey {
            if role == .phone, macCubeAcceptedByPhone, pairedKey == nil {
                // The Mac may have received our snapshot and saved the key before its reply arrived.
                if !revocations.contains(where: { $0.code == key.code }) { revocations.append(key) }
                maintainRevocations()
            }
            resetMacCubeAttempt(keepPhoneTrial: true, issue: String(localized: "Couldn’t connect. Try again."))
        }
        if phonePeer, pairedKey == nil, let key = pin,
           !revocations.contains(where: { $0.code == key.code }) {
            revocations.append(key)
        }
        pin = nil
        offeredKey = nil
        pairingDeadline = nil
        offeredMacClipboard = nil
        consumedMacClipboardVersion = nil
        macClipboardOffer = nil
        stopTransport()
        self.issue = issue
        completingPairing = false
        status = .unpaired
    }

    private var now: TimeInterval { CACurrentMediaTime() }

    private func maintainConnection() {
        #if os(iOS)
        if active, role == .phone, receivesTrustedFilesOnly == hasInteractivePhotoAccess {
            setActive(true)
            return
        }
        #endif
        maintainRevocations()
        updateMacCubeListener()
        guard active, let key = pairedKey ?? pin else { return }
        #if os(iOS)
        if sharingOnly, role == .phone, readKey()?.code != key.code {
            Self.shareLog.error("Shared pairing disappeared during the connection attempt")
            pairedKey = nil
            clearPendingPairing()
            return
        }
        #endif
        let now = now
        if let pairingDeadline, now >= pairingDeadline {
            if pairedKey != nil, completingPairing {
                // Mac may already have saved the key if its first snapshot never reached iPhone.
                revokePairing()
                if pairedKey == nil {
                    issue = "Pairing did not finish. Check the local network and try again."
                } else {
                    self.pairingDeadline = nil
                }
                return
            }
            let message = phonePeer ? "Couldn’t connect to the other iPhone."
                : role == .phone ? "Mac not found. Check the gate code and local network." : nil
            clearPendingPairing(issue: issue ?? message)
            return
        }
        if let connection {
            let transferTimedOut = outgoingFile.map {
                // The first photo import can wait for iOS to show a permission prompt.
                let timeout: TimeInterval = (role == .mac || phonePeer) && $0.remaining == 0 ? 120 : 30
                return now - $0.lastProgress >= timeout
            } ?? false
            if now - lastReceived >= 7 || transferTimedOut {
                if sharingOnly, status != .connected { Self.shareLog.error("Connection closed before Share handshake completed") }
                disconnect()
            } else if let deadline = nextBatchFileBy, now >= deadline {
                disconnect()
            } else if status == .connected {
                if role == .mac, let drag = clipboardDrag, drag.releasedAt == nil, now - lastClipboardMotionAt >= 30 {
                    abortClipboardGesture(drag.id, on: connection)
                }
                if now - lastSent >= 2 { sendSnapshot(on: connection) }
                probeClock(on: connection)
                advertiseSharePort(on: connection)
            }
        }
        guard now >= retryAfter else { return }
        if sharingOnly {
            switch role {
            case .mac:
                if listener == nil { listen(with: key, name: key.macShareServiceName, sharing: true) }
            case .phone:
                if connection == nil { connectToShareReceiver(with: key) }
            }
            return
        }
        if phonePeer {
            if peerListens(key) {
                if listener == nil { listen(with: key, name: key.serviceName) }
            } else {
                if browser == nil { browse() }
                if connection == nil {
                    if let endpoint = directPairingEndpoint {
                        directPairingEndpoint = nil
                        attach(NWConnection(to: endpoint, using: key.parameters(phonePeer: true)), with: key)
                    } else if let endpoints = phonePeerEndpoints[key.serviceName], !endpoints.isEmpty {
                        let endpoint = endpoints[phonePeerEndpointOffset % endpoints.count]
                        phonePeerEndpointOffset = (phonePeerEndpointOffset + 1) % endpoints.count
                        attach(NWConnection(to: endpoint, using: key.parameters(phonePeer: true)), with: key)
                    }
                }
            }
            return
        }
        switch role {
        case .phone:
            #if os(iOS)
            if listener == nil { listen(with: key, name: key.serviceName) }
            #else
            break
            #endif
        case .mac:
            // Mac initiates the duplex connection, including when the phone sends a file.
            if browser == nil { browse() }
            if connection == nil { connectToPhone() }
        }
    }

    private func connectToShareReceiver(with key: PairingKey) {
        if !triedCachedShareRoute {
            triedCachedShareRoute = true
            if let endpoint = readShareRoute(for: key)?.endpoint {
                Self.shareLog.notice("Connecting directly to the previously authenticated Mac")
                attach(NWConnection(to: endpoint, using: key.parameters(sharing: true)), with: key, sharing: true)
                return
            }
        }
        if browser == nil { browse() }
        let endpoint: NWEndpoint
        if let discovered = endpoints.first(where: { $0.serviceName == key.macShareServiceName }) {
            foundSharePeer = true
            Self.shareLog.notice("Found paired Mac in Bonjour, connecting")
            endpoint = discovered
        } else {
            guard !triedNamedShareService, issue == nil, now - shareDiscoveryStartedAt >= 2 else { return }
            // Resolve the paired service even when its browse record has not arrived.
            triedNamedShareService = true
            endpoint = .service(name: key.macShareServiceName, type: Self.serviceType, domain: "local.", interface: nil)
            Self.shareLog.notice("Resolving paired Mac by its known Bonjour service name")
        }
        attach(NWConnection(to: endpoint, using: key.parameters(sharing: true)), with: key, sharing: true)
    }

    private func connectToPhone() {
        if let endpoint = directPairingEndpoint, let key = offeredKey ?? macCubePairingKey {
            directPairingEndpoint = nil
            attach(NWConnection(to: endpoint, using: key.parameters()), with: key)
            return
        }
        if now >= nextLegacyShareAttempt, let key = pairedKey,
           let endpoint = endpoints.first(where: { $0.serviceName == key.legacyShareServiceName }) {
            // Older Share extensions still advertise a listener on the iPhone.
            nextLegacyShareAttempt = now + 3
            attach(NWConnection(to: endpoint, using: key.parameters(sharing: true)), with: key, sharing: true)
            return
        }
        if let key = pairedKey ?? offeredKey ?? macCubePairingKey,
           let endpoint = endpoints.first(where: { $0.serviceName == key.serviceName }) {
            attach(NWConnection(to: endpoint, using: key.parameters()), with: key)
        } else if let pin, pin.isPIN {
            let candidates = endpoints.filter { $0.serviceName?.hasPrefix(PairingKey.pinServicePrefix) == true }
                .sorted { ($0.serviceName ?? "") < ($1.serviceName ?? "") }
            guard !candidates.isEmpty else { return }
            let previous = candidates.firstIndex { $0 == lastPairingEndpoint }
            let endpoint = candidates[((previous ?? -1) + 1) % candidates.count]
            lastPairingEndpoint = endpoint
            attach(NWConnection(to: endpoint, using: pin.parameters()), with: pin)
        }
    }

    private var localNetworkIssue: String {
        role == .mac ? "Allow Portal to access the local network in Mac settings."
            : "Allow Portal to access the local network in iPhone settings."
    }

    private func listen(with key: PairingKey, name: String, sharing: Bool = false) {
        let requestedPort: NWEndpoint.Port
        if sharing, role == .mac, shouldReuseSharePort,
           let value = UInt16(exactly: UserDefaults.standard.integer(forKey: Self.shareListenerPortPreference)),
           let port = NWEndpoint.Port(rawValue: value) {
            requestedPort = port
        } else {
            requestedPort = .any
        }
        let listener: NWListener
        do {
            listener = try NWListener(using: key.parameters(sharing: sharing, phonePeer: phonePeer), on: requestedPort)
        } catch {
            if sharing { Self.shareLog.error("Could not create Share listener") }
            if requestedPort != .any { shouldReuseSharePort = false }
            retryAfter = now + 2
            return
        }
        self.listener = listener
        if !phonePeer { listener.service = NWListener.Service(name: name, type: Self.serviceType) }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            MainActor.assumeIsolated {
                guard let self, let listener, self.listener === listener else {
                    connection.cancel()
                    return
                }
                if let handoff = self.pairingHandoff, self.connection === handoff { self.disconnect() }
                guard self.connection == nil else {
                    connection.cancel()
                    return
                }
                if sharing { Self.shareLog.notice("Received incoming connection on Mac") }
                self.attach(connection, with: key, sharing: sharing)
            }
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            MainActor.assumeIsolated {
                guard let self, let listener, self.listener === listener else { return }
                switch state {
                case .failed(let error):
                    if sharing { Self.shareLog.error("Mac listener failed: \(Self.networkErrorCode(error), privacy: .public)") }
                    if requestedPort != .any { self.shouldReuseSharePort = false }
                    self.listener = nil
                    listener.cancel()
                    self.retryAfter = self.now + 2
                case .waiting(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))):
                    self.issue = self.localNetworkIssue
                case .ready:
                    if self.phonePeer, let port = listener.port {
                        var metadata = ["port": String(port.rawValue)]
                        metadata["lan4"] = PhonePeerDiscovery.simulatorLANHint()
                        listener.service = NWListener.Service(name: name, type: Self.serviceType,
                                                              txtRecord: NWTXTRecord(metadata))
                        let notifyReady = self.phonePairingListenerReady
                        self.phonePairingListenerReady = nil
                        notifyReady?(port)
                    }
                    if sharing { Self.shareLog.notice("Mac listener ready") }
                    if sharing, self.role == .mac, let port = listener.port {
                        UserDefaults.standard.set(Int(port.rawValue), forKey: Self.shareListenerPortPreference)
                    }
                    self.issue = nil
                    if self.role == .phone, self.macCubePairingKey?.code == key.code,
                       let port = listener.port, !self.macCubeAcceptedByPhone {
                        self.acceptMacCube(on: port, key: key)
                    }
                    if let handoff = self.pairingHandoff, self.connection === handoff,
                       let port = listener.port?.rawValue {
                        self.send(Data([UInt8(port >> 8), UInt8(truncatingIfNeeded: port)]), on: handoff)
                    }
                default: break
                }
            }
        }
        if sharing {
            listener.serviceRegistrationUpdateHandler = { change in
                switch change {
                case .add: Self.shareLog.notice("Mac Bonjour service registered")
                case .remove: Self.shareLog.notice("Mac Bonjour service removed")
                @unknown default: break
                }
            }
        }
        listener.start(queue: .main)
    }

    private func browse() {
        let descriptor: NWBrowser.Descriptor = phonePeer
            ? .bonjourWithTXTRecord(type: Self.serviceType, domain: "local.")
            : .bonjour(type: Self.serviceType, domain: "local.")
        let browser = NWBrowser(for: descriptor, using: phonePeer ? PhonePeerDiscovery.tcpParameters() : .tcp)
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            MainActor.assumeIsolated {
                guard let self, let browser, self.browser === browser else { return }
                self.endpoints = results.map(\.endpoint)
                if self.phonePeer {
                    self.phonePeerEndpoints = results.reduce(into: [:]) { known, result in
                        guard let name = result.endpoint.serviceName else { return }
                        let routes = PhonePeerDiscovery.routedEndpoints(for: result)
                        known[name] = PhonePeerDiscovery.orderedRoutes((known[name] ?? []) + routes)
                    }
                }
                if self.sharingOnly {
                    let found = self.endpoints.contains { $0.serviceName == self.pairedKey?.macShareServiceName }
                    Self.shareLog.notice("Bonjour results changed, paired Mac visible: \(found, privacy: .public)")
                }
                self.maintainConnection()
            }
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            MainActor.assumeIsolated {
                guard let self, let browser, self.browser === browser else { return }
                switch state {
                case .failed(let error):
                    if self.sharingOnly { Self.shareLog.error("iPhone Bonjour search failed: \(Self.networkErrorCode(error), privacy: .public)") }
                    if error == .dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied)) { self.issue = self.localNetworkIssue }
                    self.browser = nil
                    self.endpoints = []
                    self.phonePeerEndpoints = [:]
                    browser.cancel()
                    self.retryAfter = self.now + 2
                case .waiting(let error):
                    if self.sharingOnly { Self.shareLog.error("iPhone Bonjour search waiting: \(Self.networkErrorCode(error), privacy: .public)") }
                    if error == .dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied)) { self.issue = self.localNetworkIssue }
                case .ready:
                    if self.sharingOnly { Self.shareLog.notice("iPhone Bonjour search ready") }
                    self.issue = nil
                default: break
                }
            }
        }
        browser.start(queue: .main)
    }

    private nonisolated static func networkErrorCode(_ error: NWError) -> String {
        switch error {
        case .dns(let code): "DNS \(code)"
        case .posix(let code): "POSIX \(code.rawValue)"
        case .tls(let code): "TLS \(code)"
        default: "Unknown"
        }
    }

    private func attach(_ connection: NWConnection, with key: PairingKey, sharing: Bool = false) {
        self.connection = connection
        lastReceived = now
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            MainActor.assumeIsolated {
                guard let self, let connection, self.connection === connection else { return }
                switch state {
                case .ready:
                    guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
                          sec_protocol_metadata_get_negotiated_tls_ciphersuite(tls.securityProtocolMetadata) == key.cipherSuite else {
                        if sharing { Self.shareLog.error("Share TLS cipher did not match") }
                        self.disconnect()
                        return
                    }
                    if key.isPIN {
                        self.exchangeKey(on: connection)
                    } else {
                        let negotiated = PortalSnapshot.negotiatedProtocol(in: tls.securityProtocolMetadata)
                        if sharing {
                            guard negotiated == FileMessage.shareProtocolName else {
                                Self.shareLog.error("Share TLS application protocol did not match")
                                self.disconnect()
                                return
                            }
                            Self.shareLog.notice("Share TLS authenticated, role: \(self.role.rawValue, privacy: .public)")
                            self.startShareSession(on: connection, key: key)
                            return
                        }
                        guard negotiated != FileMessage.shareProtocolName else {
                            self.disconnect()
                            return
                        }
                        self.supportsWebPushSetup = !self.phonePeer && negotiated == FileMessage.webPushProtocolName
                        self.supportsPeerDisplayName = self.supportsWebPushSetup || negotiated == FileMessage.deviceNameProtocolName
                        let supportsTrialProtocol = self.supportsPeerDisplayName || negotiated == FileMessage.trialProtocolName
                        if self.phonePeer {
                            guard supportsTrialProtocol else { self.disconnect(); return }
                            self.supportsBatches = true
                            self.supportsHighResolutionPreview = true
                            self.supportsFilePreview = true
                            self.supportsMacFileTransfer = true
                            self.supportsPhotoTransfer = true
                            self.supportsPortalPull = true
                            self.receiveMessage(on: connection, key: key)
                            self.sendSnapshot(on: connection)
                            return
                        }
                        self.supportsTwoWayTrial = !self.sharingOnly && supportsTrialProtocol
                        self.supportsShareRoute = self.supportsTwoWayTrial || negotiated == FileMessage.shareRouteProtocolName
                        self.supportsClipboardShortcuts = self.supportsShareRoute || negotiated == FileMessage.clipboardShortcutProtocolName
                        self.supportsClipboardDrag = self.supportsClipboardShortcuts || negotiated == FileMessage.clipboardDragProtocolName
                        if !self.supportsClipboardDrag { self.macClipboardOffer = nil }
                        self.supportsBatches = self.supportsClipboardDrag || negotiated == FileMessage.batchProtocolName
                        self.supportsHighResolutionPreview = self.supportsBatches || negotiated == FileMessage.highResolutionPreviewProtocolName
                        self.supportsFilePreview = self.supportsHighResolutionPreview || negotiated == FileMessage.previewProtocolName
                        self.supportsMacFileTransfer = self.supportsFilePreview || negotiated == FileMessage.protocolName
                        self.supportsPhotoTransfer = self.supportsMacFileTransfer || negotiated == FileMessage.photoProtocolName
                        self.supportsPortalPull = self.supportsPhotoTransfer || negotiated == PortalSnapshot.protocolName
                        self.receiveMessage(on: connection, key: key)
                        if self.role == .phone { self.sendSnapshot(on: connection) }
                    }
                case .waiting(let error) where sharing:
                    let denied = connection.currentPath?.unsatisfiedReason == .localNetworkDenied
                    if denied { self.issue = self.localNetworkIssue }
                    Self.shareLog.error("Share connection waiting: \(Self.networkErrorCode(error), privacy: .public), local network denied: \(denied, privacy: .public)")
                case .failed(let error):
                    if sharing { Self.shareLog.error("Share connection failed: \(Self.networkErrorCode(error), privacy: .public)") }
                    self.disconnect()
                case .cancelled:
                    self.disconnect()
                default: break
                }
            }
        }
        connection.start(queue: .main)
    }

    private func startShareSession(on connection: NWConnection, key: PairingKey) {
        shareSession = true
        supportsBatches = true
        supportsFilePreview = true
        supportsHighResolutionPreview = true
        supportsPhotoTransfer = false
        supportsClipboardShortcuts = false
        supportsClipboardDrag = false
        supportsMacFileTransfer = false

        #if os(macOS)
        if role == .mac {
            send(FileMessage.framed(.shareDestination, payload: Data(Self.localDeviceDisplayName.utf8)), on: connection)
            issue = nil
            status = .connected
        }
        #endif
        receiveMessage(on: connection, key: key)
    }

    static var localDeviceDisplayName: String {
        #if os(macOS)
        let name = Host.current().localizedName ?? ""
        return validDeviceName(name) ? name : "Mac"
        #else
        let device = UIDevice.current
        let name = device.name
        let isDefault = [device.model, device.localizedModel].contains { name.caseInsensitiveCompare($0) == .orderedSame }
        if !isDefault, validDeviceName(name) { return name }

        #if targetEnvironment(simulator)
        let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? ""
        #else
        var system = utsname()
        let model = uname(&system) == 0
            ? withUnsafeBytes(of: system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            : ""
        #endif
        return iPhoneModelNames[model] ?? (validDeviceName(device.localizedModel) ? device.localizedModel : "iPhone")
        #endif
    }

    #if os(iOS)
    // Product identifiers from Apple's CoreSimulator device profiles.
    private static let iPhoneModelNames = [
        "iPhone11,2": "iPhone XS",
        "iPhone11,4": "iPhone XS Max",
        "iPhone11,6": "iPhone XS Max",
        "iPhone11,8": "iPhone XR",
        "iPhone12,1": "iPhone 11",
        "iPhone12,3": "iPhone 11 Pro",
        "iPhone12,5": "iPhone 11 Pro Max",
        "iPhone12,8": "iPhone SE (2nd generation)",
        "iPhone13,1": "iPhone 12 mini",
        "iPhone13,2": "iPhone 12",
        "iPhone13,3": "iPhone 12 Pro",
        "iPhone13,4": "iPhone 12 Pro Max",
        "iPhone14,2": "iPhone 13 Pro",
        "iPhone14,3": "iPhone 13 Pro Max",
        "iPhone14,4": "iPhone 13 mini",
        "iPhone14,5": "iPhone 13",
        "iPhone14,6": "iPhone SE (3rd generation)",
        "iPhone14,7": "iPhone 14",
        "iPhone14,8": "iPhone 14 Plus",
        "iPhone15,2": "iPhone 14 Pro",
        "iPhone15,3": "iPhone 14 Pro Max",
        "iPhone15,4": "iPhone 15",
        "iPhone15,5": "iPhone 15 Plus",
        "iPhone16,1": "iPhone 15 Pro",
        "iPhone16,2": "iPhone 15 Pro Max",
        "iPhone17,1": "iPhone 16 Pro",
        "iPhone17,2": "iPhone 16 Pro Max",
        "iPhone17,3": "iPhone 16",
        "iPhone17,4": "iPhone 16 Plus",
        "iPhone17,5": "iPhone 16e",
        "iPhone18,1": "iPhone 17 Pro",
        "iPhone18,2": "iPhone 17 Pro Max",
        "iPhone18,3": "iPhone 17",
        "iPhone18,4": "iPhone Air",
        "iPhone18,5": "iPhone 17e",
        "iPhone19,2": "iPhone 18 Pro",
        "iPhone19,3": "iPhone 18 Pro Max",
        "iPhone19,4": "iPhone Duo",
        "iPhone19,7": "iPhone 18 Pro Max",
    ]
    #endif

    private static func validDeviceName(_ name: String) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name.utf8.count <= FileMessage.maxDeviceNameSize
            && name.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private static func peerDisplayNamePreference(_ key: PairingKey) -> String {
        "pairedPeerDisplayName.\(key.serviceName)"
    }

    private func receiveDeviceName(on connection: NWConnection, handle: @escaping @MainActor (String) -> Void) {
        receive(on: connection, count: 3) { [weak self, weak connection] length in
            guard let self, let connection else { return }
            let count = length.reduce(0) { $0 * 256 + Int($1) }
            guard (1...FileMessage.maxDeviceNameSize).contains(count) else { self.disconnect(); return }
            self.receive(on: connection, count: count) { [weak self] data in
                guard let self else { return }
                guard let name = String(data: data, encoding: .utf8), Self.validDeviceName(name) else {
                    self.disconnect()
                    return
                }
                handle(name)
            }
        }
    }

    private func receiveShareDestination(on connection: NWConnection, key: PairingKey) {
        receiveDeviceName(on: connection) { [weak self, weak connection] name in
            guard let self, let connection else { return }
            self.shareDestinationName = name
            self.triedCachedShareRoute = false
            Self.shareLog.notice("iPhone received authenticated Share destination")
            self.issue = nil
            self.status = .connected
            self.sendSnapshot(on: connection)
            self.probeClock(on: connection)
            self.receiveMessage(on: connection, key: key)
        }
    }

    private func receivePeerDisplayName(on connection: NWConnection, key: PairingKey) {
        receiveDeviceName(on: connection) { [weak self, weak connection] name in
            guard let self, let connection else { return }
            if self.pairedKey?.serviceName == key.serviceName, self.peerDisplayName != name {
                self.peerDisplayName = name
                UserDefaults.standard.set(name, forKey: Self.peerDisplayNamePreference(key))
            }
            self.receiveMessage(on: connection, key: key)
        }
    }

    private func exchangeKey(on connection: NWConnection) {
        if role == .mac, let offeredKey {
            send(Data(offeredKey.code.utf8), on: connection)
            // Older iPhones close here and are rediscovered through Bonjour.
            receive(on: connection, count: 2) { [weak self, weak connection] bytes in
                guard let self, let connection else { return }
                let port = bytes.reduce(UInt16(0)) { ($0 << 8) | UInt16($1) }
                if let port = NWEndpoint.Port(rawValue: port), port.rawValue != 0 {
                    let endpoints = [connection.currentPath?.remoteEndpoint, connection.endpoint]
                    for case let .hostPort(host, _)? in endpoints where ShareRoute.isNumeric(host) {
                        self.directPairingEndpoint = .hostPort(host: host, port: port)
                        break
                    }
                }
                self.disconnect()
                self.retryAfter = 0
                self.maintainConnection()
            }
        } else if role == .phone {
            receive(on: connection, count: PairingKey.newKeyLength) { [weak self, weak connection] data in
                guard let self, let connection else { return }
                guard let key = PairingKey(saved: String(decoding: data, as: UTF8.self)) else {
                    self.disconnect()
                    return
                }
                guard self.savePairingIfNeeded(key) else { return }
                // Advertise the permanent listener and send its port on the authenticated PIN stream.
                // Older Macs close the PIN stream as soon as they receive the first port byte.
                let pinListener = self.listener
                self.listener = nil
                pinListener?.cancel()
                self.pairingHandoff = connection
                self.pairingDeadline = self.now + 30
                self.maintainConnection()
            }
        }
    }

    private func receiveMessage(on connection: NWConnection, key: PairingKey) {
        receive(on: connection, count: 1) { [weak self, weak connection] data in
            guard let self, let connection, let byte = data.first else { return }
            if !self.shareSession && !self.supportsPhotoTransfer {
                self.handleSnapshot(byte, on: connection, key: key)
                return
            }
            switch FileMessage(rawValue: byte) {
            case .snapshot:
                self.receive(on: connection, count: 1) { [weak self, weak connection] snapshot in
                    guard let self, let connection, let byte = snapshot.first else { return }
                    if self.shareSession {
                        guard self.status == .connected, byte == 0 else { self.disconnect(); return }
                        self.receiveMessage(on: connection, key: key)
                    } else {
                        self.handleSnapshot(byte, on: connection, key: key)
                    }
                }
            case .shareDestination where self.shareSession && self.role == .phone && self.status != .connected:
                self.receiveShareDestination(on: connection, key: key)
            case .sharePort where self.role == .phone && self.supportsShareRoute && self.status == .connected:
                self.receiveSharePort(on: connection, key: key)
            case .peerDisplayName where self.supportsPeerDisplayName && self.status == .connected:
                self.receivePeerDisplayName(on: connection, key: key)
            case .webPushSetup where self.supportsWebPushSetup && self.status == .connected:
                self.receiveWebPushSetup(on: connection, key: key)
            case .preview where self.supportsFilePreview && self.status == .connected:
                self.receivePreview(on: connection, key: key)
            case .clipboard where !self.phonePeer && !self.shareSession && self.supportsBatches && self.status == .connected:
                self.receiveClipboard(on: connection, key: key)
            case .trial where self.supportsTwoWayTrial && self.status == .connected:
                self.receiveTrial(on: connection, key: key)
            case .cancelBatch where self.supportsBatches && self.status == .connected && self.incomingFile == nil
                    && (!self.shareSession || self.role == .mac):
                self.interruptIncomingBatch()
                self.receiveMessage(on: connection, key: key)
            case .start where self.status == .connected && self.canReceiveFiles && self.incomingFile == nil:
                self.receiveFileHeader(on: connection, key: key)
            case .chunk where self.canReceiveFiles:
                self.receiveFileChunk(on: connection, key: key)
            case .saved, .rejected:
                guard let file = self.outgoingFile, file.remaining == 0 else {
                    self.disconnect()
                    return
                }
                if byte == FileMessage.saved.rawValue && self.supportsFilePreview {
                    self.receive(on: connection, count: 8) { [weak self, weak connection] data in
                        guard let self, let connection else { return }
                        let bits = data.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                        let time = Double(bitPattern: bits)
                        guard time.isFinite else { self.disconnect(); return }
                        self.outgoingFile = nil
                        let confirmation = time == 0 ? nil : self.localTime(nearNow: time)
                        file.onSaved?(confirmation)
                        file.receipt.resume(returning: confirmation)
                        self.receiveMessage(on: connection, key: key)
                    }
                } else {
                    self.outgoingFile = nil
                    if byte == FileMessage.saved.rawValue {
                        file.onSaved?(nil)
                        file.receipt.resume(returning: nil)
                    } else {
                        file.receipt.resume(throwing: FileTransferError.saveFailed)
                    }
                    self.receiveMessage(on: connection, key: key)
                }
            default:
                self.disconnect()
            }
        }
    }

    func sendWebPushRegistration(_ data: Data, id: UUID) -> Bool {
        guard role == .phone, status == .connected, supportsWebPushSetup, let connection else { return false }
        return sendWebPushSetup(.registration(id: id, data: data), on: connection)
    }

    private func sendWebPushSetup(_ message: WebPushSetup, on connection: NWConnection) -> Bool {
        guard let payload = try? JSONEncoder().encode(message), payload.count <= FileMessage.maxWebPushSetupSize else {
            return false
        }
        send(FileMessage.framed(.webPushSetup, payload: payload), on: connection)
        return true
    }

    private func receiveWebPushSetup(on connection: NWConnection, key: PairingKey) {
        receive(on: connection, count: 3) { [weak self, weak connection] length in
            guard let self, let connection else { return }
            let size = length.reduce(0) { ($0 << 8) | Int($1) }
            guard (1...FileMessage.maxWebPushSetupSize).contains(size) else { self.disconnect(); return }
            self.receive(on: connection, count: size) { [weak self, weak connection] data in
                guard let self, let connection else { return }
                switch (self.role, try? JSONDecoder().decode(WebPushSetup.self, from: data)) {
                case let (.mac, .registration(id, registration)):
                    let accepted = self.registerWebPush?(registration, key.serviceName) ?? false
                    _ = self.sendWebPushSetup(.result(id: id, accepted: accepted), on: connection)
                case let (.phone, .result(id, accepted)):
                    self.webPushSetupResult.send((id, accepted))
                default:
                    self.disconnect()
                    return
                }
                self.receiveMessage(on: connection, key: key)
            }
        }
    }

    private func handleSnapshot(_ byte: UInt8, on connection: NWConnection, key: PairingKey) {
        guard hasInteractivePhotoAccess || pairedKey?.code == key.code else { disconnect(); return }
        guard supportsPortalPull || byte <= 1 else { disconnect(); return }
        if status != .connected {
            guard savePairingIfNeeded(key) else { return }
            pairingDeadline = nil
            issue = nil
            let didPair = completingPairing
            completingPairing = false
            status = .connected
            if macCubePairingKey?.code == key.code { completeMacCubePairing(key) }
            if didPair { pairingCompleted.send() }
            sendSnapshot(on: connection)
            if supportsPeerDisplayName {
                send(FileMessage.framed(.peerDisplayName, payload: Data(Self.localDeviceDisplayName.utf8)), on: connection)
            }
            probeClock(on: connection)
            advertiseSharePort(on: connection)
            resumeClipboardRequest()
            refreshClipboardOffers()
            resumePhoneTrial()
        }
        receivedPull = PortalSnapshot.decode(byte)
        if receivedPull == nil && remoteFilePreview == nil && !receivingBatch { incomingRoute = nil }
        updatePresentedPull()
        receiveMessage(on: connection, key: key)
    }

    private func advertiseSharePort(on connection: NWConnection) {
        guard supportsShareRoute, role == .mac, let port = shareReceiver?.listener?.port?.rawValue,
              port != 0 else { return }
        if let lastAdvertisedSharePort, lastAdvertisedSharePort.port == port,
           now - lastAdvertisedSharePort.at < 6 * 60 * 60 { return }
        lastAdvertisedSharePort = (port, now)
        send(Data([FileMessage.sharePort.rawValue, UInt8(port >> 8), UInt8(truncatingIfNeeded: port)]), on: connection)
    }

    private func receiveSharePort(on connection: NWConnection, key: PairingKey) {
        receive(on: connection, count: 2) { [weak self, weak connection] bytes in
            guard let self, let connection else { return }
            let port = bytes.reduce(UInt16(0)) { ($0 << 8) | UInt16($1) }
            if port != 0 {
                self.cacheShareRoute(port: port, from: connection, for: key)
            }
            self.receiveMessage(on: connection, key: key)
        }
    }

    private func receive(on connection: NWConnection, count: Int, handle: @escaping @MainActor (Data) -> Void) {
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self, weak connection] data, _, _, error in
            MainActor.assumeIsolated {
                guard let self, let connection, self.connection === connection else { return }
                guard error == nil, let data, data.count == count else {
                    self.disconnect()
                    return
                }
                self.lastReceived = self.now
                handle(data)
            }
        }
    }

    private func sendSnapshot(on connection: NWConnection) {
        pendingSnapshot?.cancel()
        pendingSnapshot = nil
        lastSent = now
        let byte = shareSession ? 0 : (supportsPortalPull ? localSnapshot : min(1, localSnapshot))
        send(Data(shareSession || supportsPhotoTransfer ? [FileMessage.snapshot.rawValue, byte] : [byte]), on: connection)
    }

    private func send(_ data: Data, on connection: NWConnection) {
        connection.send(content: data, completion: .contentProcessed { [weak self, weak connection] error in
            MainActor.assumeIsolated {
                guard error != nil, let self, let connection, self.connection === connection else { return }
                self.disconnect()
            }
        })
    }

    #if os(iOS) && !PORTAL_SHARE_EXTENSION
    func copyMacClipboardToPhone() {
        guard canStartClipboardShortcut else { return }
        guard pairedTransferQueueID != nil else {
            finishClipboard(success: false, message: "Pair with your Mac first.")
            return
        }
        guard status == .connected, let connection else {
            finishClipboard(success: false, message: "Mac is unavailable. Try again when it reconnects.")
            return
        }
        guard supportsClipboardShortcuts else {
            finishClipboard(success: false, message: "Update Portal on your Mac to use Copy.")
            return
        }
        let id = UUID()
        clipboardNotice = nil
        clipboardRequest = id
        clipboardActivity = .copyingFromMac
        guard sendClipboard(.shortcutCopy(id), on: connection) else {
            finishClipboard(success: false)
            return
        }
        beginClipboardReceiptTimeout(for: id)
    }

    func sendPhoneClipboardToMac(_ contents: [[String: Data]]) {
        guard clipboardActivity == nil, clipboardDrag == nil else { return }
        guard !isTransferring else {
            finishClipboard(success: false, message: "Try again when the file transfer finishes.")
            return
        }
        guard Self.isSupportedClipboard(contents) else {
            finishClipboard(success: false, message: "The clipboard is empty or too large.")
            return
        }
        queueClipboardDropToMac(contents)
    }

    private var canStartClipboardShortcut: Bool {
        clipboardActivity == nil && clipboardDrag == nil && !isTransferring
    }

    func stagePhoneClipboard(_ contents: [[String: Data]], bitmap: CGImage?, pasteboardChangeCount: Int) {
        guard Self.isSupportedClipboard(contents) else {
            clipboardNotice = ClipboardNotice(text: "The clipboard is empty or too large.", success: false)
            return
        }
        if clipboardActivity == nil { clipboardNotice = nil }
        rememberPhoneClipboard(contents, bitmap: bitmap, pasteboardChangeCount: pasteboardChangeCount)
    }

    func clearPhoneClipboard(cardID: UUID) -> Bool {
        let pasteboard = UIPasteboard.general
        guard let card = phoneClipboardCard, card.id == cardID else { return false }
        guard card.pasteboardChangeCount == pasteboard.changeCount else {
            clipboardNotice = ClipboardNotice(text: "The clipboard changed. Paste it again first.", success: false)
            return false
        }
        pasteboard.setItems([], options: [.localOnly: true])
        phoneClipboardContents = nil
        phoneClipboardCard = nil
        clipboardNotice = nil
        return true
    }

    private func rememberPhoneClipboard(_ contents: [[String: Data]], bitmap: CGImage? = nil, pasteboardChangeCount: Int) {
        phoneClipboardContents = contents
        let bitmap = bitmap ?? Self.phoneClipboardBitmap(contents)
        phoneClipboardCard = Self.makeClipboardPreview(contents, bitmap: bitmap).map {
            PhoneClipboardCard(preview: $0, displayImage: bitmap.map { UIImage(cgImage: $0) },
                               pasteboardChangeCount: pasteboardChangeCount)
        }
    }

    nonisolated static func phoneClipboardBitmap(_ contents: [[String: Data]]) -> CGImage? {
        guard let item = contents.first else { return nil }
        let pixelLimit = ClipboardPreview.pixelLimit
        if let image = clipboardMediaTypes.first(where: { $0.conforms(to: .image) && item[$0.identifier] != nil }),
           let data = item[image.identifier] {
            return imageClipboardBitmap(data, pixelLimit: pixelLimit)
        }
        return item[UTType.pdf.identifier].flatMap { pdfClipboardBitmap($0, pixelLimit: pixelLimit) }
    }
    #endif

    func refreshClipboardOffers() {
        guard role == .phone, allowsInteractiveTransfer, clipboardTabVisible, supportsClipboardDrag, status == .connected,
              let connection, clipboardActivity == nil, !isTransferring else { return }
        if let drag = clipboardDrag {
            if drag.releasedAt == nil, let sample = phoneDragSample, sample.id == drag.id {
                moveClipboardDrag(pull: sample.pull, pose: sample.pose)
            }
            return
        }
        sendClipboard(.offerRequest(knownID: macClipboardOffer?.id, presentationVersion: 2), on: connection)
    }

    func setClipboardTabVisible(_ visible: Bool) {
        guard role == .phone, clipboardTabVisible != visible else { return }
        clipboardTabVisible = visible
        if visible { refreshClipboardOffers() }
        else {
            macClipboardOffer = nil
            cancelClipboardDrag()
        }
    }

    @discardableResult
    func beginClipboardDrag(_ direction: ClipboardDirection) -> Bool {
        guard role == .phone, clipboardTabVisible, clipboardActivity == nil, clipboardDrag == nil, !isTransferring else { return false }
        guard pairedTransferQueueID != nil else {
            finishClipboard(success: false, message: "Pair with your Mac first.")
            return false
        }
        guard direction != .toPhone || (status == .connected && supportsClipboardDrag) else { return false }
        let offer = direction == .toPhone ? macClipboardOffer : nil
        let preview = offer?.preview ?? (direction == .toMac ? phoneClipboardCard?.preview : nil)
        guard let preview, status != .connected || supportsClipboardDrag else { return false }
        let drag = ClipboardDrag(id: UUID(), direction: direction, preview: preview, offerID: offer?.id, beganAt: now)
        clipboardNotice = nil
        clipboardDrag = drag
        phoneDragSample = nil
        lastClipboardMotionAt = -.infinity
        if let connection, supportsClipboardDrag, status == .connected {
            sendClipboard(.dragBegin(drag.id, direction, direction == .toMac ? preview : nil, offerID: offer?.id), on: connection)
        }
        return true
    }

    func moveClipboardDrag(pull: Double, pose: PortalFilePreview.Pose) {
        guard var drag = clipboardDrag, drag.releasedAt == nil, pull.isFinite, pose.isValid else { return }
        drag.pull = min(1, max(0, pull))
        drag.pose = pose
        phoneDragSample = drag
        guard now - lastClipboardMotionAt >= 1.0 / 30 else { return }
        lastClipboardMotionAt = now
        clipboardMotion.send(drag)
        if let connection, supportsClipboardDrag, status == .connected {
            sendClipboard(.dragMove(drag.id, drag.pull, pose), on: connection)
        }
    }

    @discardableResult
    func dropClipboardDrag() -> Bool {
        guard let active = clipboardDrag, active.releasedAt == nil,
              var drag = phoneDragSample, drag.id == active.id, PortalAppearance.isInDropZone(at: drag.pull) else { return false }
        let contents = drag.direction == .toMac ? phoneClipboardContents : nil
        guard drag.direction == .toPhone || contents != nil else {
            cancelClipboardDrag()
            finishClipboard(success: false, message: "The clipboard changed. Paste it again first.")
            return false
        }
        phoneDragSample = nil
        guard let connection, supportsClipboardDrag, status == .connected else {
            clipboardDrag = nil
            if let contents { queueClipboardDropToMac(contents) }
            return contents != nil
        }
        drag.releasedAt = now
        drag.pull = 0.84
        clipboardDrag = drag
        clipboardRequest = drag.id
        clipboardActivity = drag.direction == .toMac ? .writingToMac : .copyingFromMac
        sendClipboard(.dragMove(drag.id, drag.pull, drag.pose), on: connection)
        guard sendClipboard(.dragDrop(drag.id, contents), on: connection) else {
            abortClipboardGesture(drag.id, on: connection)
            finishClipboard(success: false, message: "The clipboard is too large to send.")
            return false
        }
        beginClipboardReceiptTimeout(for: drag.id)
        return true
    }

    func cancelClipboardDrag() {
        guard let drag = clipboardDrag, drag.releasedAt == nil else { return }
        abortClipboardGesture(drag.id, on: connection)
    }

    private func abortClipboardGesture(_ id: UUID, on connection: NWConnection?) {
        if let connection, supportsClipboardDrag { sendClipboard(.dragCancel(id), on: connection) }
        phoneDragSample = nil
        clipboardDrag = nil
        if clipboardRequest == id { resetClipboardRequest() }
    }

    func cancelClipboardRequest() {
        guard role == .phone, let clipboardActivity, clipboardActivity.canCancel else { return }
        if let drag = clipboardDrag, drag.id == clipboardRequest {
            abortClipboardGesture(drag.id, on: connection)
            return
        }
        resetClipboardRequest()
        clipboardNotice = nil
    }

    func dismissClipboardNotice(_ id: UUID) {
        if clipboardNotice?.id == id { clipboardNotice = nil }
    }

    private func queueClipboardDropToMac(_ contents: [[String: Data]]) {
        guard role == .phone, !sharingOnly, !shareSession, clipboardActivity == nil else { return }
        guard let peer = pairedTransferQueueID else {
            finishClipboard(success: false, message: "Pair with your Mac first.")
            return
        }
        clipboardNotice = nil
        pendingClipboard = PendingClipboard(peer: peer, contents: contents)
        clipboardActivity = .waiting
        resumeClipboardRequest()
    }

    private func resumeClipboardRequest() {
        guard let pendingClipboard, status == .connected, let connection else { return }
        guard pendingClipboard.peer == pairedTransferQueueID, supportsClipboardDrag else {
            finishClipboard(success: false, message: "Update Portal on your Mac.")
            return
        }
        self.pendingClipboard = nil
        let id = UUID()
        clipboardRequest = id
        clipboardActivity = .writingToMac
        guard sendClipboard(.contents(id, pendingClipboard.contents), on: connection) else {
            finishClipboard(success: false, message: "The clipboard is empty or too large to send.")
            return
        }
        beginClipboardReceiptTimeout(for: id)
    }

    private func beginClipboardReceiptTimeout(for id: UUID) {
        clipboardTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(25)) } catch { return }
            guard let self, self.clipboardRequest == id else { return }
            self.finishLostClipboardReceipt()
        }
    }

    private func finishLostClipboardReceipt() {
        let message = clipboardActivity == .writingToMac ? "Mac didn’t confirm the clipboard update." : nil
        if let drag = clipboardDrag, drag.id == clipboardRequest {
            abortClipboardGesture(drag.id, on: connection)
        }
        finishClipboard(success: false, message: message)
    }

    private func finishClipboard(success: Bool, message: String? = nil) {
        let successMessage: String
        switch clipboardActivity {
        case .copyingFromMac: successMessage = "Copied to iPhone"
        case .writingToMac: successMessage = "Copied to Mac"
        default: successMessage = "Clipboard copied"
        }
        resetClipboardRequest()
        clipboardNotice = ClipboardNotice(text: message ?? (success ? successMessage : "Couldn’t copy the clipboard"), success: success)
    }

    private func resetClipboardRequest() {
        clipboardTimeout?.cancel()
        clipboardTimeout = nil
        clipboardRequest = nil
        clipboardRequestMacVersion = nil
        pendingClipboard = nil
        clipboardActivity = nil
    }

    @discardableResult
    private func sendClipboard(_ message: ClipboardMessage, on connection: NWConnection) -> Bool {
        guard allowsInteractiveTransfer, !shareSession else { return false }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        guard let data = try? encoder.encode(message), data.count <= FileMessage.maxClipboardSize else { return false }
        send(FileMessage.framed(.clipboard, payload: data), on: connection)
        return true
    }

    private func receiveClipboard(on connection: NWConnection, key: PairingKey) {
        receive(on: connection, count: 3) { [weak self, weak connection] length in
            guard let self, let connection else { return }
            let count = length.reduce(0) { $0 * 256 + Int($1) }
            guard (1...FileMessage.maxClipboardSize).contains(count) else { self.disconnect(); return }
            self.receiveClipboardPayload(on: connection, key: key, bytes: NSMutableData(), remaining: count, deadline: self.now + 20)
        }
    }

    private func receiveClipboardPayload(on connection: NWConnection, key: PairingKey, bytes: NSMutableData,
                                         remaining: Int, deadline: TimeInterval) {
        let count = min(remaining, FileMessage.chunkSize)
        receive(on: connection, count: count) { [weak self, weak connection] chunk in
            guard let self, let connection else { return }
            guard self.now < deadline else { self.disconnect(); return }
            bytes.append(chunk)
            if remaining > count {
                self.receiveClipboardPayload(on: connection, key: key, bytes: bytes, remaining: remaining - count, deadline: deadline)
                return
            }
            guard let message = try? JSONDecoder().decode(ClipboardMessage.self, from: bytes as Data) else {
                self.disconnect()
                return
            }
            self.handleClipboard(message, on: connection)
            self.receiveMessage(on: connection, key: key)
        }
    }

    private func handleClipboard(_ message: ClipboardMessage, on connection: NWConnection) {
        guard allowsInteractiveTransfer else { return }
        switch message {
        case let .request(id):
            // Older button requests predate explicit clipboard shortcuts.
            if role == .mac { sendClipboard(.receipt(id, false), on: connection) }
        case let .shortcutCopy(id):
            #if os(macOS)
            guard role == .mac, supportsClipboardShortcuts else { return }
            guard clipboardRequest == nil, clipboardDrag == nil, !isTransferring else {
                sendClipboard(.shortcutContents(id, nil), on: connection)
                return
            }
            let board = NSPasteboard.general
            let version = board.changeCount
            let contents = Self.readClipboard(board)
            guard self.connection === connection else { return }
            if board.changeCount != version || !Self.isSupportedClipboard(contents)
                || !sendClipboard(.shortcutContents(id, contents), on: connection) {
                sendClipboard(.shortcutContents(id, nil), on: connection)
            }
            #endif
        case let .shortcutContents(id, contents):
            guard role == .phone, supportsClipboardShortcuts, clipboardRequest == id,
                  clipboardActivity == .copyingFromMac, clipboardDrag == nil else { return }
            guard let contents, writeReceivedClipboard(contents) else {
                finishClipboard(success: false, message: "Couldn’t copy from Mac. Check its clipboard and try again.")
                return
            }
            finishClipboard(success: true)
        case let .contents(id, contents):
            guard role == .mac else { return }
            // Drag-capable phones use this message to deliver drops queued while offline.
            guard supportsClipboardDrag, clipboardRequest == nil, clipboardDrag == nil, !isTransferring else {
                sendClipboard(.receipt(id, false), on: connection)
                return
            }
            let saved = writeReceivedClipboard(contents)
            if saved { publishWrittenMacClipboard(on: connection) }
            sendClipboard(.receipt(id, saved), on: connection)
            finishClipboard(success: saved)
        case let .receipt(id, saved):
            guard role == .phone, clipboardRequest == id, clipboardDrag == nil else { return }
            finishClipboard(success: saved)
        case let .offerRequest(knownID, presentationVersion):
            #if os(macOS)
            guard role == .mac, supportsClipboardDrag, !isTransferring else { return }
            usesRetainedClipboardOffers = (presentationVersion ?? 1) >= 2
            let offer = currentMacClipboardOffer()
            if offer?.id != knownID { sendMacClipboardOffer(offer, on: connection) }
            #endif
        case let .offer(offer):
            guard role == .phone, clipboardTabVisible, supportsClipboardDrag, offer?.preview.isValid != false else { return }
            if macClipboardOffer != offer { macClipboardOffer = offer }
        case let .dragBegin(id, direction, preview, offerID):
            #if os(macOS)
            guard role == .mac, supportsClipboardDrag, clipboardRequest == nil, !isTransferring else {
                if supportsClipboardDrag { sendClipboard(.dragCancel(id), on: connection) }
                return
            }
            let offered = direction == .toPhone ? currentMacClipboardOffer() : nil
            let candidate = direction == .toPhone ? (offered?.id == offerID ? offered?.preview : nil) : preview
            guard let candidate, candidate.isValid else {
                sendClipboard(.dragCancel(id), on: connection)
                return
            }
            clipboardDrag = ClipboardDrag(id: id, direction: direction, preview: candidate, offerID: offerID, beganAt: now)
            lastClipboardMotionAt = now
            #endif
        case let .dragMove(id, pull, pose):
            guard role == .mac, supportsClipboardDrag, var drag = clipboardDrag, drag.id == id,
                  drag.releasedAt == nil, pull.isFinite, (0...1).contains(pull), pose.isValid else { return }
            drag.pull = pull
            drag.pose = pose
            clipboardDrag = drag
            lastClipboardMotionAt = now
        case let .dragCancel(id):
            guard supportsClipboardDrag, clipboardDrag?.id == id else { return }
            let refusedDrop = role == .phone && clipboardDrag?.releasedAt != nil && clipboardRequest == id
            clipboardDrag = nil
            if refusedDrop {
                finishClipboard(success: false, message: "Mac couldn’t accept the clipboard. Try again.")
            } else if clipboardRequest == id {
                resetClipboardRequest()
            }
            refreshClipboardOffers()
        case let .dragDrop(id, contents):
            guard role == .mac, supportsClipboardDrag, var drag = clipboardDrag,
                  drag.id == id, drag.releasedAt == nil, clipboardRequest == nil,
                  PortalAppearance.isInDropZone(at: drag.pull) else { return }
            drag.releasedAt = now
            drag.pull = 0.84
            clipboardDrag = drag
            clipboardRequest = id
            if drag.direction == .toMac {
                saveClipboardDrag(contents ?? [], id: id, on: connection)
            } else {
                #if os(macOS)
                let version = NSPasteboard.general.changeCount
                guard offeredMacClipboard?.offer?.id == drag.offerID, offeredMacClipboard?.version == version else {
                    rejectClipboardDrag(id: id, on: connection)
                    return
                }
                let contents = Self.readClipboard()
                guard NSPasteboard.general.changeCount == version, self.connection === connection,
                      clipboardRequest == id, Self.isSupportedClipboard(contents),
                      sendClipboard(.dragContents(id, contents), on: connection) else {
                    if self.connection === connection && clipboardRequest == id {
                        rejectClipboardDrag(id: id, on: connection)
                    }
                    return
                }
                clipboardRequestMacVersion = version
                beginClipboardReceiptTimeout(for: id)
                #endif
            }
        case let .dragContents(id, contents):
            guard role == .phone, supportsClipboardDrag, clipboardRequest == id,
                  clipboardDrag?.id == id, clipboardDrag?.direction == .toPhone else { return }
            saveClipboardDrag(contents, id: id, on: connection)
        case let .dragReceipt(id, saved, confirmedAt):
            guard supportsClipboardDrag, clipboardRequest == id, clipboardDrag?.id == id else { return }
            if saved, !usesRetainedClipboardOffers, let version = clipboardRequestMacVersion { consumedMacClipboardVersion = version }
            let confirmation = confirmedAt.flatMap { $0.isFinite ? localTime(nearNow: $0) : nil }
            completeClipboardDrag(saved: saved, confirmedAt: confirmation)
        }
    }

    private func saveClipboardDrag(_ contents: [[String: Data]], id: UUID, on connection: NWConnection) {
        let saved = writeReceivedClipboard(contents)
        if saved { publishWrittenMacClipboard(on: connection) }
        let confirmation = saved ? now + 0.12 : nil
        sendClipboard(.dragReceipt(id, saved, confirmedAt: confirmation.map(synchronizedTime)), on: connection)
        completeClipboardDrag(saved: saved, confirmedAt: confirmation)
    }

    private func publishWrittenMacClipboard(on connection: NWConnection) {
        #if os(macOS)
        guard role == .mac else { return }
        sendMacClipboardOffer(currentMacClipboardOffer(), on: connection)
        #endif
    }

    private func rejectClipboardDrag(id: UUID, on connection: NWConnection) {
        sendClipboard(.dragReceipt(id, false, confirmedAt: nil), on: connection)
        completeClipboardDrag(saved: false, confirmedAt: nil)
    }

    private func completeClipboardDrag(saved: Bool, confirmedAt: TimeInterval?) {
        guard saved, var drag = clipboardDrag else {
            clipboardDrag = nil
            finishClipboard(success: false, message: "Couldn’t copy. The clipboard may have changed.")
            refreshClipboardOffers()
            return
        }
        let confirmedAt = confirmedAt ?? now
        drag.confirmationAt = confirmedAt
        clipboardDrag = drag
        finishClipboard(success: true)
        Task { [weak self, id = drag.id] in
            guard let self else { return }
            let end = PortalConfirmation(startedAt: confirmedAt).endsAt
            do { try await Task.sleep(for: .seconds(max(0, end - self.now))) } catch { return }
            guard self.clipboardDrag?.id == id else { return }
            self.clipboardDrag = nil
            self.refreshClipboardOffers()
        }
    }

    #if os(macOS)
    private func sendMacClipboardOffer(_ offer: ClipboardOffer?, on connection: NWConnection) {
        let outgoing = usesRetainedClipboardOffers ? offer : offer.map {
            ClipboardOffer(id: $0.id, preview: $0.preview.legacyOfferPreview())
        }
        sendClipboard(.offer(outgoing), on: connection)
    }

    private func currentMacClipboardOffer() -> ClipboardOffer? {
        let board = NSPasteboard.general
        let version = board.changeCount
        if !usesRetainedClipboardOffers, consumedMacClipboardVersion == version { return nil }
        let readsAreAllowed: Bool
        if #available(macOS 15.4, *) { readsAreAllowed = board.accessBehavior == .alwaysAllow }
        else { readsAreAllowed = true }
        if let cached = offeredMacClipboard, cached.version == version,
           cached.readable == nil || cached.readable == readsAreAllowed {
            return cached.offer
        }
        let hasFileReference = board.types?.contains(.fileURL) == true
        let available = Self.clipboardMediaTypes.first {
            board.canReadItem(withDataConformingToTypes: [$0.identifier])
        } ?? Self.clipboardSupportedTypes.first {
            board.canReadItem(withDataConformingToTypes: [$0.identifier])
        }
        var result: ClipboardOffer?
        if hasFileReference || available != nil {
            let kind = hasFileReference ? .document : Self.clipboardKind(for: available ?? .data)
            let preview = readsAreAllowed ? Self.readMacClipboardPreview(board) : nil
            result = ClipboardOffer(id: UUID(), preview: preview ?? ClipboardPreview(kind: kind))
        }
        if board.changeCount == version { offeredMacClipboard = (version, readsAreAllowed, result) }
        return result
    }
    private static func clipboardFileURL(in item: NSPasteboardItem) -> URL? {
        guard let value = item.string(forType: .fileURL), let url = URL(string: value), url.isFileURL,
              url.host == nil || url.host == "" || url.host == "localhost" else { return nil }
        return url
    }

    @MainActor
    private struct ClipboardMediaFile {
        let url: URL
        let type: UTType

        var kind: ClipboardPreview.Kind { clipboardKind(for: type) }

        init?(_ url: URL) {
            guard let type = UTType(filenameExtension: url.pathExtension),
                  let supported = clipboardMediaTypes.first(where: { type.conforms(to: $0) }) else { return nil }
            self.url = url
            self.type = supported
        }

        func preview() -> ClipboardPreview {
            let image = withReadableFile { url in
                if type == .pdf {
                    return PortalFilePreview.pdfThumbnail(CGPDFDocument(url as CFURL), pixelLimit: clipboardThumbnailPixels)
                        .flatMap(encodeClipboardThumbnail)
                }
                return PortalFilePreview.thumbnail(at: url, pixelLimit: clipboardThumbnailPixels,
                                                   byteLimit: clipboardThumbnailBytes, preserveAlpha: true)
            }
            return ClipboardPreview(kind: kind, text: clipboardTextSample(url.lastPathComponent), image: image)
        }

        func data(upTo limit: Int) -> Data? {
            withReadableFile { url in
                guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
                defer { try? handle.close() }
                guard let bytes = try? handle.read(upToCount: limit + 1), (1...limit).contains(bytes.count) else { return nil }
                return bytes
            }
        }

        private func withReadableFile<T>(_ read: (URL) -> T?) -> T? {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return nil }
            return read(url)
        }
    }

    static func readMacClipboardPreview(_ board: NSPasteboard) -> ClipboardPreview? {
        guard let item = board.pasteboardItems?.first else { return nil }
        let fileURL = clipboardFileURL(in: item)
        if let fileURL, let file = ClipboardMediaFile(fileURL) { return file.preview() }
        if let type = clipboardMediaTypes.first(where: { $0.conforms(to: .image) && item.types.contains(.init($0.identifier)) }),
           let data = item.data(forType: .init(type.identifier)) {
            var preview = makeClipboardPreview([[type.identifier: data]])
            if let fileURL { preview?.text = clipboardTextSample(fileURL.lastPathComponent) }
            return preview
        }
        if item.types.contains(.pdf) {
            return ClipboardPreview(kind: .document, text: fileURL.flatMap { clipboardTextSample($0.lastPathComponent) },
                                    image: item.data(forType: .pdf).flatMap(pdfClipboardThumbnail))
        }
        if let fileURL {
            return ClipboardPreview(kind: .document, text: clipboardTextSample(fileURL.lastPathComponent))
        }
        let textTypes: [NSPasteboard.PasteboardType] = [
            .string, .init(UTType.plainText.identifier), .init(UTType.utf16PlainText.identifier)
        ]
        let text = textTypes.lazy.compactMap { item.string(forType: $0) }.first
        if let preview = clipboardTextPreview(text, explicitURL: item.string(forType: .URL)) { return preview }
        if let data = item.data(forType: .rtf), data.count <= 512 * 1024,
           let richText = NSAttributedString(rtf: data, documentAttributes: nil),
           let sample = clipboardTextSample(richText.string) {
            return ClipboardPreview(kind: .text, text: sample)
        }
        return makeClipboardPreview(readClipboard(board))
    }
    #endif

    nonisolated static let clipboardSupportedTypes: [UTType] = [
        UTType.utf8PlainText, .plainText, .rtf, .html, .url, .png, .jpeg, .tiff, .heic, .gif, .pdf
    ]
    nonisolated private static let clipboardMediaTypes = clipboardSupportedTypes.filter { $0.conforms(to: .image) || $0 == .pdf }
    private static let clipboardTypes = clipboardSupportedTypes.map(\.identifier)
    nonisolated private static let clipboardRawLimit = 5 * 1024 * 1024

    private static func clipboardKind(for type: UTType) -> ClipboardPreview.Kind {
        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .url) { return .link }
        if type.conforms(to: .text) { return .text }
        return .document
    }

    private static func clipboardTextPreview(_ text: String?, explicitURL: String?) -> ClipboardPreview? {
        let plain = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let target = explicitURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        // A selection may contain a hyperlink and also publish its target as public.url.
        // Keep the selection itself for the card, just as pasting into a text field would.
        guard let value = plain.isEmpty ? target : plain,
              let sample = clipboardTextSample(value) else { return nil }
        let matchesTarget = value == target
        guard matchesTarget || value.prefix(4).lowercased() == "http",
              value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let url = URLComponents(string: value), let scheme = url.scheme?.lowercased(), url.url != nil else {
            return ClipboardPreview(kind: .text, text: sample)
        }
        let isLink: Bool
        if scheme == "https" || scheme == "http" {
            isLink = url.host?.isEmpty == false
        } else {
            isLink = matchesTarget && value.utf8.count > scheme.utf8.count + 1
        }
        return ClipboardPreview(kind: isLink ? .link : .text, text: sample)
    }

    private static func clipboardTextSample(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let bytes = trimmed.utf8
        var end = bytes.index(bytes.startIndex, offsetBy: 120, limitedBy: bytes.endIndex) ?? bytes.endIndex
        while String.Index(end, within: trimmed) == nil { bytes.formIndex(before: &end) }
        return String(decoding: bytes[..<end], as: UTF8.self) + (end == bytes.endIndex ? "" : "…")
    }

    // Outgoing iPhone drags keep their small thumbnail for compatibility with older Macs.
    #if os(macOS)
    private static let clipboardThumbnailPixels = ClipboardPreview.pixelLimit
    private static let clipboardThumbnailBytes = ClipboardPreview.imageLimit
    #else
    private static let clipboardThumbnailPixels = PortalFilePreview.legacyPixelLimit
    private static let clipboardThumbnailBytes = ClipboardPreview.legacyImageLimit
    #endif

    private static func encodeClipboardThumbnail(_ image: CGImage) -> Data? {
        PortalFilePreview.jpeg(of: image, pixelLimit: clipboardThumbnailPixels, byteLimit: clipboardThumbnailBytes)
    }

    nonisolated private static func imageClipboardBitmap(_ data: Data, pixelLimit: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData,
                                                       [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixelLimit
        ] as CFDictionary)
    }

    nonisolated private static func pdfClipboardBitmap(_ data: Data, pixelLimit: Int) -> CGImage? {
        guard data.count <= clipboardRawLimit, let provider = CGDataProvider(data: data as CFData) else { return nil }
        return PortalFilePreview.pdfThumbnail(CGPDFDocument(provider), pixelLimit: pixelLimit)
    }

    private static func pdfClipboardThumbnail(_ data: Data) -> Data? {
        pdfClipboardBitmap(data, pixelLimit: clipboardThumbnailPixels).flatMap(encodeClipboardThumbnail)
    }

    static func makeClipboardPreview(_ contents: [[String: Data]], bitmap: CGImage? = nil) -> ClipboardPreview? {
        guard let item = contents.first else { return nil }
        if let image = clipboardMediaTypes.first(where: { $0.conforms(to: .image) && item[$0.identifier] != nil }),
           let data = item[image.identifier] {
            let thumbnail = bitmap ?? imageClipboardBitmap(data, pixelLimit: clipboardThumbnailPixels)
            let artwork = thumbnail.flatMap {
                PortalFilePreview.artwork(of: $0, pixelLimit: clipboardThumbnailPixels, byteLimit: clipboardThumbnailBytes)
            }
            return ClipboardPreview(kind: .image, image: artwork)
        }
        if let pdf = item[UTType.pdf.identifier] {
            let thumbnail = bitmap ?? pdfClipboardBitmap(pdf, pixelLimit: clipboardThumbnailPixels)
            return ClipboardPreview(kind: .document, image: thumbnail.flatMap(encodeClipboardThumbnail))
        }
        let plainText = [UTType.utf8PlainText, .plainText].lazy.compactMap { type in
            item[type.identifier].flatMap { String(data: $0, encoding: .utf8) }
        }.first
        let explicitURL = item[UTType.url.identifier].flatMap { String(data: $0, encoding: .utf8) }
        if let preview = clipboardTextPreview(plainText, explicitURL: explicitURL) { return preview }
        guard let type = clipboardSupportedTypes.first(where: { item[$0.identifier] != nil }) else { return nil }
        return ClipboardPreview(kind: clipboardKind(for: type))
    }

    private static func isSupportedClipboard(_ contents: [[String: Data]]) -> Bool {
        (1...32).contains(contents.count)
            && contents.allSatisfy { !$0.isEmpty && $0.keys.allSatisfy(clipboardTypes.contains) }
            && contents.flatMap { $0.values }.reduce(0) { $0 + $1.count } <= clipboardRawLimit
    }

    #if os(macOS)
    private static func readClipboard(_ board: NSPasteboard = .general) -> [[String: Data]] {
        let items = board.pasteboardItems ?? []
        guard items.count <= 32 else { return [] }
        var result: [[String: Data]] = []
        var remaining = clipboardRawLimit
        for item in items {
            let fileURL = clipboardFileURL(in: item)
            if let fileURL, let file = ClipboardMediaFile(fileURL) {
                guard remaining > 0, let bytes = file.data(upTo: remaining) else { return [] }
                result.append([file.type.identifier: bytes])
                remaining -= bytes.count
                continue
            }
            var representations: [String: Data] = [:]
            for type in fileURL == nil ? clipboardTypes : clipboardMediaTypes.map(\.identifier) {
                guard let data = item.data(forType: .init(type)), !data.isEmpty else { continue }
                guard data.count <= remaining else { return [] }
                representations[type] = data
                remaining -= data.count
            }
            let plainText = UTType.utf8PlainText.identifier
            if fileURL != nil, representations.isEmpty { return [] }
            if fileURL == nil, representations[plainText] == nil,
               let text = item.string(forType: .init(UTType.utf16PlainText.identifier)) {
                let data = Data(text.utf8)
                guard data.count <= remaining else { return [] }
                representations[plainText] = data
                remaining -= data.count
            }
            if !representations.isEmpty { result.append(representations) }
        }
        return result
    }
    #endif

    private func writeReceivedClipboard(_ contents: [[String: Data]]) -> Bool {
        #if PORTAL_SHARE_EXTENSION
        return false
        #else
        guard Self.isSupportedClipboard(contents) else { return false }
        #if os(macOS)
        let items = contents.map { representations in
            let item = NSPasteboardItem()
            for (type, data) in representations { item.setData(data, forType: NSPasteboard.PasteboardType(type)) }
            return item
        }
        let clipboard = NSPasteboard.general
        let version = clipboard.prepareForNewContents(with: .currentHostOnly)
        guard clipboard.writeObjects(items) else { return false }
        let offer = Self.makeClipboardPreview(contents).map { ClipboardOffer(id: UUID(), preview: $0) }
        if clipboard.changeCount == version {
            consumedMacClipboardVersion = nil
            offeredMacClipboard = (version, nil, offer)
        }
        #else
        let items: [[String: Any]] = contents.map { representations in
            var item: [String: Any] = representations.mapValues { $0 as Any }
            for type in [UTType.utf8PlainText, .plainText] {
                if let data = representations[type.identifier], let string = String(data: data, encoding: .utf8) {
                    item[type.identifier] = string
                }
            }
            if let data = representations[UTType.url.identifier], let string = String(data: data, encoding: .utf8),
               let url = URL(string: string) { item[UTType.url.identifier] = url }
            return item
        }
        let pasteboard = UIPasteboard.general
        pasteboard.setItems(items, options: [.localOnly: true])
        rememberPhoneClipboard(contents, pasteboardChangeCount: pasteboard.changeCount)
        #endif
        return true
        #endif
    }

    func sendPhoto(at url: URL, named name: String, final: Bool = true, previewID: UUID? = nil) async throws -> TimeInterval? {
        guard role == .phone, status == .connected else { throw FileTransferError.disconnected }
        guard !sharingOnly, !shareSession, supportsPhotoTransfer else { throw FileTransferError.updateMac }
        return try await sendFile(at: url, named: name, allowEmpty: false, final: final, itemID: previewID)
    }

    func sendMacFile(at url: URL, named name: String? = nil, final: Bool = true, previewID: UUID? = nil,
                     onSaved: ((TimeInterval?) -> Void)? = nil,
                     onReadyToSend: (() async throws -> Void)? = nil) async throws -> TimeInterval? {
        guard role == .mac, status == .connected else { throw FileTransferError.disconnected }
        guard supportsMacFileTransfer else { throw FileTransferError.updatePhone }
        return try await sendFile(at: url, named: name ?? url.lastPathComponent, allowEmpty: true,
                                  final: final, itemID: previewID, onReadyToSend: onReadyToSend, onSaved: onSaved)
    }

    func sendPhoneFile(at url: URL, named name: String? = nil, final: Bool = true, previewID: UUID? = nil,
                       onChunkProcessed: ((Int) -> Void)? = nil) async throws -> TimeInterval? {
        guard role == .phone, status == .connected else { throw FileTransferError.disconnected }
        guard supportsBatches else { throw FileTransferError.updateMac }
        return try await sendFile(at: url, named: name ?? url.lastPathComponent, allowEmpty: true,
                                  final: final, itemID: previewID, onChunkProcessed: onChunkProcessed)
    }

    private var canReceiveFiles: Bool { role == .mac || (!shareSession && supportsMacFileTransfer) }

    private func sendFile(at url: URL, named name: String, allowEmpty: Bool, final: Bool, itemID: UUID? = nil,
                          onReadyToSend: (() async throws -> Void)? = nil,
                          onChunkProcessed: ((Int) -> Void)? = nil,
                          onSaved: ((TimeInterval?) -> Void)? = nil) async throws -> TimeInterval? {
        try Task.checkCancellation()
        guard hasInteractivePhotoAccess, let connection else { throw FileTransferError.disconnected }
        guard outgoingFile == nil, outgoingReservation == nil else { throw FileTransferError.busy }
        let reservation = UUID()
        outgoingReservation = reservation
        sendingBatch = true
        updateTransferActivity()
        var sent = false
        defer {
            if outgoingReservation == reservation {
                outgoingReservation = nil
                if final || !sent {
                    sendingBatch = false
                    updateTransferActivity()
                }
                if !sent { abortOutgoingBatch() }
            }
        }
        let reader = OutgoingFileReader()
        let size = try await reader.open(url, allowEmpty: allowEmpty)
        defer { Task { await reader.close() } }
        try Task.checkCancellation()
        try await onReadyToSend?()
        try Task.checkCancellation()
        guard hasInteractivePhotoAccess, self.connection === connection else { throw FileTransferError.disconnected }
        guard outgoingFile == nil else { throw FileTransferError.busy }
        let preview = localFilePreview.flatMap { $0.releasedAt == nil ? nil : $0 }
        let header = try JSONEncoder().encode(FileHeader(name: name, size: size, previewID: preview?.id,
                                                        final: supportsFilePreview ? final : nil,
                                                        itemID: supportsBatches ? itemID : nil))
        guard header.count <= FileMessage.maxHeaderSize else { throw FileTransferError.readFailed }
        let confirmation = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { (receipt: CheckedContinuation<TimeInterval?, Error>) in
                outgoingFile = OutgoingFile(reader: reader, size: size, time: now, receipt: receipt,
                                            onChunkProcessed: onChunkProcessed, onSaved: onSaved)
                var message = Data([FileMessage.start.rawValue, UInt8(header.count >> 8), UInt8(header.count & 0xff)])
                message.append(header)
                send(message, on: connection)
                sendNextFileChunk(on: connection)
            }
        } onCancel: {
            Task { @MainActor [weak self, weak connection] in
                guard let self, let connection, self.connection === connection, self.outgoingFile?.reader === reader else { return }
                self.disconnect()
            }
        }
        sent = true
        sentPartialBatch = !final && supportsFilePreview
        return confirmation
    }

    func abortOutgoingBatch() {
        guard sentPartialBatch else { return }
        sentPartialBatch = false
        sendingBatch = false
        updateTransferActivity()
        guard let connection else { return }
        if supportsBatches {
            send(Data([FileMessage.cancelBatch.rawValue]), on: connection)
        } else if localFilePreview == nil {
            disconnect()
        }
    }

    private func interruptIncomingBatch() {
        guard receivingBatch else { return }
        receivingBatch = false
        nextBatchFileBy = nil
        updateTransferActivity()
        incomingRoute = nil
        remoteFilePreview = nil
        publishArrivals(at: now)
        receptionEvents.send(.interrupted)
    }

    private func sendNextFileChunk(on connection: NWConnection) {
        guard let transfer = outgoingFile, transfer.remaining > 0 else { return }
        let count = min(transfer.remaining, FileMessage.chunkSize)
        Task { [weak self, weak connection] in
            let bytes = try? await transfer.reader.read(count)
            guard let self, let connection, self.connection === connection, self.outgoingFile === transfer else { return }
            guard self.allowsInteractiveTransfer else { self.disconnect(); return }
            guard let bytes, bytes.count == count else {
                self.outgoingFile = nil
                transfer.receipt.resume(throwing: FileTransferError.readFailed)
                self.disconnect()
                return
            }
            self.sendFileChunk(bytes, of: transfer, on: connection)
        }
    }

    private func sendFileChunk(_ bytes: Data, of transfer: OutgoingFile, on connection: NWConnection) {
        let count = bytes.count
        var message = Data([FileMessage.chunk.rawValue])
        message.append(bytes)
        transfer.remaining -= count
        connection.send(content: message, completion: .contentProcessed { [weak self, weak connection, weak transfer] error in
            MainActor.assumeIsolated {
                guard let self, let connection, let transfer, self.connection === connection,
                      self.outgoingFile === transfer else { return }
                if error != nil {
                    self.disconnect()
                } else {
                    transfer.lastProgress = self.now
                    transfer.onChunkProcessed?(count)
                    self.sendNextFileChunk(on: connection)
                }
            }
        })
    }

    private func receiveFileHeader(on connection: NWConnection, key: PairingKey) {
        receive(on: connection, count: 2) { [weak self, weak connection] length in
            guard let self, let connection else { return }
            let count = Int(length[length.startIndex]) * 256 + Int(length[length.startIndex + 1])
            guard (1...FileMessage.maxHeaderSize).contains(count) else { self.disconnect(); return }
            self.receive(on: connection, count: count) { [weak self, weak connection] data in
                guard let self, let connection else { return }
                let minimumSize = self.supportsMacFileTransfer || self.shareSession ? 0 : 1
                guard let header = try? JSONDecoder().decode(FileHeader.self, from: data), header.size >= minimumSize else {
                    self.disconnect()
                    return
                }
                let first = !self.receivingBatch
                self.nextBatchFileBy = nil
                let file = IncomingFile(header: header, role: self.role)
                self.receivingBatch = true
                self.incomingFile = file
                let preview = self.preview(for: file)
                if first, self.role == .phone {
                    let items = preview?.items ?? []
                    let media = items.isEmpty ? PortalFilePreview.photosMediaType(named: file.filename) != nil
                        : PortalFilePreview.targetsPhotos(items, photosOnly: nil)
                    self.selectIncomingRoute(media ? .photos : .files)
                }
                self.receptionEvents.send(.started(at: preview?.releasedAt))
                if file.remaining == 0 { self.finishReceiving(file, on: connection) }
                self.receiveMessage(on: connection, key: key)
            }
        }
    }

    private func receiveFileChunk(on connection: NWConnection, key: PairingKey) {
        guard let file = incomingFile, file.remaining > 0 else { disconnect(); return }
        let count = min(file.remaining, FileMessage.chunkSize)
        receive(on: connection, count: count) { [weak self, weak connection] data in
            guard let self, let connection, let file = self.incomingFile else { return }
            file.append(data)
            if file.remaining == 0 { self.finishReceiving(file, on: connection) }
            self.receiveMessage(on: connection, key: key)
        }
    }

    private func finishReceiving(_ file: IncomingFile, on connection: NWConnection) {
        guard let stagedURL = file.finishWriting() else {
            acknowledge(.interrupted, on: connection)
            return
        }
        #if os(iOS) && !PORTAL_SHARE_EXTENSION
        if role == .phone {
            incomingSave = Task { [weak self, weak connection] in
                guard let self, let connection, self.connection === connection, self.incomingFile === file,
                      !Task.isCancelled else { return }
                let outcome: FileReception
                var fallbackNotice: (name: String, permissionDenied: Bool)?
                do {
                    if self.receivesTrustedFilesOnly || !self.hasInteractivePhotoAccess {
                        outcome = await file.publishToPhoneLibrary()
                    } else if let assetID = try await PortalPhotos.importMediaIfNeeded(at: stagedURL, named: file.filename) {
                        outcome = .saved(name: file.filename, to: .photos, assetID: assetID)
                    } else {
                        outcome = await file.publishToPhoneLibrary()
                    }
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    let denied = (error as? PortalPhotos.ImportError) == .permissionDenied
                    let type = PortalFilePreview.photosMediaType(named: file.filename)
                    if !self.hasInteractivePhotoAccess || PortalFilePreview.isVideo(type) {
                        outcome = await file.publishToPhoneLibrary()
                        if case let .saved(name, _, _, _, _) = outcome { fallbackNotice = (name, denied) }
                    } else {
                        outcome = .photoSaveFailed(name: file.filename, permissionDenied: denied)
                    }
                }
                guard self.connection === connection, self.incomingFile === file, !Task.isCancelled else { return }
                self.incomingSave = nil
                self.acknowledge(outcome, on: connection)
                if let fallbackNotice { self.photoFallbackNotices.send(fallbackNotice) }
            }
            return
        }
        #endif
        acknowledge(file.publish(), on: connection)
    }

    private func preview(for file: IncomingFile) -> PortalFilePreview? {
        guard let preview = remoteFilePreview, preview.id == file.previewID, preview.releasedAt != nil else { return nil }
        return preview
    }

    private func acknowledge(_ outcome: FileReception, on connection: NWConnection) {
        let file = incomingFile
        incomingFile = nil
        guard case let .saved(name, destination, assetID, _, _) = outcome else {
            receivingBatch = false
            nextBatchFileBy = nil
            updateTransferActivity()
            send(Data([FileMessage.rejected.rawValue]), on: connection)
            incomingRoute = nil
            remoteFilePreview = nil
            publishArrivals(at: now)
            receptionEvents.send(outcome)
            return
        }
        let final = file?.isFinal ?? true
        receivingBatch = !final
        nextBatchFileBy = final ? nil : now + 30
        updateTransferActivity()
        let preview = file.flatMap { preview(for: $0) }
        let streamsArrivals = role == .phone && supportsBatches
        let syncedStart: TimeInterval? = supportsFilePreview && (final || streamsArrivals)
            ? max(now + 0.12, (preview?.releasedAt ?? now) + 0.20) : nil
        var acknowledgment = Data([FileMessage.saved.rawValue])
        if supportsFilePreview {
            let sharedTime = syncedStart.map { $0 + clockOffset } ?? 0
            var bits = sharedTime.bitPattern.bigEndian
            withUnsafeBytes(of: &bits) { acknowledgment.append(contentsOf: $0) }
        }
        send(acknowledgment, on: connection)
        receptionEvents.send(.saved(name: name, to: destination, assetID: assetID, confirmationAt: syncedStart, final: final))
        let index = preview?.items.firstIndex { $0.id == file?.itemID } ?? savedPreviews.count
        let item = preview?.items.indices.contains(index) == true ? preview?.items[index] : nil
        var card = preview ?? PortalFilePreview(id: UUID(), pose: .init(y: 0.5, fraction: 0.5, width: 136, aspect: 1), releasedAt: now)
        if item != nil || index > 0 || streamsArrivals {
            card = PortalFilePreview(id: item?.id ?? UUID(), pose: card.pose,
                                     image: item?.image ?? (index == 0 ? card.image : nil), releasedAt: card.releasedAt)
        }
        if role == .phone {
            card.items = [.init(id: card.id, name: name, isPhoto: destination == .photos)]
            if card.image == nil, let dragID = file?.previewID, let itemID = item?.id {
                remotePreview.expectImage(for: itemID, in: dragID)
            }
        }
        savedPreviews.append(SavedPreview(preview: card, destination: destination, assetID: assetID,
                                          fileURL: file?.savedURL, stackIndex: index))
        if final || streamsArrivals {
            publishArrivals(at: syncedStart ?? now)
        }
        if final {
            incomingRoute = nil
            remoteFilePreview = nil
        } else if streamsArrivals, var preview, let item {
            preview.items.removeAll { $0.id == item.id }
            // Retain the release and route even when this was the last visible stack card.
            if preview.items.isEmpty { emptyIncomingStack = preview.id }
            remoteFilePreview = preview
        }
    }

    private func publishArrivals(at time: TimeInterval) {
        guard !savedPreviews.isEmpty else { return }
        let batch = savedPreviews.map {
            PreviewArrival(preview: $0.preview, destination: $0.destination, assetID: $0.assetID,
                           fileURL: $0.fileURL, stackIndex: $0.stackIndex, startsAt: time, edge: phonePeer ? .right : .left)
        }
        savedPreviews.removeAll()
        batches.send(batch)
    }

    private func disconnect() {
        let previous = connection
        connection = nil
        pairingHandoff = nil
        previous?.cancel()
        receivedPull = nil
        incomingRoute = nil
        shareSession = false
        supportsPeerDisplayName = false
        supportsWebPushSetup = false
        supportsTwoWayTrial = false
        resetTrialMotion()
        incomingTrialID = nil
        updateTrialPull(phoneTrial?.stage == .onMac ? Self.trialIdlePull : nil)
        supportsShareRoute = false
        lastAdvertisedSharePort = nil
        shareDestinationName = nil
        supportsPortalPull = false
        supportsBatches = false
        supportsClipboardShortcuts = false
        supportsClipboardDrag = false
        usesRetainedClipboardOffers = false
        phoneDragSample = nil
        clipboardDrag = nil
        macClipboardOffer = nil
        supportsFilePreview = false
        remotePreview.begin(nil)
        supportsHighResolutionPreview = false
        clearFilePreview()
        remoteFilePreview = nil
        publishArrivals(at: now)
        if clipboardRequest != nil {
            finishLostClipboardReceipt()
        } else if let pendingClipboard, pendingClipboard.peer != pairedTransferQueueID {
            finishClipboard(success: false, message: "Pair with your Mac first.")
        }
        clockOffset = 0
        clockRTT = .infinity
        lastClockProbe = -.infinity
        supportsPhotoTransfer = false
        supportsMacFileTransfer = false
        outgoingFile?.receipt.resume(throwing: FileTransferError.disconnected)
        outgoingFile = nil
        #if os(iOS) && !PORTAL_SHARE_EXTENSION
        incomingSave?.cancel()
        incomingSave = nil
        #endif
        let interrupted = incomingFile != nil || receivingBatch
        receivingBatch = false
        nextBatchFileBy = nil
        sendingBatch = false
        sentPartialBatch = false
        preparingLocalTransfer = false
        outgoingReservation = nil
        incomingFile = nil
        updateTransferActivity()
        if interrupted { receptionEvents.send(.interrupted) }
        pendingSnapshot?.cancel()
        pendingSnapshot = nil
        presentRemoteDrag()
        if status == .connected { status = .disconnected }
        retryAfter = now + 1
    }

    private func stopTransport() {
        disconnect()
        let previousBrowser = browser
        browser = nil
        let previousListener = listener
        listener = nil
        previousListener?.cancel()
        previousBrowser?.cancel()
        endpoints = []
        phonePeerEndpoints = [:]
        phonePeerEndpointOffset = 0
        lastPairingEndpoint = nil
        directPairingEndpoint = nil
        nextLegacyShareAttempt = 0
        retryAfter = 0
    }

    private var keychainQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "\(Bundle.main.bundleIdentifier ?? "local.portal-edge.test").pairing",
         kSecAttrAccount as String: phonePeer ? "phone-peer" : role.rawValue]
    }

    #if os(iOS)
    private var shareKeychainQuery: [String: Any]? {
        guard !phonePeer, let group = Bundle.main.object(forInfoDictionaryKey: "PortalShareAccessGroup") as? String,
              group.hasSuffix(".transfer"), !group.contains("$(") else { return nil }
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "local.portal-edge.ios.share-pairing",
                kSecAttrAccount as String: Role.phone.rawValue,
                kSecAttrAccessGroup as String: group]
    }

    private var shareRouteKeychainQuery: [String: Any]? {
        guard var query = shareKeychainQuery else { return nil }
        query[kSecAttrService as String] = "local.portal-edge.ios.share-route"
        return query
    }

    #if !PORTAL_SHARE_EXTENSION
    private func copyPairingToShareKeychain(_ key: PairingKey) {
        guard let query = shareKeychainQuery, readKey(matching: query)?.code != key.code else { return }
        _ = storeKey(key, matching: query, addAttributes: [
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ])
    }
    #endif
    #endif

    private func readKey() -> PairingKey? {
        if sharingOnly {
            #if os(iOS)
            return shareKeychainQuery.flatMap { readKey(matching: $0) }
            #else
            return nil
            #endif
        }
        return readKey(matching: keychainQuery)
    }

    private func readKey(matching attributes: [String: Any]) -> PairingKey? {
        guard let data = readKeychainData(matching: attributes) else { return nil }
        return PairingKey(saved: String(decoding: data, as: UTF8.self))
    }

    private func readKeychainData(matching attributes: [String: Any]) -> Data? {
        var query = attributes
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    private func readShareRoute(for key: PairingKey) -> ShareRoute? {
        #if os(iOS)
        guard let query = shareRouteKeychainQuery, let data = readKeychainData(matching: query),
              let route = try? JSONDecoder().decode(ShareRoute.self, from: data),
              route.peer == key.serviceName, route.isCurrent else { return nil }
        return route
        #else
        return nil
        #endif
    }

    private func cacheShareRoute(port: UInt16, from connection: NWConnection, for key: PairingKey) {
        #if os(iOS) && !PORTAL_SHARE_EXTENSION
        guard let query = shareRouteKeychainQuery else { return }
        // Use the address of the Mac that authenticated this connection.
        let endpoints = [connection.currentPath?.remoteEndpoint, connection.endpoint]
        for case let .hostPort(host, _)? in endpoints {
            guard ShareRoute.isNumeric(host) else { continue }
            let route = ShareRoute(peer: key.serviceName, host: String(describing: host), port: port, updatedAt: .now)
            guard let data = try? JSONEncoder().encode(route) else { return }
            if storeKeychainData(data, matching: query, addAttributes: [
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            ]) {
                Self.shareLog.notice("Updated cached Share route from the authenticated Mac")
            } else {
                Self.shareLog.error("Could not update cached Share route")
            }
            return
        }
        Self.shareLog.error("Authenticated Mac address could not be cached")
        #endif
    }

    private func deleteKey(matching query: [String: Any]) -> Bool {
        let result = SecItemDelete(query as CFDictionary)
        let deleted = result == errSecSuccess || result == errSecItemNotFound
        if phonePeer, !deleted {
            Self.phonePairingLog.error("Pairing Keychain delete failed (OSStatus \(result, privacy: .public))")
        }
        return deleted
    }

    private func storeKey(_ key: PairingKey, matching query: [String: Any], addAttributes: [String: Any] = [:]) -> Bool {
        storeKeychainData(Data(key.code.utf8), matching: query, addAttributes: addAttributes)
    }

    private func storeKeychainData(_ data: Data, matching query: [String: Any], addAttributes: [String: Any] = [:]) -> Bool {
        let value: [String: Any] = [kSecValueData as String: data]
        var creation = query
        creation.merge(addAttributes) { _, new in new }
        creation.merge(value) { _, new in new }
        let result = SecItemAdd(creation as CFDictionary, nil)
        if result == errSecDuplicateItem {
            let update = SecItemUpdate(query as CFDictionary, value as CFDictionary)
            if phonePeer, update != errSecSuccess {
                Self.phonePairingLog.error("Pairing Keychain update failed (OSStatus \(update, privacy: .public))")
            }
            return update == errSecSuccess
        }
        if phonePeer, result != errSecSuccess {
            Self.phonePairingLog.error("Pairing Keychain add failed (OSStatus \(result, privacy: .public))")
        }
        return result == errSecSuccess
    }

    private func savePairingIfNeeded(_ key: PairingKey) -> Bool {
        if pairedKey != nil { return true }
        guard !sharingOnly, storeKey(key, matching: keychainQuery) else {
            clearPendingPairing(issue: "Couldn’t save pairing in Keychain.")
            return false
        }
        if (phonePeer && !phonePairingRequiresConfirmation)
            || (role == .phone && macCubePairingKey?.code == key.code && macCubeAcceptedByPhone) {
            _ = deleteKey(matching: revocationQuery(for: key))
        }
        pairedKey = key
        completingPairing = true
        maintainRevocations()
        updateShareReceiver()
        #if os(iOS) && !PORTAL_SHARE_EXTENSION
        copyPairingToShareKeychain(key)
        #endif
        pin = nil
        offeredKey = nil
        pairingDeadline = nil
        return true
    }
}

private struct ShareRoute: Codable {
    let peer: String
    let host: String
    let port: UInt16
    let updatedAt: Date

    var isCurrent: Bool {
        let age = Date.now.timeIntervalSince(updatedAt)
        return age >= 0 && age < 14 * 24 * 60 * 60
    }

    var endpoint: NWEndpoint? {
        let host = NWEndpoint.Host(self.host)
        guard Self.isNumeric(host), port != 0, let port = NWEndpoint.Port(rawValue: port) else { return nil }
        return .hostPort(host: host, port: port)
    }

    static func isNumeric(_ host: NWEndpoint.Host) -> Bool {
        switch host {
        case .ipv4, .ipv6: true
        default: false
        }
    }
}

private enum FileMessage: UInt8 {
    case snapshot, start, chunk, saved, rejected, preview, clipboard, cancelBatch, shareDestination, sharePort, trial
    case peerDisplayName, webPushSetup

    static let batchProtocolName = "portal-edge-file-v5"
    static let clipboardDragProtocolName = "portal-edge-file-v6"
    static let clipboardShortcutProtocolName = "portal-edge-file-v7"
    static let shareRouteProtocolName = "portal-edge-file-v8"
    static let trialProtocolName = "portal-edge-file-v9"
    static let deviceNameProtocolName = "portal-edge-file-v10"
    static let webPushProtocolName = "portal-edge-file-v11"
    static let shareProtocolName = "portal-edge-share-v1"

    static let highResolutionPreviewProtocolName = "portal-edge-file-v4"
    static let previewProtocolName = "portal-edge-file-v3"
    static let maxPreviewSize = PortalFilePreview.imageLimit * 2
    static let maxClipboardSize = 7 * 1024 * 1024
    static let maxDeviceNameSize = 256
    static let maxTrialSize = 256
    static let maxWebPushSetupSize = 8_192

    static func framed(_ type: Self, payload: Data) -> Data {
        let count = payload.count
        var frame = Data([type.rawValue, UInt8(count >> 16), UInt8((count >> 8) & 0xff), UInt8(count & 0xff)])
        frame.append(payload)
        return frame
    }

    static let protocolName = "portal-edge-file-v2"
    static let photoProtocolName = "portal-edge-photo-v1"
    static let maxHeaderSize = 4096
    static let chunkSize = 64 * 1024
}

enum FileTransferError: LocalizedError {
    case disconnected, updateMac, updatePhone, busy, readFailed, saveFailed

    var errorDescription: String? {
        switch self {
        case .disconnected: "Connect both devices and try again."
        case .updateMac: "Update Portal on your Mac to send files."
        case .updatePhone: "Update Portal on your iPhone to receive files."
        case .busy: "Wait for the current transfer to finish."
        case .readFailed: "Portal couldn’t read the file."
        case .saveFailed: "The receiving device couldn’t save the file."
        }
    }
}

private struct FileHeader: Codable {
    let name: String
    let size: Int
    var previewID: UUID?
    var final: Bool?
    var itemID: UUID?
}

@MainActor
private final class OutgoingFile {
    let reader: OutgoingFileReader
    let receipt: CheckedContinuation<TimeInterval?, Error>
    let onChunkProcessed: ((Int) -> Void)?
    let onSaved: ((TimeInterval?) -> Void)?
    var remaining: Int
    var lastProgress: TimeInterval

    init(reader: OutgoingFileReader, size: Int, time: TimeInterval, receipt: CheckedContinuation<TimeInterval?, Error>,
         onChunkProcessed: ((Int) -> Void)?, onSaved: ((TimeInterval?) -> Void)?) {
        self.reader = reader
        self.receipt = receipt
        self.onChunkProcessed = onChunkProcessed
        self.onSaved = onSaved
        remaining = size
        lastProgress = time
    }
}

private actor OutgoingFileReader {
    private var file: FileHandle?

    func open(_ url: URL, allowEmpty: Bool) throws -> Int {
        let metadata = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard metadata.isRegularFile == true, let size = metadata.fileSize, size >= (allowEmpty ? 0 : 1) else {
            throw FileTransferError.readFailed
        }
        file = try FileHandle(forReadingFrom: url)
        return size
    }

    func read(_ count: Int) throws -> Data? {
        try file?.read(upToCount: count)
    }

    func close() {
        try? file?.close()
        file = nil
    }
}

private final class IncomingFile {
    let filename: String
    private let directory: URL?
    private var temporaryURL: URL?
    private var file: FileHandle?
    private(set) var remaining: Int
    private(set) var savedURL: URL?

    let previewID: UUID?
    let itemID: UUID?
    let isFinal: Bool

    init(header: FileHeader, role: PortalLink.Role) {
        previewID = header.previewID
        itemID = header.itemID
        isFinal = header.final ?? true
        filename = Self.safeFilename(header.name, fallback: role == .mac ? "Photo" : "File")
        remaining = header.size
        let manager = FileManager.default
        let location: FileManager.SearchPathDirectory = role == .mac ? .downloadsDirectory : .documentDirectory
        directory = try? manager.url(for: location, in: .userDomainMask, appropriateFor: nil, create: true)
        guard let directory else { return }
        let stagingDirectory = role == .mac ? directory : manager.temporaryDirectory
        let temporaryURL = stagingDirectory.appendingPathComponent(".portal-edge-\(UUID().uuidString).part")
        guard manager.createFile(atPath: temporaryURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return }
        self.temporaryURL = temporaryURL
        file = try? FileHandle(forWritingTo: temporaryURL)
    }

    deinit {
        try? file?.close()
        if let temporaryURL { try? FileManager.default.removeItem(at: temporaryURL) }
    }

    func append(_ data: Data) {
        remaining -= data.count
        do {
            try file?.write(contentsOf: data)
        } catch {
            try? file?.close()
            file = nil
        }
    }

    func finishWriting() -> URL? {
        guard remaining == 0, let file else { return nil }
        do {
            try file.close()
            self.file = nil
            return temporaryURL
        } catch {
            return nil
        }
    }

    func publish() -> PortalLink.FileReception {
        guard let temporaryURL, let directory else { return .interrupted }
        do {
            let destination = try PortalFilePublication.publish(temporaryURL, named: filename, in: directory)
            return didPublish(to: destination)
        } catch {
            return .interrupted
        }
    }

    #if os(iOS) && !PORTAL_SHARE_EXTENSION
    func publishToPhoneLibrary() async -> PortalLink.FileReception {
        guard let temporaryURL else { return .interrupted }
        do {
            let destination = try await PortalFileLibrary.shared.publishIncoming(temporaryURL, named: filename)
            return didPublish(to: destination)
        } catch {
            return .interrupted
        }
    }
    #endif

    private func didPublish(to url: URL) -> PortalLink.FileReception {
        temporaryURL = nil
        savedURL = url
        return .saved(name: url.lastPathComponent, to: .files)
    }

    private static func safeFilename(_ name: String, fallback: String) -> String {
        let excluded = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:"))
        let cleaned = name.components(separatedBy: excluded).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        guard !cleaned.isEmpty else { return fallback }
        // Leave room for a numbered suffix on volumes with a 255-byte name limit.
        var end = cleaned.startIndex
        var bytes = 0
        while end < cleaned.endIndex {
            bytes += cleaned[end].utf8.count
            guard bytes <= 230 else { break }
            cleaned.formIndex(after: &end)
        }
        return end == cleaned.startIndex ? fallback : String(cleaned[..<end])
    }
}

private struct PairingKey {
    static let newKeyLength = 32
    static let revocationProtocol = "portal-edge-forget-v1"
    static let pinServicePrefix = "portal-edge-pair-"
    let code: String
    let serviceName: String
    let isPIN: Bool
    var legacyShareServiceName: String { "portal-share-" + serviceName.dropFirst("portal-edge-".count) }
    var macShareServiceName: String { "portal-share-mac-" + serviceName.dropFirst("portal-edge-".count) }

    init?(saved code: String) {
        let length = code.utf8.count
        guard (length == 24 || length == Self.newKeyLength),
              code.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        self.code = code
        isPIN = false
        let identifier = SHA256.hash(data: Data("portal-edge-discovery-v1:\(code)".utf8))
        serviceName = "portal-edge-" + identifier.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    init(pin: String) {
        code = pin
        isPIN = true
        serviceName = Self.pinServicePrefix + UUID().uuidString.lowercased()
    }

    static func random() -> Self {
        let code = (0..<(newKeyLength / 2)).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
        return Self(saved: code)!
    }

    var cipherSuite: tls_ciphersuite_t {
        let value = isPIN ? TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256 : TLS_PSK_WITH_AES_128_GCM_SHA256
        return tls_ciphersuite_t(rawValue: UInt16(value))!
    }

    func parameters(sharing: Bool = false, revoking: Bool = false, phonePeer: Bool = false) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        let identity = isPIN ? "portal-edge-pair-v1" : "portal-edge-v1"
        let context = isPIN ? "portal-edge-pair-tls-v1" : "portal-edge-tls-v1"
        let secret = Data(SHA256.hash(data: Data("\(context):\(code)".utf8)))
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        // The PSK cipher authenticates both endpoints without certificates.
        sec_protocol_options_set_peer_authentication_required(options, false)
        sec_protocol_options_append_tls_ciphersuite(options, cipherSuite)
        if revoking {
            sec_protocol_options_add_tls_application_protocol(options, Self.revocationProtocol)
        } else if sharing {
            sec_protocol_options_add_tls_application_protocol(options, FileMessage.shareProtocolName)
        } else if !isPIN {
            if !phonePeer { sec_protocol_options_add_tls_application_protocol(options, FileMessage.webPushProtocolName) }
            sec_protocol_options_add_tls_application_protocol(options, FileMessage.deviceNameProtocolName)
            sec_protocol_options_add_tls_application_protocol(options, FileMessage.trialProtocolName)
            sec_protocol_options_add_tls_application_protocol(options, FileMessage.shareRouteProtocolName)
            sec_protocol_options_add_tls_application_protocol(options, FileMessage.clipboardShortcutProtocolName)
            sec_protocol_options_add_tls_application_protocol(options, FileMessage.clipboardDragProtocolName)
            sec_protocol_options_add_tls_application_protocol(options, FileMessage.batchProtocolName)
            sec_protocol_options_add_tls_application_protocol(options, FileMessage.highResolutionPreviewProtocolName)
            sec_protocol_options_add_tls_application_protocol(options, FileMessage.previewProtocolName)
            sec_protocol_options_add_tls_application_protocol(options, FileMessage.protocolName)
            sec_protocol_options_add_tls_application_protocol(options, FileMessage.photoProtocolName)
            sec_protocol_options_add_tls_application_protocol(options, PortalSnapshot.protocolName)
        }
        sec_protocol_options_add_pre_shared_key(options, secret.withUnsafeBytes { DispatchData(bytes: $0) } as dispatch_data_t,
                                                Data(identity.utf8).withUnsafeBytes { DispatchData(bytes: $0) } as dispatch_data_t)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        if phonePeer { parameters.includePeerToPeer = PhonePeerDiscovery.usesPeerToPeerWiFi }
        return parameters
    }
}

private enum PortalSnapshot {
    static let protocolName = "portal-edge-pull-v1"
    private static let maxLevel = 254

    // Preserve the old bytes for closed and fully open. Byte 2 is held at zero pull.
    static func encode(_ pull: Double?) -> UInt8 {
        guard let pull, pull.isFinite else { return 0 }
        let level = Int((min(1, max(0, pull)) * Double(maxLevel)).rounded())
        return level == maxLevel ? 1 : UInt8(level + 2)
    }

    static func decode(_ byte: UInt8) -> Double? {
        switch byte {
        case 0: nil
        case 1: 1
        default: Double(byte - 2) / Double(maxLevel)
        }
    }

    static func negotiatedProtocol(in metadata: sec_protocol_metadata_t) -> String? {
        if #available(macOS 15.5, iOS 18.5, *) {
            guard let protocolValue = sec_protocol_metadata_copy_negotiated_protocol(metadata) else { return nil }
            defer { free(UnsafeMutableRawPointer(mutating: protocolValue)) }
            return String(cString: protocolValue)
        } else {
            return sec_protocol_metadata_get_negotiated_protocol(metadata).map { String(cString: $0) }
        }
    }
}

enum PhonePeerDiscovery {
    static var usesPeerToPeerWiFi: Bool {
        #if os(iOS) && !targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }

    static func tcpParameters() -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = usesPeerToPeerWiFi
        return parameters
    }

    static func endpoint(for connection: NWConnection, port: NWEndpoint.Port) -> NWEndpoint? {
        for case let .hostPort(host, _)? in [connection.currentPath?.remoteEndpoint, connection.endpoint] {
            switch host {
            case .ipv4, .ipv6: return .hostPort(host: host, port: port)
            default: continue
            }
        }
        return nil
    }

    static func routedEndpoints(for result: NWBrowser.Result) -> [NWEndpoint] {
        let preferred = endpoint(for: result)
        guard case let .service(name, type, domain, _) = result.endpoint else { return [preferred] }

        let interfaces = result.interfaces.filter {
            usesPeerToPeerWiFi || $0.type == .wifi || $0.type == .wiredEthernet
        }.sorted { $0.name < $1.name }
        let scoped = interfaces.map { NWEndpoint.service(name: name, type: type, domain: domain, interface: $0) }
        let hinted = if case let .bonjour(record) = result.metadata { hintedRoutes(in: record) } else { [] as [NWEndpoint] }
        return orderedRoutes([preferred] + hinted + scoped + [result.endpoint])
    }

    static func orderedRoutes(_ endpoints: [NWEndpoint]) -> [NWEndpoint] {
        var seen: Set<NWEndpoint> = []
        return endpoints.filter { seen.insert($0).inserted }.sorted { routePriority($0) < routePriority($1) }
    }

    private static func routePriority(_ endpoint: NWEndpoint) -> Int {
        switch endpoint {
        case .hostPort(.ipv6(.loopback), _): 0
        case .hostPort: 1
        case .service(_, _, _, .some): 2
        default: 3
        }
    }

    private static func hintedRoutes(in record: NWTXTRecord) -> [NWEndpoint] {
        guard case let .string(value)? = record.getEntry(for: "lan4"),
              case let .string(portValue)? = record.getEntry(for: "port"),
              let number = UInt16(portValue), number != 0, let port = NWEndpoint.Port(rawValue: number) else { return [] }
        return value.split(separator: ",").prefix(3).compactMap {
            guard let address = IPv4Address(String($0)), isLAN(address) else { return nil }
            // Bonjour is untrusted. The cube proof or the transport PSK still authenticates the peer.
            return .hostPort(host: .ipv4(address), port: port)
        }
    }

    private static func isLAN(_ address: IPv4Address) -> Bool {
        let bytes = address.rawValue
        return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1]))
            || (bytes[0] == 192 && bytes[1] == 168)
    }

    static func simulatorLANHint() -> String? {
        #if targetEnvironment(simulator)
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let interfaces else { return nil }
        defer { freeifaddrs(interfaces) }

        var candidates: [String: String] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = interfaces
        while let item = cursor {
            cursor = item.pointee.ifa_next
            let interface = item.pointee
            let name = String(cString: interface.ifa_name)
            guard name.hasPrefix("en"), interface.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING),
                  let address = interface.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let bytes = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                withUnsafeBytes(of: $0.pointee.sin_addr) { Data($0) }
            }
            guard let ipv4 = IPv4Address(bytes), isLAN(ipv4) else { continue }
            candidates[name] = String(describing: ipv4)
        }
        var seen: Set<String> = []
        let addresses = candidates.sorted { $0.key < $1.key }.map(\.value).filter { seen.insert($0).inserted }
        return addresses.isEmpty ? nil : addresses.prefix(3).joined(separator: ",")
        #else
        return nil
        #endif
    }

    static func endpoint(for result: NWBrowser.Result) -> NWEndpoint {
        #if targetEnvironment(simulator)
        // Simulator services on this Mac can show up on both Wi-Fi and loopback.
        // Connect to the local listening socket without re-resolving the service on Wi-Fi.
        if result.interfaces.contains(where: { $0.type == .loopback }),
           case let .bonjour(record) = result.metadata,
           case let .string(value)? = record.getEntry(for: "port"),
           let number = UInt16(value), let port = NWEndpoint.Port(rawValue: number) {
            return .hostPort(host: "::1", port: port)
        }
        #endif
        return result.endpoint
    }
}

private extension NWEndpoint {
    var serviceName: String? {
        guard case let .service(name, _, _, _) = self else { return nil }
        return name
    }
}

extension PortalLink {
    func setMacCubeDiscoveryActive(_ active: Bool) {
        guard !sharingOnly, !phonePeer, macCubeDiscoveryActive != active else { return }
        macCubeDiscoveryActive = active
        if active {
            updateMacCubeListener()
        } else {
            cancelMacCubeTrial()
            stopMacCubeListener()
        }
    }

    var previouslySavedMacCubeAssetID: String? { completedPhoneTrial?.returnAssetID }

    func beginMacCubeDiscovery() {
        guard role == .phone, active, allowsInteractiveTransfer, macCubeDiscoveryActive, status == .unpaired,
              macCubeBrowser == nil, macCubeSession == nil else { return }
        startMacCubeBrowser()
    }

    func updateMacCubePreview(_ pull: Double?, height: CGFloat = 0.5, fraction: CGFloat = 0) {
        guard let pull else {
            guard let trial = phoneTrial, trial.isPairing, trial.stage == .ready,
                  macCubePreviewPull != nil else { return }
            macCubePreviewPull = nil
            macCubeLaunchEdge = nil
            closeMacCubeSession()
            phoneTrial = nil
            return
        }
        guard prepareMacCubeTrial() else { return }
        macCubePreviewPull = pull
        macCubeLaunchEdge = TrialEdgePose(height: Self.trialCoordinate(height), fraction: Self.trialCoordinate(fraction))
        if let session = macCubeSession {
            sendMacCubePreview(on: session)
        } else {
            connectMacCubePreviewIfPossible()
        }
    }

    func prepareMacCubeTrial() -> Bool {
        guard role == .phone, active, allowsInteractiveTransfer, macCubeDiscoveryActive,
              status == .unpaired else { return false }
        beginMacCubeDiscovery()
        if phoneTrial?.isPairing == true { return phoneTrial?.stage == .ready }
        macCubeIssue = nil
        phoneTrial = PhoneTrial(peer: "", id: UUID(), stage: .ready, cubePairing: true)
        return true
    }

    func selectMacCubeTarget(_ id: UUID) {
        guard !macCubeTargets.isEmpty, let target = macCubeCandidates[id] else { return }
        connectToMacCubeTarget(target)
    }

    func cancelMacCubeTrial() {
        guard phoneTrial?.isPairing == true && phoneTrial?.stage != .returned
                || macTrial?.isPairing == true || macCubeBrowser != nil || macCubeSession != nil else { return }
        if macCubePairingKey != nil, pairedKey == nil { clearPendingPairing() }
        resetMacCubeAttempt(keepPhoneTrial: false)
        updateMacCubeListener()
    }

    private func sendMacCubeTrial(height: CGFloat) -> Bool {
        guard role == .phone, active, macCubeDiscoveryActive, status == .unpaired,
              var trial = phoneTrial, trial.isPairing, trial.stage == .ready else { return false }
        trial.stage = .sending
        trial.launchHeight = Self.trialCoordinate(height)
        phoneTrial = trial
        macCubeIssue = nil

        macCubePreviewPull = nil
        if let previewTarget = macCubePreviewTarget,
           macCubeCandidates.count > 1 || macCubeCandidates[previewTarget] == nil {
            closeMacCubeSession()
        }
        if let session = macCubeSession {
            sendMacCubeOffer(on: session)
        } else {
            beginMacCubeDiscovery()
            if let browser = macCubeBrowser {
                let elapsed = now - (macCubeBrowserReadyAt ?? now)
                let wait: Duration = macCubeBrowserReadyAt == nil ? .seconds(10) : .seconds(max(0, 1.5 - elapsed))
                waitForMacCubeTargets(from: browser, for: wait)
            }
            expireMacCubeAttempt(after: .seconds(60))
        }
        return true
    }

    private func startMacCubeBrowser() {
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: MacCubeIdentity.serviceType, domain: "local."), using: .tcp)
        macCubeBrowser = browser
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            MainActor.assumeIsolated {
                guard let self, let browser, self.macCubeBrowser === browser else { return }
                self.macCubeCandidates = results.reduce(into: [:]) { candidates, result in
                    guard let candidate = MacCubeCandidate(result) else { return }
                    if candidates[candidate.target.id] == nil || candidate.endpoint != result.endpoint {
                        candidates[candidate.target.id] = candidate
                    }
                }
                self.connectMacCubePreviewIfPossible()
                if !self.macCubeTargets.isEmpty {
                    let targets = self.sortedMacCubeTargets
                    if targets.isEmpty {
                        self.failMacCubeAttempt(String(localized: "No nearby Macs found."))
                    } else {
                        self.macCubeTargets = targets
                    }
                }
            }
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            MainActor.assumeIsolated {
                guard let self, let browser, self.macCubeBrowser === browser else { return }
                let sending = self.phoneTrial?.stage == .sending && self.macCubeSession == nil
                if case let .failed(error) = state {
                    let message = error == .dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))
                        ? self.localNetworkIssue : String(localized: "Couldn’t look for nearby Macs.")
                    if sending { self.failMacCubeAttempt(message) }
                    else { self.stopMacCubeBrowser() }
                } else if case .waiting(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))) = state {
                    self.macCubeBrowserReadyAt = nil
                    if sending {
                        self.macCubeIssue = self.localNetworkIssue
                        self.waitForMacCubeTargets(from: browser, for: .seconds(10))
                    }
                } else if case .ready = state {
                    self.macCubeBrowserReadyAt = self.now
                    if sending {
                        self.macCubeIssue = nil
                        self.waitForMacCubeTargets(from: browser, for: .milliseconds(1500))
                    }
                }
            }
        }
        browser.start(queue: .main)
    }

    private func connectMacCubePreviewIfPossible() {
        guard macCubePreviewPull != nil, macCubeSession == nil,
              let trial = phoneTrial, trial.isPairing, trial.stage == .ready,
              macCubeCandidates.count == 1, let candidate = macCubeCandidates.values.first,
              candidate.supportsPreview,
              let session = MacCubeSession(candidate: candidate, attempt: trial.id) else { return }
        macCubePreviewTarget = candidate.target.id
        attachMacCubeSession(session)
        expireMacCubeAttempt(after: .seconds(60))
        session.start { [weak self, weak session] in
            guard let self, let session, self.macCubeSession === session else { return }
            if self.phoneTrial?.stage == .sending {
                self.sendMacCubeOffer(on: session)
            } else {
                self.sendMacCubePreview(on: session)
            }
        }
    }

    private func sendMacCubePreview(on session: MacCubeSession) {
        guard session.isReady, let pull = macCubePreviewPull,
              now - (macCubePreviewSentAt ?? 0) >= Self.snapshotInterval else { return }
        macCubePreviewSentAt = now
        session.send(.preview(pull: PortalSnapshot.encode(pull), edge: macCubeLaunchEdge))
    }

    private func sendMacCubeOffer(on session: MacCubeSession) {
        guard session.isReady, let trial = phoneTrial, trial.stage == .sending else { return }
        stopMacCubeBrowser()
        expireMacCubeAttempt(after: .seconds(8))
        session.send(.offer(height: trial.launchHeight, edge: macCubeLaunchEdge))
    }

    private func waitForMacCubeTargets(from browser: NWBrowser, for duration: Duration) {
        macCubeDiscoveryTimeout?.cancel()
        macCubeDiscoveryTimeout = Task { [weak self, weak browser] in
            do { try await Task.sleep(for: duration) } catch { return }
            guard let self, let browser, self.macCubeBrowser === browser else { return }
            let targets = self.sortedMacCubeTargets
            if targets.isEmpty {
                self.failMacCubeAttempt(self.macCubeIssue ?? String(localized: "No nearby Macs found."))
            } else if targets.count == 1, let target = targets.first, let candidate = self.macCubeCandidates[target.id] {
                self.connectToMacCubeTarget(candidate)
            } else {
                self.macCubeTargets = targets
            }
        }
    }

    private var sortedMacCubeTargets: [MacCubeTarget] {
        macCubeCandidates.values.map(\.target).sorted { lhs, rhs in
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.id.uuidString < rhs.id.uuidString : order == .orderedAscending
        }
    }

    private func connectToMacCubeTarget(_ candidate: MacCubeCandidate) {
        guard let trial = phoneTrial, trial.isPairing, trial.stage == .sending,
              let session = MacCubeSession(candidate: candidate, attempt: trial.id) else {
            failMacCubeAttempt()
            return
        }
        stopMacCubeBrowser()
        attachMacCubeSession(session)
        expireMacCubeAttempt(after: .seconds(8))
        session.start { [weak self, weak session] in
            guard let self, let session, self.macCubeSession === session else { return }
            self.sendMacCubeOffer(on: session)
        }
    }

    private func updateMacCubeListener() {
        guard role == .mac else { return }
        guard active, macCubeDiscoveryActive, status == .unpaired, pairedKey == nil,
              macCubeSession == nil else {
            stopMacCubeListener()
            return
        }
        guard macCubeListener == nil, let listener = try? NWListener(using: .tcp) else { return }
        let identity = MacCubeIdentity()
        macCubeListener = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            MainActor.assumeIsolated {
                guard let self, let listener, self.macCubeListener === listener else { return }
                switch state {
                case .ready:
                    if let port = listener.port {
                        listener.service = identity.service(port: port, name: Self.localDeviceDisplayName)
                    }
                case .failed:
                    self.stopMacCubeListener()
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            MainActor.assumeIsolated {
                guard let self, let listener, self.macCubeListener === listener, self.macCubeSession == nil,
                      self.status == .unpaired else {
                    connection.cancel()
                    return
                }
                let session = MacCubeSession(connection: connection, receiver: identity)
                self.attachMacCubeSession(session)
                self.expireMacCubeAttempt(after: .seconds(5))
                session.start()
            }
        }
        listener.start(queue: .main)
    }

    private func attachMacCubeSession(_ session: MacCubeSession) {
        macCubeSession = session
        session.onMessage = { [weak self, weak session] message, attempt in
            guard let self, let session, self.macCubeSession === session else { return }
            self.handleMacCubeMessage(message, attempt: attempt, session: session)
        }
        session.onClose = { [weak self, weak session] in
            guard let self, self.macCubeSession === session, self.macCubePairingKey == nil else { return }
            if self.role == .phone, self.phoneTrial?.stage == .ready {
                self.closeMacCubeSession()
            } else {
                self.failMacCubeAttempt()
            }
        }
    }

    private func handleMacCubeMessage(_ message: MacCubeMessage, attempt: UUID, session: MacCubeSession) {
        switch (role, message) {
        case let (.mac, .preview(pull, edge)):
            guard macTrial == nil, status == .unpaired else { return }
            expireMacCubeAttempt(after: .seconds(60))
            updateTrialPull(PortalSnapshot.decode(pull), dragging: true, edge: edge)
        case let (.mac, .offer(height, edge)):
            guard macTrial == nil, status == .unpaired else { failMacCubeAttempt(); return }
            stopMacCubeListener()
            expireMacCubeAttempt(after: .seconds(60))
            let arrivalEdge = edge ?? trialEdgePose
            updateTrialPull(nil)
            macTrial = MacTrial(id: attempt, launchHeight: height, arrivalEdgePose: arrivalEdge, isPairing: true)
            session.send(.received)
        case (.phone, .received):
            guard var trial = phoneTrial, trial.id == attempt, trial.stage == .sending else { failMacCubeAttempt(); return }
            trial.stage = .onMac
            updateTrialPull(Self.trialIdlePull)
            phoneTrial = trial
            expireMacCubeAttempt(after: .seconds(60))
        case let (.phone, .motion(pull, edge)):
            guard phoneTrial?.id == attempt, phoneTrial?.stage == .onMac, macCubePairingKey == nil else { return }
            let amount = PortalSnapshot.decode(pull) ?? 0
            let moving = amount > Self.trialIdlePull
            updateTrialPull(moving ? amount : Self.trialIdlePull, dragging: moving, edge: edge)
        case let (.phone, .returnCube(height)):
            guard var trial = phoneTrial, trial.id == attempt, trial.stage == .onMac,
                  macCubePairingKey == nil, let key = session.pairingKey else { failMacCubeAttempt(); return }
            trial.peer = key.serviceName
            trial.returnHeight = height
            trial.returnEdgePose = trialEdgePose
            phoneTrial = trial
            beginMacCubePairing(with: key)
        case let (.mac, .accepted(port)):
            guard let trial = macTrial, trial.id == attempt, trial.returnHeight != nil,
                  macCubePairingKey == nil, let key = session.pairingKey, port != 0 else { failMacCubeAttempt(); return }
            beginMacCubePairing(with: key, endpoint: session.endpoint(for: port))
        default:
            failMacCubeAttempt()
        }
    }

    private func beginMacCubePairing(with key: PairingKey, endpoint: NWEndpoint? = nil) {
        macCubePairingKey = key
        startPairing(with: key, timeout: 20)
        if let endpoint {
            directPairingEndpoint = endpoint
            maintainConnection()
        }
        expireMacCubeAttempt(after: .seconds(22))
    }

    private func acceptMacCube(on port: NWEndpoint.Port, key: PairingKey) {
        // Leave a revocation on disk until our side saves the pair. If the app exits
        // mid-handshake, its next launch can undo a key already saved by the Mac.
        guard storeKey(key, matching: revocationQuery(for: key)) else {
            failMacCubeAttempt(String(localized: "Couldn’t prepare pairing in Keychain."))
            return
        }
        macCubeAcceptedByPhone = true
        macCubeSession?.send(.accepted(port: port.rawValue))
    }

    private func flushMacCubeMotion(on session: MacCubeSession) {
        guard let sample = queuedTrialMotion, sample.id == macTrial?.id else { return }
        queuedTrialMotion = nil
        lastTrialMotion = (sample, now)
        session.send(.motion(pull: sample.pull, edge: sample.edge))
    }

    private func returnMacCubeTrial(id: UUID, height: CGFloat) -> Bool {
        guard var trial = macTrial, trial.id == id, trial.isPairing, trial.returnHeight == nil,
              let session = macCubeSession else { return false }
        let releaseHeight = Self.trialCoordinate(height)
        flushMacCubeMotion(on: session)
        resetTrialMotion()
        trial.returnHeight = releaseHeight
        macTrial = trial
        session.send(.returnCube(height: releaseHeight))
        expireMacCubeAttempt(after: .seconds(24))
        return true
    }

    private func completeMacCubePairing(_ key: PairingKey) {
        discardMacCubeTransport()
        if var trial = phoneTrial, trial.isPairing, trial.peer == key.serviceName {
            trial.stage = .returned
            updateTrialPull(nil)
            updatePhoneTrial(trial)
        }
        if macTrial?.isPairing == true { macTrial = nil }
    }

    private func expireMacCubeAttempt(after duration: Duration) {
        macCubeAttemptTimeout?.cancel()
        macCubeAttemptTimeout = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            self?.failMacCubeAttempt(String(localized: "Pairing timed out."))
        }
    }

    private func failMacCubeAttempt(_ message: String = String(localized: "Couldn’t connect. Try again.")) {
        if macCubePairingKey != nil, pairedKey == nil { clearPendingPairing() }
        resetMacCubeAttempt(keepPhoneTrial: true, issue: message)
        updateMacCubeListener()
    }

    private func resetMacCubeAttempt(keepPhoneTrial: Bool, issue: String? = nil) {
        discardMacCubeTransport()
        if let trial = phoneTrial, trial.isPairing, trial.stage != .returned {
            updateTrialPull(nil)
            phoneTrial = keepPhoneTrial ? PhoneTrial(peer: "", id: UUID(), stage: .ready, cubePairing: true) : nil
        }
        if macTrial?.isPairing == true { macTrial = nil }
        if role == .mac && needsPairing { updateTrialPull(nil) }
        resetTrialMotion()
        macCubeIssue = issue
    }

    private func discardMacCubeTransport() {
        stopMacCubeBrowser()
        closeMacCubeSession()
        macCubePairingKey = nil
        macCubeLaunchEdge = nil
        macCubePreviewPull = nil
        macCubeAcceptedByPhone = false
    }

    private func closeMacCubeSession() {
        let session = macCubeSession
        macCubeSession = nil
        session?.close()
        macCubeAttemptTimeout?.cancel()
        macCubeAttemptTimeout = nil
        macCubePreviewSentAt = nil
        macCubePreviewTarget = nil
    }

    private func stopMacCubeListener() {
        let listener = macCubeListener
        macCubeListener = nil
        listener?.cancel()
    }

    private func stopMacCubeBrowser() {
        let browser = macCubeBrowser
        macCubeBrowser = nil
        macCubeBrowserReadyAt = nil
        browser?.cancel()
        macCubeDiscoveryTimeout?.cancel()
        macCubeDiscoveryTimeout = nil
        macCubeCandidates = [:]
        macCubeTargets = []
    }
}

private struct MacCubeIdentity {
    static let serviceType = "_portal-cube._tcp"
    let id = UUID()
    let key = Curve25519.KeyAgreement.PrivateKey()

    func service(port: NWEndpoint.Port, name: String) -> NWListener.Service {
        let metadata = [
            "kind": "mac",
            "v": "1",
            "preview": "1",
            "instance": id.uuidString,
            "key": key.publicKey.rawRepresentation.base64EncodedString(),
            "name": String(name.prefix(48)),
            "port": String(port.rawValue)
        ]
        return NWListener.Service(name: id.uuidString, type: Self.serviceType, txtRecord: NWTXTRecord(metadata))
    }
}

private struct MacCubeCandidate {
    let target: PortalLink.MacCubeTarget
    let endpoint: NWEndpoint
    let key: Curve25519.KeyAgreement.PublicKey
    let supportsPreview: Bool

    init?(_ result: NWBrowser.Result) {
        guard case let .bonjour(txt) = result.metadata,
              case .string("mac")? = txt.getEntry(for: "kind"),
              case .string("1")? = txt.getEntry(for: "v"),
              case let .string(instance)? = txt.getEntry(for: "instance"),
              let id = UUID(uuidString: instance),
              case let .string(value)? = txt.getEntry(for: "key"),
              let bytes = Data(base64Encoded: value),
              let key = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: bytes),
              case let .string(name)? = txt.getEntry(for: "name"),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.utf8.count <= 192, name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        target = PortalLink.MacCubeTarget(id: id, name: name)
        endpoint = PhonePeerDiscovery.endpoint(for: result)
        supportsPreview = txt.getEntry(for: "preview") == .string("1")
        self.key = key
    }
}

private enum MacCubeMessage: Codable {
    case preview(pull: UInt8, edge: PortalLink.TrialEdgePose?)
    case offer(height: UInt8, edge: PortalLink.TrialEdgePose?)
    case received
    case motion(pull: UInt8, edge: PortalLink.TrialEdgePose?)
    case returnCube(height: UInt8)
    case accepted(port: UInt16)
}

@MainActor
private final class MacCubeSession {
    private struct Hello: Codable {
        let receiver: UUID
        let attempt: UUID
        let publicKey: Data
    }

    private struct Keys {
        let outbound: SymmetricKey
        let inbound: SymmetricKey
        let pairing: PairingKey

        init?(privateKey: Curve25519.KeyAgreement.PrivateKey, peerKey: Curve25519.KeyAgreement.PublicKey,
              hello: Hello, isSender: Bool) {
            guard let shared = try? privateKey.sharedSecretFromKeyAgreement(with: peerKey) else { return nil }
            let macPublicKey = isSender ? peerKey : privateKey.publicKey
            let context = Data(hello.receiver.uuidString.utf8) + Data(hello.attempt.uuidString.utf8)
                + hello.publicKey + macPublicKey.rawRepresentation
            func derive(_ purpose: String, bytes: Int) -> SymmetricKey {
                shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data("portal-edge-mac-cube-v1".utf8),
                                               sharedInfo: Data(purpose.utf8) + context, outputByteCount: bytes)
            }
            let fromPhone = derive("phone", bytes: 32)
            let fromMac = derive("mac", bytes: 32)
            let persistent = derive("pairing", bytes: 16)
            guard let pairing = PairingKey(saved: persistent.withUnsafeBytes({
                $0.map { String(format: "%02x", $0) }.joined()
            })) else { return nil }
            outbound = isSender ? fromPhone : fromMac
            inbound = isSender ? fromMac : fromPhone
            self.pairing = pairing
        }
    }

    private static let maxFrame = 1024
    private let connection: NWConnection
    private let receiver: MacCubeIdentity?
    private var hello: Hello?
    private var keys: Keys?
    private var sent: UInt64 = 0
    private var received: UInt64 = 0
    private var closed = false

    var onMessage: ((MacCubeMessage, UUID) -> Void)?
    var onClose: (() -> Void)?
    var pairingKey: PairingKey? { keys?.pairing }
    private(set) var isReady = false

    init(connection: NWConnection, receiver: MacCubeIdentity) {
        self.connection = connection
        self.receiver = receiver
    }

    init?(candidate: MacCubeCandidate, attempt: UUID) {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let hello = Hello(receiver: candidate.target.id, attempt: attempt, publicKey: key.publicKey.rawRepresentation)
        guard let keys = Keys(privateKey: key, peerKey: candidate.key, hello: hello, isSender: true) else { return nil }
        connection = NWConnection(to: candidate.endpoint, using: .tcp)
        receiver = nil
        self.hello = hello
        self.keys = keys
    }

    func start(onReady: (() -> Void)? = nil) {
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                switch state {
                case .ready:
                    if let hello = self.hello {
                        guard let payload = try? JSONEncoder().encode(hello) else { self.close(); return }
                        self.sendFrame(payload)
                        self.isReady = true
                        onReady?()
                        self.receiveMessage()
                    } else {
                        self.receiveHello()
                    }
                case .failed, .cancelled:
                    self.close()
                default:
                    break
                }
            }
        }
        connection.start(queue: .main)
    }

    func send(_ message: MacCubeMessage) {
        guard !closed else { return }
        guard let keys, let payload = try? JSONEncoder().encode(message),
              let box = try? ChaChaPoly.seal(payload, using: keys.outbound, authenticating: sequence(sent)) else {
            close()
            return
        }
        sent += 1
        sendFrame(box.combined)
    }

    func endpoint(for port: UInt16) -> NWEndpoint? {
        guard let port = NWEndpoint.Port(rawValue: port), port.rawValue != 0 else { return nil }
        for case let .hostPort(host, _)? in [connection.currentPath?.remoteEndpoint, connection.endpoint] {
            if ShareRoute.isNumeric(host) { return .hostPort(host: host, port: port) }
        }
        return nil
    }

    func close() {
        guard !closed else { return }
        closed = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        onMessage = nil
        let onClose = self.onClose
        self.onClose = nil
        onClose?()
    }

    private func receiveHello() {
        receiveFrame { [weak self] data in
            guard let self else { return }
            guard let receiver = self.receiver, let hello = try? JSONDecoder().decode(Hello.self, from: data),
                  hello.receiver == receiver.id,
                  let key = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: hello.publicKey),
                  let keys = Keys(privateKey: receiver.key, peerKey: key, hello: hello, isSender: false) else {
                self.close()
                return
            }
            self.hello = hello
            self.keys = keys
            self.receiveMessage()
        }
    }

    private func receiveMessage() {
        receiveFrame { [weak self] data in
            guard let self else { return }
            guard let hello = self.hello, let keys = self.keys,
                  let box = try? ChaChaPoly.SealedBox(combined: data),
                  let payload = try? ChaChaPoly.open(box, using: keys.inbound, authenticating: self.sequence(self.received)),
                  let message = try? JSONDecoder().decode(MacCubeMessage.self, from: payload) else {
                self.close()
                return
            }
            self.received += 1
            self.onMessage?(message, hello.attempt)
            if !self.closed { self.receiveMessage() }
        }
    }

    private func sequence(_ value: UInt64) -> Data {
        var value = value.bigEndian
        return withUnsafeBytes(of: &value) { Data($0) }
    }

    private func sendFrame(_ payload: Data) {
        guard (1...Self.maxFrame).contains(payload.count) else { close(); return }
        let length = Data([UInt8(payload.count >> 8), UInt8(truncatingIfNeeded: payload.count)])
        connection.send(content: length + payload, completion: .contentProcessed { [weak self] error in
            MainActor.assumeIsolated { if error != nil { self?.close() } }
        })
    }

    private func receiveFrame(_ handler: @escaping (Data) -> Void) {
        receive(count: 2) { [weak self] header in
            guard let self else { return }
            let count = header.reduce(0) { ($0 << 8) | Int($1) }
            guard (1...Self.maxFrame).contains(count) else { self.close(); return }
            self.receive(count: count, handler)
        }
    }

    private func receive(count: Int, _ handler: @escaping (Data) -> Void) {
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self] data, _, _, error in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                guard error == nil, let data, data.count == count else { self.close(); return }
                handler(data)
            }
        }
    }
}
