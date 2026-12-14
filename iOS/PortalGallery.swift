import AVKit
import Photos
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

struct PortalCapture: Identifiable {
    let id: UUID
    let image: UIImage
}

struct PortalGallery: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.portalTabActive) private var tabActive
    @Environment(\.displayScale) private var displayScale
    @EnvironmentObject private var outgoing: PhoneOutgoingTransfer
    @ObservedObject var link: PortalLink
    @StateObject private var photos = PortalPhotos()
    @State private var viewer: Viewer?
    @State private var displayedAsset: PHAsset?
    @State private var viewerOpening = false
    @State private var showsVideoPlayer = false
    @State private var showsBackdrop = false
    @StateObject private var tiles = TileLocations()
    @State private var lift: Lift?
    @State private var releasedTiles: [UUID: String] = [:]
    @State private var pairingCubeReturn: PairingCubeTileReturn?
    @State private var returningIDs: Set<UUID> = []
    private var returningTransfer: Bool { !returningIDs.isEmpty }
    @State private var landings: [UUID: PhotoLanding] = [:]
    @State private var incomingBitmaps: [UUID: UIImage] = [:]
    @State private var viewerOffset: CGSize = .zero
    @State private var roundingViewer = false
    @State private var viewerDismissing = false
    @State private var selectedPhotos: [SelectedPhoto] = []
    @State private var reachedSelectionLimit = false
    @State private var lastReselect: UUID?
    @State private var refreshingReselect: UUID?
    @State private var queuedCaptures: [PortalCapture] = []
    @State private var captureSlots: [GalleryCaptureSlot] = []
    @State private var acceptedCaptures: Set<UUID> = []
    @State private var savingCapture = false
    @State private var captureIssue: String?
    @State private var deletionIssue: String?
    @State private var deletingAssets: Set<String> = []
    @State private var recoveryToast: PortalRecoveryCue?
    @State private var visibleRecoveryToast: PortalRecoveryCue?
    @State private var initialFrameReady = false
    @State private var frozenGridInsets: GridInsets?
    @State private var frozenGridWidth: CGFloat?

    let safeArea: EdgeInsets
    let portal: PortalControls
    let effects: PortalEffects
    let phone: PhonePortalRoute
    let phoneEffects: PortalEffects
    @State private var dragToPhone = false

    private var dragLink: PortalLink { dragToPhone ? phone.link : link }
    private var dragPortal: PortalControls { dragToPhone ? phone.controls : portal }

    let pairingCubeAssetID: String
    let connectWithCube: (PairingCubeSide, PortalFilePreview.Pose, Double, PairingCubeDragSource?) -> Bool
    let warmPairingDiscovery: () -> Void
    let trackPairingPreview: (PairingCubeSide?, Double, PortalFilePreview.Pose?) -> Void
    @Binding var arrivals: [PortalLink.PreviewArrival]
    var transitArrivals: [PortalLink.PreviewArrival] = []
    var pairingCubeFlight: PairingCubeFlight?
    var chromeOpacity: Double = 1
    var onViewerVisibilityChanged: (Bool) -> Void = { _ in }
    var onViewerChromeChanged: (Double, TimeInterval) -> Void = { _, _ in }
    var reselectToken: UUID?
    var capture: PortalCapture?
    var onRequestCamera: () -> Void = {}
    var onCaptureHandled: (UUID) -> Void = { _ in }

    private var spring: Animation { .spring(response: reduceMotion ? 0.22 : 0.33, dampingFraction: 0.84) }
    private static let recoveryMessage: LocalizedStringResource = "Recovery: Photos App → Recently Deleted"
    private var galleryBottomInset: CGFloat { safeArea.bottom + PortalFooterAction.reservedHeight }
    private var showsViewer: Bool { viewer != nil }
    private var hasPhotoAccess: Bool { photos.authorization == .authorized || photos.authorization == .limited }
    private var measuredGridInsets: GridInsets { .init(top: safeArea.top, bottom: galleryBottomInset) }
    private var gridInsets: GridInsets { frozenGridInsets ?? measuredGridInsets }
    private var arrivingAssets: Set<String> { Set(arrivals.compactMap(\.assetID)) }
    private var dismissalProgress: CGFloat { min(1, abs(viewerOffset.height) / 115) }
    private var canAddToStack: Bool { lift?.stage == .touching || lift?.stage == .held }
    private var revealsGridForLift: Bool {
        guard showsViewer, let lift, lift.dismissalFlight == nil else { return false }
        return lift.stage != .returning || viewerDismissing
    }

    private struct GridInsets: Equatable {
        let top: CGFloat
        let bottom: CGFloat
    }

    private var viewerOpacity: Double {
        if viewerDismissing || revealsGridForLift { return 0 }
        return 1 - 0.80 * Double(dismissalProgress)
    }

    var body: some View {
        GeometryReader { screen in
            let bounds = screen.frame(in: .global)
            let scale = max(1, displayScale)
            let side = BottomAlignedGridLayout.itemSide(for: bounds.width, scale: scale)
            let target = Int(BottomAlignedGridLayout.thumbnailTarget(for: side, scale: scale))
            let recentCapacity = BottomAlignedGridLayout.recentCapacity(for: bounds.size, bottomInset: gridInsets.bottom, scale: scale)
            let recoveryInset = gridInsets.bottom + PortalFooterAction.toastSpacing
            ZStack {
                Color(uiColor: .systemGroupedBackground)
                gallery(in: bounds, recentCapacity: recentCapacity, target: target)
                    .allowsHitTesting(!showsViewer || canAddToStack)
                    .accessibilityHidden(showsViewer && !revealsGridForLift)
                if showsViewer {
                    Color.black.opacity(showsBackdrop ? viewerOpacity : 0)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .animation(.easeInOut(duration: 0.18), value: revealsGridForLift)
                        .transition(.opacity)
                }
                effects.zIndex(effects.isBottom ? 1 : 0)
                phoneEffects
                if let viewer {
                    preview(viewer, bounds: bounds, cornerRadius: windowCornerRadius(screen))
                        .allowsHitTesting(!viewerOpening)
                        .accessibilityHidden(viewerOpening || revealsGridForLift)
                }
                PortalPreviewOverlay(remote: link.remotePreview, section: .photos,
                                     arrivals: arrivals.filter { $0.edge == .left },
                                     transitArrivals: transitArrivals.filter { $0.edge == .left },
                                     landings: landings, bounds: bounds, bottomInset: safeArea.bottom,
                                     portal: portal, pairingCubeFlight: pairingCubeFlight, returnTarget: { id in
                                         guard let asset = releasedTiles[id] else { return (nil, nil) }
                                         return (tiles.frame(for: asset, in: bounds), tiles.image(for: asset))
                                     }, returningChanged: { returningIDs = $0 },
                                     revealReturnedTiles: revealReleasedTiles,
                                     onIncomingBitmap: recordIncomingBitmap)
                PortalPreviewOverlay(remote: phone.link.remotePreview, section: .photos,
                                     arrivals: arrivals.filter { $0.edge == .right },
                                     transitArrivals: transitArrivals.filter { $0.edge == .right },
                                     landings: landings, bounds: bounds, bottomInset: safeArea.bottom,
                                     portal: phone.controls, edge: .right, pairingCubeFlight: pairingCubeFlight, returnTarget: { id in
                                         guard let asset = releasedTiles[id] else { return (nil, nil) }
                                         return (tiles.frame(for: asset, in: bounds), tiles.image(for: asset))
                                     }, returningChanged: { returningIDs = $0 },
                                     revealReturnedTiles: revealReleasedTiles,
                                     onIncomingBitmap: recordIncomingBitmap)
                if let pairingCubeReturn {
                    PairingCubeTileReturnView(flight: pairingCubeReturn, bounds: bounds,
                                              revealTile: { revealReleasedTiles([pairingCubeReturn.id]) },
                                              finish: { self.pairingCubeReturn = nil })
                }
                effects.bottomPrompt(lift?.burnPrompt ?? "Drop to Burn Photo", held: lift?.stage == .held)
                if let lift {
                    LoadedPhoto(photos: photos, asset: liftPhotoAsset(lift),
                                size: heldSize(for: lift, in: bounds), placeholder: lift.image, onlyHDR: true) { image in
                        liftedPhotos(lift, image: image, in: bounds)
                    }
                    .id(lift.id)
                }
            }
            .overlay(alignment: .bottom) {
                if hasPhotoAccess {
                    PortalCameraButton(action: onRequestCamera)
                        .disabled((lift != nil && (!showsViewer || revealsGridForLift)) || savingCapture)
                        .frame(maxWidth: .infinity)
                        .overlay(alignment: .leading) {
                            if refreshingReselect != nil {
                                ProgressView()
                                    .controlSize(.regular)
                                    .accessibilityLabel("Refreshing Photos")
                                    .padding(.leading, 16)
                                    .allowsHitTesting(false)
                            }
                        }
                        .padding(.bottom, gridInsets.bottom - PortalFooterAction.reservedHeight)
                        .opacity(chromeOpacity)
                        .allowsHitTesting(!showsViewer)
                        .accessibilityHidden(showsViewer && !revealsGridForLift)
                        .modifier(PortalBurnFooter(hidden: effects.bottomUsesFooter))
                }
            }
            .overlay(alignment: .bottom) {
                if !reduceMotion {
                    PortalRecoveryPlume(cue: tabActive ? recoveryToast : nil, bottomInset: recoveryInset)
                }
            }
            .overlay(alignment: .bottom) {
                if let recoveryToast, recoveryToast == visibleRecoveryToast, tabActive {
                    Text(Self.recoveryMessage)
                        .font(.footnote.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .minimumScaleFactor(0.75)
                        .padding(.horizontal, 16)
                        .frame(height: PortalFooterAction.diameter)
                        .modifier(PortalFooterCapsule(interactive: false))
                        .padding(.horizontal, 16)
                        .padding(.bottom, recoveryInset)
                        .transition(PortalRecoveryCue.transition(bottomInset: recoveryInset, reduceMotion: reduceMotion))
                        .allowsHitTesting(false)
                }
            }
            .onChange(of: bounds.width) { _, _ in unlockGridInsetsIfRestored() }
            .onChange(of: showsViewer ? nil : recentCapacity, initial: true) { _, capacity in
                if let capacity { photos.setRecentCapacity(capacity) }
            }
            .onReceive(link.fileReception) { event in
                switch event {
                case .started:
                    photos.deferLibraryUpdates(true)
                case let .saved(_, _, _, _, final):
                    if final { photos.deferLibraryUpdates(false) }
                case .photoSaveFailed, .interrupted:
                    photos.deferLibraryUpdates(false)
                }
            }
            .onChange(of: arrivals.map { $0.preview.id }, initial: true) { _, ids in
                guard !ids.isEmpty else { return }
                landings = [:]
                let activeIDs = Set(ids)
                incomingBitmaps = incomingBitmaps.filter { activeIDs.contains($0.key) }
                if lift == nil, viewer != nil { clearViewer() }
            }
            .onChange(of: lift?.id) { _, id in
                if id == nil, !arrivals.isEmpty, viewer != nil { clearViewer() }
            }
            .task(id: tabActive ? arrivals.first?.preview.id : nil) {
                if tabActive { await landPreviews(in: bounds) }
            }
            .task(id: lift?.id) {
                guard let current = lift else { return }
                if let flight = current.dismissalFlight {
                    do {
                        try await Task.sleep(for: .seconds(max(0, flight.endsAt - CACurrentMediaTime())))
                    } catch { return }
                    guard lift?.id == current.id else { return }
                    lift = nil
                    clearViewer()
                    return
                }
                guard current.stage == .touching else { return }
                await Task.yield()
                guard !Task.isCancelled, lift?.id == current.id, lift?.stage == .touching else { return }
                withAnimation(spring) { lift?.stage = .held }
            }
        }
        .statusBarHidden(showsViewer && !revealsGridForLift)
        .onChange(of: showsViewer, initial: true) { _, visible in
            onViewerVisibilityChanged(visible)
            unlockGridInsetsIfRestored()
        }
        .onChange(of: measuredGridInsets) { _, _ in unlockGridInsetsIfRestored() }
        .onChange(of: photos.assets.result == nil) { _, empty in
            if empty {
                initialFrameReady = false
            }
        }
        .task(id: reselectToken) {
            guard let reselectToken, reselectToken != lastReselect else { return }
            lastReselect = reselectToken
            refreshingReselect = reselectToken
            defer { if refreshingReselect == reselectToken { refreshingReselect = nil } }
            tiles.scrollToNewest?(true)
            await photos.reload()
            guard !Task.isCancelled else { return }
            tiles.scrollToNewest?(false)
        }
        .onChange(of: capture?.id, initial: true) { _, id in
            guard let id, let capture else { return }
            acceptCapture(capture)
            onCaptureHandled(id)
        }
        .task {
            for restored in await CameraDraftDisk.shared.restorePending() where !Task.isCancelled {
                let assetID = await CameraDraftDisk.shared.pendingAsset(for: restored.id)
                acceptCapture(restored, knownAssetID: assetID)
            }
        }
        .onChange(of: link.status) { _, status in
            if status != .connected { photos.deferLibraryUpdates(false) }
        }
        .onChange(of: scenePhase, initial: true) { previous, phase in
            if phase == .active {
                photos.refresh(force: previous != .active)
            } else if phase == .background {
                photos.deferLibraryUpdates(false)
                discardLift()
                landings = [:]
                incomingBitmaps = [:]
                clearViewer()
            }
        }
        .onChange(of: tabActive) { _, active in
            if !active { discardLift() }
        }
        .task(id: recoveryToast) {
            guard let cue = recoveryToast else { return }
            do { try await Task.sleep(for: .seconds(max(0, cue.noticeAt - CACurrentMediaTime()))) } catch { return }
            guard !Task.isCancelled, recoveryToast == cue else { return }
            withAnimation(cue.animation) { visibleRecoveryToast = cue }
            if tabActive {
                AccessibilityNotification.Announcement(String(localized: Self.recoveryMessage)).post()
            }
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            guard !Task.isCancelled, recoveryToast == cue else { return }
            withAnimation(.easeOut(duration: 0.2)) { self.recoveryToast = nil }
        }
        .onChange(of: lift?.stage == .touching || lift?.stage == .held) { _, held in
            if !held { portal.endFileHold() }
        }
        .onDisappear {
            discardLift()
            portal.endFileHold()
        }
        .alert("Couldn’t Delete", isPresented: Binding(
            get: { deletionIssue != nil }, set: { if !$0 { deletionIssue = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deletionIssue ?? "")
        }
        .alert("Camera", isPresented: Binding(
            get: { captureIssue != nil }, set: { if !$0 { captureIssue = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(captureIssue ?? "")
        }
    }

    private func gallery(in bounds: CGRect, recentCapacity: Int, target: Int) -> some View {
        let assets = photos.assets
        let hidden = arrivals.compactMap { arrival -> String? in
            let landing = landings[arrival.preview.id]
            guard landing?.fadeStartsAt == nil, arrival.revealsPhotoInGrid || landing?.frame != nil else { return nil }
            return arrival.assetID
        }
        let revealedArrivals = Set(arrivals.filter(\.revealsPhotoInGrid).compactMap(\.assetID))
        let lifted = lift.flatMap { $0.landed ? nil : [$0.asset] + $0.stack.map { $0.asset.localIdentifier } } ?? []
        let consuming = lift?.stage == .burning || lift?.stage == .confirmingDeletion
        let viewerAsset = lift == nil || lift?.landed == true ? displayedAsset?.localIdentifier : nil
        let canScroll = initialFrameReady && !showsViewer && lift == nil && !returningTransfer && !savingCapture
        let canInteract = canScroll && arrivingAssets.isEmpty
        let showingGrid = initialFrameReady || (assets.isEmpty && !captureSlots.isEmpty)
        let cachedPhotos = !initialFrameReady && photos.authorization == .authorized
            ? photos.recent.completeThumbnails(capacity: recentCapacity, pixels: target) ?? [] : []
        return ZStack {
            GalleryGrid(photos: photos, assets: assets, cachedPhotos: cachedPhotos, tiles: tiles, topInset: gridInsets.top,
                        bottomInset: gridInsets.bottom, recentCapacity: recentCapacity,
                        captureSlots: captureSlots, showsCells: showingGrid,
                        hiddenAssets: Set(hidden + (consuming ? lifted : []) + [viewerAsset].compactMap { $0 }),
                        dimmedAssets: Set(releasedTiles.values).union(consuming ? [] : lifted),
                        deletingAssets: deletingAssets,
                        arrivingAssets: revealedArrivals, viewerVisible: showsViewer,
                        canScroll: canScroll, canSelect: { canInteract },
                        canLift: { canInteract },
                        canAddToDrag: canAddToStack,
                        open: { index, asset, image, source in
                            guard canInteract else { return }
                            openViewer(assets: assets, index: index, asset: asset, image: image, source: source)
                        },
                        drag: { handleHold($0, $1, $2, $3, bounds: bounds) },
                        addToDrag: { addToStack($0, image: $1, source: $2) }, send: send,
                        initialFrameReady: { initialFrameReady = true },
                        didRemoveAssets: { deletingAssets.subtract($0) })
                .animation(nil, value: lift?.landed == true)
                .allowsHitTesting(showingGrid)
                .accessibilityHidden(!showingGrid)
            if cachedPhotos.isEmpty && (!showingGrid || (assets.isEmpty && captureSlots.isEmpty)) {
                if !initialFrameReady && hasPhotoAccess {
                    ProgressView().accessibilityLabel("Loading Photos")
                } else if hasPhotoAccess, photos.assets.result != nil {
                    Text("No photos or videos to show.")
                        .foregroundStyle(.secondary)
                        .padding(.bottom, safeArea.bottom)
                }
            }
        }
        .frame(width: bounds.width, height: bounds.height)
    }

    private func openViewer(assets: PhotoAssets, index: Int, asset: PHAsset, image: UIImage?, source: CGRect) {
        if frozenGridInsets == nil, let collection = tiles.collection {
            frozenGridInsets = GridInsets(top: collection.contentInset.top, bottom: collection.contentInset.bottom)
            frozenGridWidth = collection.bounds.width
        }
        tiles.stopScroll?()
        let id = UUID()
        let duration = asset.mediaType == .image ? 0.21 : ViewerOpening.standardDuration
        let chromeDuration = viewerChromeDuration(ViewerOpening.standardDuration,
                                                  speed: ViewerOpening.standardDuration / duration)
        let opening = image.flatMap { thumbnail in
            reduceMotion || source.isEmpty ? nil : ViewerOpening(source: source, image: thumbnail, duration: duration, start: {
                guard viewer?.id == id else { return }
                onViewerChromeChanged(0, chromeDuration)
                withAnimation(.easeInOut(duration: duration)) { showsBackdrop = true }
            }, finish: { if viewer?.id == id { viewerOpening = false } })
        }
        selectedPhotos.removeAll()
        showsBackdrop = opening == nil
        viewerOpening = opening != nil
        displayedAsset = asset
        viewer = Viewer(id: id, assets: assets, index: index, asset: asset, placeholder: image, opening: opening)
        if opening == nil { onViewerChromeChanged(0, chromeDuration) }
    }

    private var viewerClosingSpeed: Double {
        (displayedAsset ?? viewer?.asset)?.mediaType == .image ? 1.2 : 1
    }

    private func viewerChromeDuration(_ duration: TimeInterval, speed: Double) -> TimeInterval {
        (reduceMotion ? min(0.16, duration) : duration) / speed
    }

    private func viewerMotion(in bounds: CGRect, cornerRadius: CGFloat) -> ViewerMotion {
        let progress = min(1, abs(viewerOffset.height) / max(1, bounds.height * 0.36))
        return ViewerMotion(
            offset: reduceMotion ? .zero : ViewerMotion.scaledTranslation(viewerOffset),
            scale: reduceMotion ? 1 : 1 - 0.36 * progress,
            rotation: reduceMotion ? .zero : .degrees(min(13, max(-13, viewerOffset.width / 10))),
            cornerRadius: roundingViewer ? cornerRadius : 0
        )
    }

    private func preview(_ viewer: Viewer, bounds: CGRect, cornerRadius: CGFloat) -> some View {
        let motion = viewerMotion(in: bounds, cornerRadius: cornerRadius)
        let showSelection = lift == nil && viewerOffset == .zero && !viewerDismissing && !viewerOpening
        return ZStack(alignment: .topTrailing) {
            PhotoViewer(photos: photos, viewer: viewer, motion: motion, hidesPhotos: lift?.landed == false,
                        passesTouchesToGrid: revealsGridForLift,
                        canSelect: { lift == nil && !viewerOpening && !viewerDismissing },
                        drag: { handleHold($0, $1, $2, $3, bounds: bounds) },
                        dismiss: { handleDismiss($0, in: bounds, cornerRadius: cornerRadius) },
                        tap: togglePhoto, send: send, didPage: { displayedAsset = $0 })
                .id(viewer.id)
                .opacity(viewerDismissing ? 0 : 1)
            if showSelection, let asset = displayedAsset {
                if asset.mediaType == .video {
                    Button { showsVideoPlayer = true } label: {
                        Image(systemName: "play.fill")
                            .font(.system(size: 25, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 56, height: 56)
                            .background(.black.opacity(0.55), in: Circle())
                    }
                    .accessibilityLabel("Play video")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .sheet(isPresented: $showsVideoPlayer) {
                        GalleryVideoPlayer(asset: asset, images: photos.images)
                    }
                }
                let number = selectedPhotos.firstIndex { $0.asset.localIdentifier == asset.localIdentifier }.map { $0 + 1 }
                PhotoSelectionButton(number: number, action: { togglePhoto(asset) })
                    .padding(.top, max(12, safeArea.top + 8))
                    .padding(.trailing, max(16, safeArea.trailing))
                    .transition(.opacity)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { dismissViewer(in: bounds, cornerRadius: cornerRadius) }
        .alert("Selection limit", isPresented: $reachedSelectionLimit) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("You can select up to \(PortalFilePreview.maxStackItems) items.")
        }
    }

    private func unlockGridInsetsIfRestored() {
        guard !showsViewer, let frozenGridInsets else { return }
        let orientationChanged = frozenGridWidth.map { abs((tiles.collection?.bounds.width ?? $0) - $0) > 1 } ?? false
        let restored = abs(frozenGridInsets.top - measuredGridInsets.top) < 1
            && abs(frozenGridInsets.bottom - measuredGridInsets.bottom) < 1
        guard restored || orientationChanged else { return }
        self.frozenGridInsets = nil
        frozenGridWidth = nil
    }

    private func acceptCapture(_ capture: PortalCapture, knownAssetID: String? = nil) {
        guard acceptedCaptures.insert(capture.id).inserted else { return }
        captureSlots.append(GalleryCaptureSlot(captureID: capture.id, assetID: knownAssetID))
        queuedCaptures.append(capture)
        let scale = max(1, displayScale)
        let side = tiles.collection.map { BottomAlignedGridLayout.itemSide(for: $0.bounds.width, scale: scale) } ?? 130
        let pixels = BottomAlignedGridLayout.thumbnailTarget(for: side, scale: scale)
        Task {
            let image = await capture.image.byPreparingThumbnail(ofSize: CGSize(width: pixels, height: pixels))
            if let index = captureSlots.firstIndex(where: { $0.captureID == capture.id }) {
                captureSlots[index].thumbnail = image
            }
        }
        startCaptureWork()
    }

    private func startCaptureWork() {
        guard !savingCapture, !queuedCaptures.isEmpty else { return }
        savingCapture = true
        Task { await saveQueuedCaptures() }
    }

    private func saveQueuedCaptures() async {
        var finished: Set<UUID> = []
        defer {
            captureSlots.removeAll { finished.contains($0.captureID) }
            savingCapture = false
            startCaptureWork()
        }
        var latestAssetID: String?
        while !queuedCaptures.isEmpty {
            let capture = queuedCaptures.removeFirst()
            guard let slot = captureSlots.first(where: { $0.captureID == capture.id }) else { continue }
            do {
                try await CameraDraftDisk.shared.store(capture)
                let assetID = try await photos.saveCapture(capture, identifyingWith: slot.assetID)
                await CameraDraftDisk.shared.discard(capture.id)
                finished.insert(capture.id)
                latestAssetID = assetID
            } catch {
                captureSlots.removeAll { $0.captureID == capture.id }
                captureIssue = (error as? PortalPhotos.ImportError) == .permissionDenied
                    ? String(localized: "Allow Portal to add photos in Settings.")
                    : error.localizedDescription
            }
        }
        guard let latestAssetID else { return }
        await photos.reload()
        let deadline = CACurrentMediaTime() + 2
        while !Task.isCancelled, queuedCaptures.isEmpty {
            if photos.assets.index(for: latestAssetID) != nil {
                guard let bounds = tiles.collection?.window?.bounds else { return }
                if tiles.frame(for: latestAssetID, in: bounds) == nil { tiles.scrollToNewest?(false) }
                // Keep the capture slot until the collection has adopted its PhotoKit asset.
                if tiles.settledFrame?(latestAssetID) != nil { return }
            }
            guard CACurrentMediaTime() < deadline else { break }
            try? await Task.sleep(for: .milliseconds(16))
        }
        if !Task.isCancelled, queuedCaptures.isEmpty, photos.assets.index(for: latestAssetID) == nil {
            captureIssue = String(localized: "The photo was saved in Photos. It isn’t available in the gallery yet.")
        }
    }

    private func windowCornerRadius(_ geometry: GeometryProxy) -> CGFloat {
        if #available(iOS 27, *), let corners = geometry.concentricCornerRadii {
            let radius = max(corners.topLeading, corners.topTrailing, corners.bottomLeading, corners.bottomTrailing)
            if radius > 0 { return radius }
        }
        // iPhone 15 Pro approximation for windows that do not report a container shape.
        return 55
    }

    private func togglePhoto(_ asset: PHAsset) {
        guard let viewer, displayedAsset?.localIdentifier == asset.localIdentifier,
              lift == nil, viewerOffset == .zero, !viewerOpening, !viewerDismissing else { return }
        if let index = selectedPhotos.firstIndex(where: { $0.asset.localIdentifier == asset.localIdentifier }) {
            selectedPhotos.remove(at: index)
            return
        }
        guard selectedPhotos.count < PortalFilePreview.maxStackItems else {
            reachedSelectionLimit = true
            return
        }
        let thumbnail = tiles.image(for: asset.localIdentifier) ?? photos.cachedThumbnail(for: asset)
            ?? viewer.pages.object(forKey: asset.localIdentifier as NSString)?.currentImage?
                .preparingThumbnail(of: CGSize(width: 360, height: 360))
        selectedPhotos.append(SelectedPhoto(asset: asset, thumbnail: thumbnail))
    }

    private func selection(containing asset: PHAsset) -> [SelectedPhoto] {
        guard selectedPhotos.contains(where: { $0.asset.localIdentifier == asset.localIdentifier }) else { return [] }
        let queued = Set(releasedTiles.values)
        guard !queued.contains(asset.localIdentifier) else { return [] }
        return selectedPhotos.filter { !queued.contains($0.asset.localIdentifier) }
    }

    private func handleDismiss(_ event: PhotoGestureEvent, in bounds: CGRect, cornerRadius: CGFloat) {
        guard lift == nil, !viewerDismissing, !savingCapture else { return }
        switch event.state {
        case .began, .changed:
            roundingViewer = true
            viewerOffset = event.translation
            onViewerChromeChanged(Double(dismissalProgress), 0)
        case .ended where abs(event.translation.height) >= 115 ||
            (abs(event.translation.height) >= 35 && abs(event.velocity.y) > 760 &&
             event.translation.height * event.velocity.y > 0):
            viewerOffset = event.translation
            dismissViewer(in: bounds, cornerRadius: cornerRadius, releaseVelocity: event.velocity)
        case .ended, .cancelled, .failed:
            roundingViewer = false
            withAnimation(spring) { viewerOffset = .zero }
            onViewerChromeChanged(0, 0.24)
        default:
            break
        }
    }

    private func dismissViewer(in bounds: CGRect, cornerRadius: CGFloat, releaseVelocity: CGPoint = .zero) {
        guard let viewer, lift == nil, !viewerDismissing else { return }
        let speed = viewerClosingSpeed
        onViewerChromeChanged(1, viewerChromeDuration(0.26, speed: speed))
        if !reduceMotion, let asset = displayedAsset,
           let image = viewer.pages.object(forKey: asset.localIdentifier as NSString)?.currentImage,
           let destination = tiles.frame(for: asset.localIdentifier, in: bounds) {
            let motion = viewerMotion(in: bounds, cornerRadius: cornerRadius)
            let fitted = asset.fitted(in: bounds.size)
            let size = CGSize(width: fitted.width * motion.scale, height: fitted.height * motion.scale)
            let center = CGPoint(x: bounds.midX + motion.offset.width, y: bounds.midY + motion.offset.height)
            let velocity = ViewerMotion.scaledTranslation(CGSize(width: releaseVelocity.x, height: releaseVelocity.y))
            lift = Lift(asset: asset.localIdentifier, mediaType: asset.mediaType, image: image,
                        source: CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                                       width: size.width, height: size.height),
                        start: center, location: center, sourceRotation: motion.rotation,
                        sourceRadius: motion.cornerRadius * motion.scale, stage: .returning,
                        dismissalFlight: DismissalFlight(destination: destination, velocity: velocity, playbackSpeed: speed))
            viewerDismissing = true
            return
        }
        withAnimation(.easeOut(duration: 0.20 / speed)) {
            viewerDismissing = true
            if viewerOffset.height != 0 {
                let direction: CGFloat = viewerOffset.height < 0 ? -1 : 1
                viewerOffset = CGSize(width: viewerOffset.width * 1.25,
                                      height: direction * max(160, abs(viewerOffset.height) + 85))
            }
        } completion: { clearViewer() }
    }

    private func clearViewer() {
        onViewerChromeChanged(1, viewerChromeDuration(0.26, speed: viewerClosingSpeed))
        viewer = nil
        displayedAsset = nil
        selectedPhotos.removeAll()
        reachedSelectionLimit = false
        viewerOpening = false
        showsBackdrop = false
        viewerOffset = .zero
        roundingViewer = false
        viewerDismissing = false
    }

    private func handleHold(_ event: PhotoGestureEvent, _ asset: PHAsset, _ image: UIImage?,
                            _ source: CGRect, bounds: CGRect) {
        switch event.state {
        case .began:
            guard lift == nil, !viewerOpening, !returningTransfer, !viewerDismissing, viewerOffset == .zero else { return }
            let stack = selection(containing: asset).filter { $0.asset.localIdentifier != asset.localIdentifier }
                .map { StackPhoto(asset: $0.asset, image: $0.thumbnail, source: source, joined: true) }
            lift = Lift(asset: asset.localIdentifier, mediaType: asset.mediaType, image: image, source: source,
                        start: event.location, location: event.location, stack: stack)
            if showsViewer { onViewerChromeChanged(1, 0.18) }
            dragToPhone = false
            if asset.localIdentifier == pairingCubeAssetID { warmPairingDiscovery() }
            portal.liftFeedback()
            portal.trackHeldFile(event.location, nil)
        case .changed, .ended:
            guard var held = lift, held.asset == asset.localIdentifier,
                  held.stage == .touching || held.stage == .held else { return }
            defer { if event.state == .ended { portal.endFileHold(); phone.controls.endFileHold() } }
            held.location = event.location
            if hypot(event.location.x - held.start.x, event.location.y - held.start.y) >= 12 {
                held.hasDragged = true
            }
            let target = PortalBottomTarget(bounds: bounds, footerInset: safeArea.bottom)
            held.bottomPull = outgoing.isActive ? 0 : target.pull(at: event.location, from: held.start)
            if held.bottomPull > CGFloat(PortalAppearance.approachStart) {
                if asset.localIdentifier == pairingCubeAssetID { trackPairingPreview(nil, 0, nil) }
                updateDragEdge(towardPhone: false)
                portal.trackHeldFile(event.location, target)
                lift = held
                portal.cancel()
                link.clearFilePreview(onlyWhileDragging: true)
                portal.trackBottom(Double(held.bottomPull))
                if event.state == .ended {
                    if PortalAppearance.isInDropZone(at: Double(held.bottomPull)) {
                        deletePhotos(held, target: target)
                    } else {
                        cancelLift(in: bounds, returnsToGrid: selectedPhotos.isEmpty)
                    }
                }
                return
            }

            portal.trackBottom(nil)
            lift = held
            let movement = event.location.x - held.start.x
            let toPhone = movement > 0
            let activeLink = toPhone ? phone.link : link
            let activePortal = toPhone ? phone.controls : portal
            updateDragEdge(towardPhone: toPhone)
            let drag = activePortal.trackSideDrag(at: event.location, from: held.start, held: event.state == .changed)
            let pull = drag.pull
            let pairingCubeSide = pairingSide(for: held, through: activeLink, toPhone: toPhone)
            if pull > 0, let pairingCubeSide {
                if event.state == .changed {
                    trackPairingPreview(pairingCubeSide, pull, heldPose(for: held, in: bounds, toPhone: toPhone))
                }
            } else {
                if asset.localIdentifier == pairingCubeAssetID { trackPairingPreview(nil, 0, nil) }
                if pull > 0 {
                    trackPreview(held, asset: asset, in: bounds, through: activeLink, toPhone: toPhone)
                } else {
                    activeLink.clearFilePreview(onlyWhileDragging: true)
                }
            }
            if event.state == .ended {
                if drag.ready {
                    beginSend(asset, held: held, in: bounds, pull: pull, toPhone: toPhone)
                } else {
                    cancelLift(in: bounds, returnsToGrid: selectedPhotos.isEmpty)
                }
            }
        case .cancelled, .failed:
            if lift?.asset == asset.localIdentifier { cancelLift(in: bounds, returnsToGrid: selectedPhotos.isEmpty) }
        default:
            break
        }
    }

    private func deletePhotos(_ held: Lift, target: PortalBottomTarget) {
        let identifiers = Set([held.asset] + held.stack.map { $0.asset.localIdentifier })
        deletingAssets.formUnion(identifiers)
        withAnimation(reduceMotion ? .easeOut(duration: 0.13) : .easeIn(duration: 0.24)) {
            lift?.stage = .burning
            if !reduceMotion { lift?.location = target.aperture }
        }
        portal.releaseBottom(held.location, true) { finished in
            guard finished, lift?.id == held.id, tabActive, scenePhase == .active else {
                deletingAssets.subtract(identifiers)
                if lift?.id == held.id { cancelLift(in: target.bounds, returnsToGrid: false) }
                return
            }
            lift?.stage = .confirmingDeletion
            Task { await confirmPhotoDeletion(identifiers, liftID: held.id, bounds: target.bounds) }
        }
    }

    private func confirmPhotoDeletion(_ identifiers: Set<String>, liftID: UUID, bounds: CGRect) async {
        do {
            try await photos.deleteFromLibrary(Array(identifiers))
        } catch {
            deletingAssets.subtract(identifiers)
            guard lift?.id == liftID else { return }
            let failure = error as NSError
            let cancelled = (failure.domain == PHPhotosErrorDomain && failure.code == PHPhotosError.Code.userCancelled.rawValue)
                || (failure.domain == NSCocoaErrorDomain && failure.code == NSUserCancelledError)
            if !cancelled { deletionIssue = error.localizedDescription }
            cancelLift(in: bounds, returnsToGrid: false)
            return
        }
        // The system confirmation can outlive the drag. Reload the grid in either case.
        guard lift?.id == liftID else {
            await photos.reload()
            return
        }
        if tabActive {
            recoveryToast = PortalRecoveryCue(startedAt: CACurrentMediaTime(), reduceMotion: reduceMotion)
        }
        selectedPhotos.removeAll { identifiers.contains($0.asset.localIdentifier) }
        if selectedPhotos.isEmpty { clearViewer() }
        await photos.reload()
        guard lift?.id == liftID else { return }
        // A viewer can have other selected photos when the held photo was unselected.
        if viewer != nil {
            selectedPhotos.removeAll { photos.assets.index(for: $0.asset.localIdentifier) == nil }
            if let next = selectedPhotos.first, let index = photos.assets.index(for: next.asset.localIdentifier) {
                displayedAsset = next.asset
                viewer = Viewer(id: UUID(), assets: photos.assets, index: index, asset: next.asset,
                                placeholder: next.thumbnail, opening: nil)
            } else {
                clearViewer()
            }
        }
        lift = nil
    }

    private func discardLift() {
        guard let current = lift else { return }
        if current.dismissalFlight != nil {
            lift = nil
            clearViewer()
            return
        }
        portal.trackBottom(nil)
        portal.cancel()
        link.clearFilePreview(onlyWhileDragging: true)
        lift = nil
    }

    private func addToStack(_ asset: PHAsset, image: UIImage?, source: CGRect) {
        guard let current = lift, canAddToStack,
              current.asset != asset.localIdentifier,
              current.stack.count + 1 < PortalFilePreview.maxStackItems,
              !current.stack.contains(where: { $0.asset.localIdentifier == asset.localIdentifier }) else { return }
        let item = StackPhoto(asset: asset, image: image, source: source)
        lift?.stack.append(item)
        lift?.hasAddedToStack = true
        if current.asset == pairingCubeAssetID { trackPairingPreview(nil, 0, nil) }
        if link.localFilePreview?.id == current.id, let next = lift,
           let primary = photos.assets.index(for: next.asset).map({ photos.assets[$0] }) {
            trackStack(next, primary: primary, through: dragLink)
        }
    }

    private func pairingSide(for held: Lift, through link: PortalLink, toPhone: Bool) -> PairingCubeSide? {
        guard held.asset == pairingCubeAssetID, held.stack.isEmpty, link.needsPairing else { return nil }
        return toPhone ? .iphone : .mac
    }

    private func beginSend(_ asset: PHAsset, held: Lift, in bounds: CGRect, pull: Double, toPhone: Bool) {
        let link = toPhone ? phone.link : self.link
        let controls = toPhone ? phone.controls : portal
        let selection = selection(containing: asset)
        // The held photo stays on top. Match its preview ID even when it was selected last.
        var cards = held.stack.map { (asset: $0.asset, id: $0.id) }
        let index = selection.firstIndex { $0.asset.localIdentifier == asset.localIdentifier } ?? 0
        cards.insert((asset, held.id), at: index)
        let assets = cards.map(\.asset)
        let previewIDs = cards.map(\.id)
        if let pairingCubeSide = pairingSide(for: held, through: link, toPhone: toPhone) {
            let pose = heldPose(for: held, in: bounds, toPhone: toPhone)
            let source = toPhone ? pairingSource(for: held, in: bounds) : nil
            if connectWithCube(pairingCubeSide, pose, pull, source) {
                if source != nil { releasedTiles[held.id] = held.asset }
                controls.cancel()
                controls.endInvitationDrag(true)
                if showsViewer { clearViewer() }
                lift = nil
                return
            }
        }
        guard canSend(count: assets.count, through: link, toPhone: toPhone) else {
            cancelLift(in: bounds, returnsToGrid: false)
            return
        }
        let tracked = link.localFilePreview.flatMap { $0.id == held.id ? $0 : nil }
        let preview = makeQueuedPreview(held, primary: asset, tracked: tracked, in: bounds, toPhone: toPhone)
        guard startSending(assets, previewIDs: previewIDs, at: held.location, preview: preview, selection: selection,
                           through: link, controls: controls, toPhone: toPhone) else {
            cancelLift(in: bounds, returnsToGrid: false)
            return
        }
        releasedTiles.merge(cards.map { ($0.id, $0.asset.localIdentifier) }, uniquingKeysWith: { _, next in next })
        if showsViewer { clearViewer() }
        lift = nil
    }

    private func pairingSource(for held: Lift, in bounds: CGRect) -> PairingCubeDragSource? {
        guard let image = held.image ?? tiles.image(for: held.asset) else { return nil }
        return PairingCubeDragSource(returnToTile: { center, width, angle in
            guard let destination = tiles.frame(for: held.asset, in: bounds), bounds.intersects(destination) else { return false }
            pairingCubeReturn = PairingCubeTileReturn(id: held.id, image: image, center: center, width: width,
                                                      angle: angle, destination: destination)
            return true
        }, finish: {
            if pairingCubeReturn?.id != held.id { revealReleasedTiles([held.id]) }
        })
    }

    private func canSend(count: Int, through link: PortalLink, toPhone: Bool = false) -> Bool {
        guard !link.needsPairing || !outgoing.isActive else { return false }
        if toPhone, link.needsPairing { phone.openSetup(); return false }
        guard !link.requestSetupIfUnpaired() else { return false }
        if link.status == .connected {
            guard link.supportsPhotoTransfer, count == 1 || link.supportsBatches else {
                outgoing.reportFailure(FileTransferError.updateMac, toPhone: toPhone)
                return false
            }
        } else if link.status != .disconnected || link.pairedTransferQueueID == nil {
            outgoing.reportFailure(FileTransferError.disconnected, toPhone: toPhone)
            return false
        }
        return true
    }

    private func send(_ asset: PHAsset) {
        let selection = selection(containing: asset)
        let assets = selection.isEmpty ? [asset] : selection.map(\.asset)
        let cubePose = PortalFilePreview.Pose(y: 0.5, fraction: 0, width: 215, aspect: 1344.0 / 1170)
        if assets.count == 1, asset.localIdentifier == pairingCubeAssetID, link.needsPairing,
           connectWithCube(.mac, cubePose, 0.84, nil) {
            if showsViewer { clearViewer() }
            return
        }
        guard canSend(count: assets.count, through: link), let bounds = tiles.collection?.window?.bounds else { return }
        let source = tiles.frame(for: asset.localIdentifier, in: bounds)
        let location = CGPoint(x: bounds.minX + 24, y: source?.midY ?? bounds.midY)
        let frame = source ?? CGRect(origin: location, size: CGSize(width: 1, height: 1))
        let image = tiles.image(for: asset.localIdentifier) ?? photos.cachedThumbnail(for: asset)
        var card = Lift(asset: asset.localIdentifier, mediaType: asset.mediaType, image: image,
                        source: frame, start: location, location: location)
        card.stack = selection.filter { $0.asset.localIdentifier != asset.localIdentifier }
            .map { StackPhoto(asset: $0.asset, image: $0.thumbnail, source: frame, joined: true) }
        let preview = makeQueuedPreview(card, primary: asset, tracked: nil, in: bounds, toPhone: false)
        let previewIDs = assets.compactMap { asset in
            asset.localIdentifier == card.asset ? card.id : card.stack.first {
                $0.asset.localIdentifier == asset.localIdentifier
            }?.id
        }
        _ = portal.track(location.x)
        if startSending(assets, previewIDs: previewIDs, at: location, preview: preview, selection: selection,
                        through: link, controls: portal) {
            releasedTiles.merge(zip(previewIDs, assets.map(\.localIdentifier)), uniquingKeysWith: { _, next in next })
        } else {
            portal.cancel()
        }
    }

    private func startSending(_ assets: [PHAsset], previewIDs: [UUID], at location: CGPoint,
                              preview: PortalFilePreview?, selection: [SelectedPhoto], through link: PortalLink,
                              controls: PortalControls, toPhone: Bool = false) -> Bool {
        let sentSelection = Set(selection.map(\.id))
        let ids = Set(previewIDs)
        return outgoing.start(link: link, portal: controls, at: location, preview: preview, source: .photos,
                              toPhone: toPhone, revealTiles: revealReleasedTiles) { acknowledge in
            try await photos.send(assets, previewIDs: previewIDs, through: link, acknowledge: acknowledge)
        } completion: { result in
            revealReleasedTiles(ids.subtracting(outgoing.retraction?.itemIDs ?? []))
            guard case .success = result else { return }
            selectedPhotos.removeAll { sentSelection.contains($0.id) }
            if assets.count == 1 {
                AccessibilityNotification.Announcement(toPhone ? "Photo sent to iPhone" : "Photo sent to Mac").post()
            } else {
                AccessibilityNotification.Announcement(toPhone ? String(localized: "\(assets.count) photos sent to iPhone")
                    : String(localized: "\(assets.count) photos sent to Mac")).post()
            }
        }
    }

    private func revealReleasedTiles(_ ids: Set<UUID>) {
        withAnimation(.easeOut(duration: 0.18)) {
            for id in ids { releasedTiles.removeValue(forKey: id) }
        }
    }

    private func updateDragEdge(towardPhone: Bool) {
        guard dragToPhone != towardPhone else { return }
        dragPortal.endFileHold()
        dragPortal.cancel()
        dragLink.clearFilePreview(onlyWhileDragging: true)
        dragToPhone = towardPhone
    }

    private func cancelLift(in bounds: CGRect?, returnsToGrid: Bool = true) {
        guard let current = lift, current.stage == .held || current.stage == .touching
                || current.stage == .burning || current.stage == .confirmingDeletion else { return }
        if current.asset == pairingCubeAssetID { trackPairingPreview(nil, 0, nil) }
        lift?.bottomPull = 0
        phone.controls.endFileHold()
        portal.trackBottom(nil)
        dragPortal.cancel()
        dragLink.clearFilePreview(onlyWhileDragging: true)
        let dismissingViewer = showsViewer && (current.hasAddedToStack || (returnsToGrid && current.hasDragged))
        let window = bounds ?? tiles.collection?.window?.bounds
        let destination = viewer != nil && !dismissingViewer ? current.source
            : window.flatMap { tiles.frame(for: current.asset, in: $0) }
        beginReturn(to: destination, dismissingViewer: dismissingViewer)
    }

    private func beginReturn(to destination: CGRect?, dismissingViewer: Bool) {
        guard let id = lift?.id else { return }
        let speed = dismissingViewer ? viewerClosingSpeed : 1
        if showsViewer { onViewerChromeChanged(dismissingViewer ? 1 : 0, 0.26 / speed) }
        let window = tiles.collection?.window?.bounds
        let stack: [StackPhoto] = lift?.stack.map { item in
            var returning = item
            if viewer == nil || dismissingViewer {
                returning.destination = window.flatMap { tiles.frame(for: item.asset.localIdentifier, in: $0) }
            }
            return returning
        } ?? []
        withAnimation(.easeInOut(duration: (reduceMotion ? 0.16 : 0.30) / speed)) {
            lift?.destination = destination
            lift?.stack = stack
            lift?.stage = .returning
            if dismissingViewer { viewerDismissing = true }
        } completion: {
            guard lift?.id == id else { return }
            withAnimation(.easeOut(duration: PhotoLanding.fadeDuration)) {
                lift?.landed = true
            } completion: {
                guard lift?.id == id else { return }
                lift = nil
                if dismissingViewer { clearViewer() }
            }
        }
    }

    private func trackPreview(_ lift: Lift, asset: PHAsset, in bounds: CGRect, through link: PortalLink, toPhone: Bool) {
        guard !outgoing.isActive, !link.isTransferring, link.canPreviewFiles,
              bounds.width > 0, bounds.height > 0 else { return }
        let isNew = link.localFilePreview?.id != lift.id
        link.trackFilePreview(id: lift.id, pose: heldPose(for: lift, in: bounds, toPhone: toPhone))
        trackStack(lift, primary: asset, through: link)
        if isNew { preparePreview(for: asset, fallback: lift.image, dragID: lift.id, through: link) }
    }

    private func heldPose(for lift: Lift, in bounds: CGRect, toPhone: Bool) -> PortalFilePreview.Pose {
        let size = heldSize(for: lift, in: bounds)
        return .init(center: lift.location, in: bounds, width: size.width, aspect: size.width / size.height,
                     edge: toPhone ? .right : .left, angle: reduceMotion ? 0 : PortalFilePreview.heldAngle)
    }

    private static let pairingCubePreviewImage = Bundle.main.url(forResource: "Portal Cube", withExtension: "png")
        .flatMap { UIImage(contentsOfFile: $0.path)?.cgImage }

    private func previewBitmap(for asset: PHAsset, fallback: UIImage?) -> CGImage? {
        let thumbnail = (fallback ?? photos.cachedThumbnail(for: asset))?.cgImage
        if asset.localIdentifier == pairingCubeAssetID, thumbnail.map(PortalFilePreview.hasAlpha) != true,
           let cube = Self.pairingCubePreviewImage {
            return cube
        }
        return thumbnail
    }

    private func makeQueuedPreview(_ lift: Lift, primary: PHAsset, tracked: PortalFilePreview?,
                                   in bounds: CGRect, toPhone: Bool) -> PortalFilePreview {
        let existing = Dictionary(uniqueKeysWithValues: (tracked?.items ?? []).map { ($0.id, $0) })
        func item(id: UUID, asset: PHAsset, image: UIImage?) -> PortalFilePreview.Item {
            let live = existing[id]?.image ?? (id == lift.id ? tracked?.image : nil)
            let preserveAlpha = asset.isPNG
            let data = live ?? previewBitmap(for: asset, fallback: image).flatMap {
                if preserveAlpha {
                    return PortalFilePreview.artwork(of: $0, pixelLimit: PortalFilePreview.legacyPixelLimit)
                }
                return PortalFilePreview.jpeg(of: $0, pixelLimit: PortalFilePreview.legacyPixelLimit)
            }
            return .init(id: id, name: asset.originalMediaResource?.originalFilename ?? "Photo", isPhoto: true, image: data)
        }
        let first = item(id: lift.id, asset: primary, image: lift.image)
        let items = [first] + lift.stack.map { item(id: $0.id, asset: $0.asset, image: $0.image) }
        return PortalFilePreview(id: lift.id, pose: heldPose(for: lift, in: bounds, toPhone: toPhone), image: first.image, items: items)
    }

    private func trackStack(_ lift: Lift, primary: PHAsset, through link: PortalLink) {
        guard link.supportsBatches, !lift.stack.isEmpty, let current = link.localFilePreview,
              current.id == lift.id, current.items.count != lift.stack.count + 1 else { return }
        let first = PortalFilePreview.Item(id: lift.id, name: primary.originalMediaResource?.originalFilename ?? "Photo",
                                           isPhoto: true, image: current.image)
        let existing = Dictionary(uniqueKeysWithValues: current.items.map { ($0.id, $0) })
        let items = [existing[lift.id] ?? first] + lift.stack.map {
            existing[$0.id] ?? .init(id: $0.id, name: $0.asset.originalMediaResource?.originalFilename ?? "Photo",
                                    isPhoto: true, image: nil)
        }
        link.setFilePreviewItems(items, for: lift.id)
        for item in lift.stack where existing[item.id] == nil {
            preparePreview(for: item.asset, fallback: item.image, dragID: lift.id, through: link, itemID: item.id)
        }
    }

    private func preparePreview(for asset: PHAsset, fallback: UIImage?, dragID: UUID, through link: PortalLink,
                                itemID: UUID? = nil) {
        let fallback = previewBitmap(for: asset, fallback: fallback)
        let pixelLimit = link.previewPixelLimit
        if asset.isPNG {
            if let fallback, PortalFilePreview.hasAlpha(fallback) {
                encodePreview(fallback, dragID: dragID, itemID: itemID, pixelLimit: pixelLimit, through: link, preserveAlpha: true)
            } else {
                _ = PNGPhotoPreview.request(asset, using: photos.images, pixelLimit: pixelLimit, hdr: false, network: false) { result in
                    guard link.localFilePreview?.id == dragID else { return }
                    if case .image(let bitmap) = result {
                        encodePreview(bitmap, dragID: dragID, itemID: itemID, pixelLimit: pixelLimit, through: link, preserveAlpha: true)
                    } else if let fallback {
                        encodePreview(fallback, dragID: dragID, itemID: itemID, pixelLimit: pixelLimit, through: link)
                    }
                }
            }
        } else if let fallback, max(fallback.width, fallback.height) >= pixelLimit {
            encodePreview(fallback, dragID: dragID, itemID: itemID, pixelLimit: pixelLimit, through: link)
        } else {
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .fast
            let side = CGFloat(pixelLimit)
            photos.images.requestImage(for: asset, targetSize: CGSize(width: side, height: side),
                                       contentMode: .aspectFit, options: options) { image, _ in
                guard let cgImage = image?.cgImage ?? fallback else { return }
                Task { @MainActor in
                    guard link.localFilePreview?.id == dragID else { return }
                    encodePreview(cgImage, dragID: dragID, itemID: itemID, pixelLimit: pixelLimit, through: link)
                }
            }
        }
    }

    private func encodePreview(_ image: CGImage, dragID: UUID, itemID: UUID?, pixelLimit: Int, through link: PortalLink,
                               preserveAlpha: Bool = false) {
        Task {
            let data = await Task.detached(priority: .userInitiated) {
                if preserveAlpha { return PortalFilePreview.artwork(of: image, pixelLimit: pixelLimit) }
                return PortalFilePreview.jpeg(of: image, pixelLimit: pixelLimit)
            }.value
            if let itemID {
                link.setFilePreviewItemImage(data, itemID: itemID, for: dragID)
            } else {
                link.setFilePreviewImage(data, for: dragID)
                if link.localFilePreview?.items.first?.id == dragID {
                    link.setFilePreviewItemImage(data, itemID: dragID, for: dragID)
                }
            }
        }
    }

    private func heldSize(for lift: Lift, in bounds: CGRect) -> CGSize {
        PhotoCard.dragSize(of: lift.image?.size ?? lift.source.size, in: bounds.size)
    }

    private func landPreviews(in bounds: CGRect) async {
        guard let first = arrivals.first else { return }
        let arrivalPortal = first.edge == .right ? phone.controls : portal
        let receipt = first.edge == .right && first.localArtworkURL != nil ? nil : arrivalPortal.beginArrival(first.startsAt)
        defer { if let receipt { arrivalPortal.landArrival(receipt, CACurrentMediaTime()) } }
        let batch = arrivals.prefix { $0.startsAt == first.startsAt && $0.edge == first.edge }
        let ids = batch.map { $0.preview.id }
        let assetIDs = Set(batch.filter(\.revealsPhotoInGrid).compactMap(\.assetID))
        let visibleGridBounds = bounds.inset(by: UIEdgeInsets(top: gridInsets.top, left: 0, bottom: gridInsets.bottom, right: 0))
        let lookup = Task { await photos.resolveArrivals(assetIDs) }
        defer { lookup.cancel() }
        let earliest = first.startsAt + 0.12
        do {
            try await Task.sleep(for: .seconds(max(0, earliest - CACurrentMediaTime())))
            // Keep the receipt presentation bounded even if the library is cold,
            // inaccessible, or its change notification never arrives.
            let layoutDeadline = earliest + 0.72
            let thumbnailDeadline = earliest + 0.16
            var frames: [UUID: CGRect] = [:]
            repeat {
                frames = Dictionary(uniqueKeysWithValues: batch.compactMap { arrival in
                    guard let id = arrival.assetID else { return nil }
                    let frame = arrival.revealsPhotoInGrid ? tiles.settledFrame?(id) : tiles.frame(for: id, in: visibleGridBounds)
                    guard let frame else { return nil }
                    return (arrival.preview.id, frame)
                })
                let ready = batch.allSatisfy { arrival in
                    guard let id = arrival.assetID else { return true }
                    if !arrival.revealsPhotoInGrid {
                        // An existing cube only lands in its tile when it is already on screen.
                        return initialFrameReady
                    }
                    guard photos.assets.index(for: id) != nil else {
                        return (photos.authorization != .authorized && photos.authorization != .limited)
                            || CACurrentMediaTime() >= layoutDeadline
                    }
                    guard initialFrameReady, frames[arrival.preview.id] != nil else { return false }
                    return incomingBitmaps[arrival.preview.id] != nil || tiles.image(for: id) != nil
                        || CACurrentMediaTime() >= thumbnailDeadline
                }
                if ready || CACurrentMediaTime() >= layoutDeadline { break }
                try await Task.sleep(for: .milliseconds(16))
            } while true
            guard !Task.isCancelled, arrivals.first?.preview.id == first.preview.id else { return }
            let duration: TimeInterval = reduceMotion ? 0.18 : 0.52
            let start = CACurrentMediaTime()
            landings = Dictionary(uniqueKeysWithValues: batch.map { arrival in
                let frame = frames[arrival.preview.id]
                if let id = arrival.assetID, frame?.intersects(bounds) == true,
                   let bitmap = incomingBitmaps[arrival.preview.id] {
                    tiles.supplyImage(bitmap, for: id)
                }
                let image = arrival.assetID.flatMap { tiles.image(for: $0) }
                let destination = frame.map { PhotoLanding.flightFrame(for: $0, in: bounds) }
                return (arrival.preview.id, PhotoLanding(frame: destination, tileImage: image, startsAt: start, duration: duration))
            })
            if let receipt { arrivalPortal.landArrival(receipt, start + duration) }
            try await Task.sleep(for: .seconds(duration + PhotoLanding.displayFrame))
            guard !Task.isCancelled, arrivals.first?.preview.id == first.preview.id else { return }
            if !reduceMotion && !frames.isEmpty {
                let fade = CACurrentMediaTime() + PhotoLanding.displayFrame
                for id in frames.keys { landings[id]?.fadeStartsAt = fade }
                try await Task.sleep(for: .seconds(PhotoLanding.fadeDuration + 2 * PhotoLanding.displayFrame))
            }
            guard !Task.isCancelled, arrivals.first?.preview.id == first.preview.id else { return }
            arrivals.removeFirst(ids.count)
            landings = [:]
            for id in ids { incomingBitmaps[id] = nil }
        } catch {}
    }

    private func recordIncomingBitmap(id: UUID, image: UIImage) {
        if incomingBitmaps.count >= PortalFilePreview.maxStackItems * 2 {
            let retained = Set(arrivals.map { $0.preview.id })
                .union(link.remoteFilePreview?.items.map(\.id) ?? [])
                .union([link.remoteFilePreview?.id].compactMap { $0 })
            incomingBitmaps = incomingBitmaps.filter { retained.contains($0.key) }
        }
        incomingBitmaps[id] = image
    }

    private func dismissalCard(_ lift: Lift, flight: DismissalFlight, in bounds: CGRect) -> some View {
        TimelineView(.animation) { _ in
            let t = flight.progress(at: CACurrentMediaTime())
            let remaining = 1 - t
            // Delay the pull toward the cell and blend out the release velocity through the turn.
            let landing = t * t * t * t * (15 + t * (10 * t - 24))
            let momentum = CGFloat(flight.trajectoryDuration) * t * remaining * remaining * remaining * (1 + 3 * t)
            let destination = flight.destination
            let size = CGSize(width: lift.source.width + (destination.width - lift.source.width) * landing,
                              height: lift.source.height + (destination.height - lift.source.height) * landing)
            let x = lift.start.x + (destination.midX - lift.start.x) * landing + flight.velocity.width * momentum
            let y = lift.start.y + (destination.midY - lift.start.y) * landing + flight.velocity.height * momentum
            PhotoCard(image: lift.image, size: size, cornerRadius: lift.sourceRadius * (1 - landing),
                      cropped: true, clearBackground: true)
                .rotationEffect(.radians(lift.sourceRotation.radians * Double(1 - landing)))
                .position(x: x - bounds.minX, y: y - bounds.minY)
        }
    }

    private func liftPhotoAsset(_ lift: Lift) -> PHAsset? {
        guard lift.mediaType == .image, lift.dismissalFlight == nil, lift.image?.isHighDynamicRange != true,
              let index = photos.assets.index(for: lift.asset) else { return nil }
        return photos.assets[index]
    }

    private func liftedPhotos(_ lift: Lift, image: UIImage?, in bounds: CGRect) -> some View {
        let castsShadow = lift.stage == .held || lift.stage == .departing
        return ZStack {
            ForEach(Array(lift.stack.enumerated().reversed()), id: \.element.id) { index, item in
                stackedCard(item, index: index + 1, lift: lift, in: bounds)
                    .task(id: item.id) {
                        await Task.yield()
                        guard !Task.isCancelled, self.lift?.id == lift.id, self.lift?.stage == .held,
                              let index = self.lift?.stack.firstIndex(where: { $0.id == item.id }) else { return }
                        withAnimation(spring) { self.lift?.stack[index].joined = true }
                    }
            }
            if let flight = lift.dismissalFlight {
                dismissalCard(lift, flight: flight, in: bounds)
            } else {
                liftedCard(lift, image: lift.stage == .held ? image : lift.image, in: bounds)
            }
        }
        .modifier(PhotoLiftShadow(opacity: castsShadow ? 1 : 0, preservesHDR: image?.isHighDynamicRange == true))
        .opacity(lift.landed ? 0 : 1)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func liftedCard(_ lift: Lift, image: UIImage?, in bounds: CGRect) -> some View {
        let original = lift.stage == .touching
        let returning = lift.stage == .returning
        let departing = lift.stage == .departing
        let consuming = lift.stage == .burning || lift.stage == .confirmingDeletion
        let landing = returning ? lift.destination : nil
        let dropsAway = returning && landing == nil
        let rect = original ? lift.source : landing
        let size = rect?.size ?? heldSize(for: lift, in: bounds)
        let center = rect.map { CGPoint(x: $0.midX, y: $0.midY) } ?? lift.location
        let corner = original ? lift.sourceRadius : PhotoCard.dragCornerRadius(in: size)
        let rotation = original ? lift.sourceRotation : .degrees(landing != nil || reduceMotion ? 0 : PortalFilePreview.heldAngle)
        return PhotoCard(image: image, size: size, cornerRadius: landing == nil ? corner : 0,
                         cropped: true, quickCorners: true, clearBackground: image != nil,
                         held: lift.stage == .held, boostsSDR: false)
            .rotationEffect(rotation)
            .portalHeldMotion(since: lift.stage == .held && !reduceMotion ? lift.startedAt : nil)
            .scaleEffect((departing || consuming) && !reduceMotion ? 0.12 : (dropsAway && !reduceMotion ? 0.80 : 1))
            .opacity(departing || consuming || dropsAway ? 0 : 1)
            .position(x: departing && !reduceMotion ? -32 : center.x - bounds.minX,
                      y: departing && !reduceMotion ? bounds.height / 2 :
                        center.y - bounds.minY + (dropsAway && !reduceMotion ? 48 : 0))
    }

    private func stackedCard(_ item: StackPhoto, index: Int, lift: Lift, in bounds: CGRect) -> some View {
        let returning = lift.stage == .returning
        let departing = lift.stage == .departing
        let consuming = lift.stage == .burning || lift.stage == .confirmingDeletion
        let size = heldSize(for: lift, in: bounds)
        let primary = CGRect(x: lift.location.x - size.width / 2, y: lift.location.y - size.height / 2,
                             width: size.width, height: size.height)
        let stack = PortalFilePreview.stackLayout(for: index,
                                                  in: .init(rect: primary, angle: reduceMotion ? 0 : PortalFilePreview.heldAngle))
        let destination = returning ? item.destination : nil
        let inStack = item.joined && destination == nil
        let frame = destination ?? (inStack ? stack.rect : item.source)
        return PhotoCard(image: item.image, size: frame.size,
                         cornerRadius: inStack ? PhotoCard.dragCornerRadius(in: frame.size) : 0,
                         cropped: true, quickCorners: true, clearBackground: item.image != nil)
            .rotationEffect(.degrees(inStack && !reduceMotion ? stack.angle : 0))
            .portalHeldMotion(since: inStack && lift.stage == .held && !reduceMotion ? item.startedAt : nil, item: index)
            .scaleEffect((departing || consuming) && !reduceMotion ? 0.12 : 1)
            .opacity(departing || consuming || (returning && destination == nil) ? 0 : 1)
            .position(x: departing && !reduceMotion ? -32 : frame.midX - bounds.minX,
                      y: frame.midY - bounds.minY)
    }

    private struct SelectedPhoto {
        let id = UUID()
        let asset: PHAsset
        let thumbnail: UIImage?
    }

    private struct StackPhoto {
        let id = UUID()
        let startedAt = CACurrentMediaTime()
        let asset: PHAsset
        let image: UIImage?
        let source: CGRect
        var joined = false
        var destination: CGRect?
    }

    private struct Lift {
        enum Stage { case touching, held, burning, confirmingDeletion, returning, departing }
        let id = UUID()
        let startedAt = CACurrentMediaTime()
        let asset: String
        let mediaType: PHAssetMediaType
        let image: UIImage?
        let source: CGRect
        let start: CGPoint
        var location: CGPoint
        var hasDragged = false
        var hasAddedToStack = false
        var sourceRotation: Angle = .zero
        var sourceRadius: CGFloat = 0
        var destination: CGRect?
        var stage: Stage = .touching
        var landed = false
        var stack: [StackPhoto] = []
        var bottomPull: CGFloat = 0
        var dismissalFlight: DismissalFlight?

        var burnPrompt: LocalizedStringResource {
            if stack.isEmpty { return mediaType == .video ? "Drop to Burn Video" : "Drop to Burn Photo" }
            let count = stack.count + 1
            if stack.allSatisfy({ $0.asset.mediaType == mediaType }) {
                return mediaType == .video ? "Drop to Burn \(count) Videos" : "Drop to Burn \(count) Photos"
            }
            return "Drop to Burn \(count) Items"
        }
    }

    private struct DismissalFlight {
        let destination: CGRect
        let velocity: CGSize
        let trajectoryDuration: TimeInterval
        let duration: TimeInterval
        let startedAt = CACurrentMediaTime()

        var endsAt: TimeInterval { startedAt + duration }

        init(destination: CGRect, velocity: CGSize, playbackSpeed: Double) {
            self.destination = destination
            let speed = hypot(velocity.width, velocity.height)
            let limit: CGFloat = 2_200
            let scale = limit / max(limit, speed)
            self.velocity = CGSize(width: velocity.width * scale, height: velocity.height * scale)
            // Keep the release velocity's contribution to the path independent of playback speed.
            trajectoryDuration = 0.25 + 0.09 * Double(min(1, speed / limit))
            duration = trajectoryDuration / playbackSpeed
        }

        func progress(at time: TimeInterval) -> CGFloat {
            min(1, max(0, (time - startedAt) / duration))
        }
    }
}

struct PhotoLanding {
    static let displayFrame: TimeInterval = 1.0 / 60
    static let fadeDuration: TimeInterval = 0.12

    let frame: CGRect?
    let tileImage: UIImage?
    let startsAt: TimeInterval
    let duration: TimeInterval
    var fadeStartsAt: TimeInterval?

    func flight(at time: TimeInterval) -> CGFloat {
        let progress = min(1, max(0, (time - startsAt) / duration))
        return progress * progress * (3 - 2 * progress)
    }

    static func flightFrame(for tile: CGRect, in bounds: CGRect) -> CGRect {
        // For distant tiles, the card only needs to fly past the corresponding screen edge.
        let y = min(bounds.maxY + tile.height, max(bounds.minY - tile.height * 2, tile.minY))
        return tile.offsetBy(dx: 0, dy: y - tile.minY)
    }

    static func flightCenter(from start: CGPoint, to end: CGPoint, fraction: CGFloat) -> CGPoint {
        if fraction >= 1 { return end }
        let angle = fraction * .pi / 2
        return CGPoint(x: start.x + (end.x - start.x) * sin(angle),
                       y: start.y + (end.y - start.y) * (1 - cos(angle)))
    }

    func overlayOpacity(at time: TimeInterval) -> Double {
        guard let fadeStartsAt else { return 1 }
        return 1 - min(1, max(0, (time - fadeStartsAt) / Self.fadeDuration))
    }
}

struct PairingCubeFlight {
    let id = UUID()
    let releaseCenter: CGPoint
    let parkingCenter: CGPoint
    let width: CGFloat
    let releaseAngle: Double
    let image: UIImage
    let releasedAt: TimeInterval

    func sample(at time: TimeInterval, reduceMotion: Bool) -> (center: CGPoint, size: CGSize, angle: Double) {
        let elapsed = min(1, max(0, (time - releasedAt) / 0.54))
        let progress = reduceMotion ? 1 : 1 - pow(1 - elapsed, 3)
        let center = PhotoLanding.flightCenter(from: releaseCenter, to: parkingCenter, fraction: progress)
        let artworkWidth = width * (1 - progress * 0.48)
        let size = CGSize(width: artworkWidth, height: artworkWidth * image.size.height / image.size.width)
        let angle = reduceMotion ? 0 : releaseAngle * (1 - progress * 0.70)
        return (center, size, angle)
    }
}

struct FlyingPairingCube: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var parked = false
    let flight: PairingCubeFlight

    var body: some View {
        GeometryReader { geometry in
            let origin = geometry.frame(in: .global).origin
            TimelineView(.animation(paused: reduceMotion || parked)) { _ in
                let pose = flight.sample(at: CACurrentMediaTime(), reduceMotion: reduceMotion)
                Image(uiImage: flight.image)
                    .resizable()
                    .allowedDynamicRange(.high)
                    .scaledToFit()
                    .frame(width: pose.size.width, height: pose.size.height)
                    .rotationEffect(.degrees(pose.angle))
                    .position(x: pose.center.x - origin.x, y: pose.center.y - origin.y)
            }
        }
        .task(id: flight.id) {
            parked = false
            do { try await Task.sleep(for: .seconds(max(0, flight.releasedAt + 0.55 - CACurrentMediaTime()))) }
            catch { return }
            parked = true
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

struct PairingCubeTileReturn {
    let id: UUID
    let image: UIImage
    let center: CGPoint
    let width: CGFloat
    let angle: Double
    let destination: CGRect
    let startedAt = CACurrentMediaTime()
}

struct PairingCubeTileReturnView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let flight: PairingCubeTileReturn
    let bounds: CGRect
    let revealTile: () -> Void
    let finish: () -> Void

    private var duration: TimeInterval { reduceMotion ? 0.15 : 0.31 }

    var body: some View {
        TimelineView(.animation) { _ in
            let elapsed = CACurrentMediaTime() - flight.startedAt
            let progress = CGFloat(min(1, max(0, elapsed / duration)))
            let t = reduceMotion ? 0 : progress * progress * (3 - 2 * progress)
            let target = CGPoint(x: flight.destination.midX, y: flight.destination.midY)
            let center = PhotoLanding.flightCenter(from: flight.center, to: target, fraction: t)
            let height = flight.width * flight.image.size.height / max(1, flight.image.size.width)
            let width = flight.width + (flight.destination.width - flight.width) * t
            let scaleHeight = height + (flight.destination.height - height) * t
            Image(uiImage: flight.image)
                .resizable()
                .scaledToFit()
                .frame(width: width, height: scaleHeight)
                .rotationEffect(.degrees(flight.angle * Double(1 - t)))
                .opacity(reduceMotion ? 1 - progress : max(0, 1 - (elapsed - duration) / PhotoLanding.fadeDuration))
                .position(x: center.x - bounds.minX, y: center.y - bounds.minY)
        }
        .frame(width: bounds.width, height: bounds.height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: flight.id) {
            do {
                try await Task.sleep(for: .seconds(max(0, flight.startedAt + duration - CACurrentMediaTime())))
                revealTile()
                try await Task.sleep(for: .seconds(PhotoLanding.fadeDuration))
                finish()
            } catch { }
        }
        .onDisappear(perform: revealTile)
    }
}

struct PortalPreviewOverlay: View {
    @Environment(\.portalTabActive) private var tabActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var outgoingTransfer: PhoneOutgoingTransfer
    @ObservedObject var remote: PortalLink.RemotePreview
    @State private var stackLead: (id: UUID, size: CGSize)?
    @State private var grab: Grab?
    @State private var returnFlight: ReturnFlight?
    @GestureState private var pulling = false
    let section: PortalLink.FileReception.Destination
    let arrivals: [PortalLink.PreviewArrival]
    var transitArrivals: [PortalLink.PreviewArrival] = []
    var landings: [UUID: PhotoLanding] = [:]
    let bounds: CGRect
    let bottomInset: CGFloat
    let portal: PortalControls
    var edge: PortalFilePreview.Edge = .left
    var pairingCubeFlight: PairingCubeFlight?
    let returnTarget: (UUID) -> (frame: CGRect?, image: UIImage?)
    let returningChanged: (Set<UUID>) -> Void
    let revealReturnedTiles: (Set<UUID>) -> Void
    var onIncomingBitmap: (UUID, UIImage) -> Void = { _, _ in }

    private struct Grab {
        let id: UUID
        let startedAt: TimeInterval
        var offset = CGSize.zero
    }

    private struct ReturnFlight {
        let request: PhoneOutgoingTransfer.Retraction
        let landings: [UUID: PhotoLanding]
    }

    private var retraction: PhoneOutgoingTransfer.Retraction? {
        outgoingTransfer.retraction.flatMap { $0.preview.edge == edge ? $0 : nil }
    }

    var body: some View {
        let cards = self.cards
        let leadID = cards.first?.id
        let sharedSize = stackLead.flatMap { $0.id == leadID ? $0.size : nil }
        let retraction = self.retraction
        let returnFlight = self.returnFlight
        let canPull = tabActive && arrivals.isEmpty && outgoingTransfer.retraction == nil
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: cards.isEmpty)) { _ in
            let now = CACurrentMediaTime()
            let activeLandings = landings.merging(returnFlight?.landings ?? [:]) { _, returned in returned }
            let remainingFlight = cards.map { 1 - (activeLandings[$0.id]?.flight(at: now) ?? 0) }.max() ?? 0
            ZStack {
                ForEach(cards.reversed()) { card in
                    let isReturning = retraction?.itemIDs.contains(card.id) == true
                    let isGrabbed = grab?.id == card.preview.id && card.queuePosition?.departureAt == nil
                    let canCancel = canPull && !card.receiving && card.queuePosition?.departureAt == nil
                        && outgoingTransfer.canCancel(card.preview.id)
                    PortalPreviewCard(preview: card.preview, data: card.image, localArtworkURL: card.localArtworkURL,
                                      cubeFlight: pairingCubeFlight.flatMap { $0.id == card.id ? $0 : nil }, receiving: card.receiving, edge: edge,
                                      stackIndex: card.index, stackSize: card.id == leadID ? nil : sharedSize,
                                      landing: activeLandings[card.id], receiptAt: card.receiptAt, waitingDepth: card.waitingDepth,
                                      section: card.destination ?? section, filename: card.filename,
                                      bounds: bounds, bottomInset: bottomInset, now: now,
                                      queuePosition: card.queuePosition,
                                      returnLayoutTime: isReturning ? retraction?.layoutTime : nil,
                                      heldLayoutTime: isGrabbed ? grab?.startedAt : nil,
                                      pullOffset: isReturning ? retraction?.offset ?? .zero : (isGrabbed ? grab?.offset ?? .zero : .zero),
                                      cancellationGesture: canCancel ? cancelGesture(for: card.preview.id) : nil,
                                      cancelTransfer: { retract(card.preview.id, offset: .zero) },
                                      onIncomingBitmap: { _, image in onIncomingBitmap(card.id, image) },
                                      onIncomingSize: { size in
                                          if card.id == leadID { stackLead = (card.id, size) }
                                      })
                }
            }
            .portalDragShadow(remainingFlight)
        }
        .frame(width: bounds.width, height: bounds.height)
        .clipped()
        .onChange(of: pulling) { _, active in
            if !active { releaseGrab() }
        }
        .task(id: tabActive && retraction?.preview.source == section ? retraction?.id : nil) {
            guard tabActive, let retraction, retraction.preview.source == section else { return }
            await landRetraction(retraction)
        }
        .onDisappear {
            releaseGrab()
            if let returnFlight { finishReturn(returnFlight.request) }
        }
    }

    private var returnDuration: TimeInterval { reduceMotion ? 0.15 : 0.31 }

    private func cancelGesture(for id: UUID) -> AnyGesture<DragGesture.Value> {
        AnyGesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .updating($pulling) { _, active, _ in active = true }
            .onChanged { value in
                if grab == nil { grab = Grab(id: id, startedAt: CACurrentMediaTime()) }
                guard grab?.id == id else { return }
                grab?.offset = value.translation
                portal.trackRetraction(value.location.x, id)
            }
            .onEnded { value in
                if portal.isOutsideFileDropZone(value.location.x) { retract(id, offset: value.translation) }
                releaseGrab()
            })
    }

    private func releaseGrab() {
        guard grab != nil else { return }
        grab = nil
        portal.trackRetraction(nil, nil)
    }

    private func retract(_ id: UUID, offset: CGSize) {
        let group = outgoingCards.filter { $0.preview.id == id && $0.queuePosition?.departureAt == nil }
        let ranks = Dictionary(uniqueKeysWithValues: group.map { ($0.id, $0.queuePosition?.index ?? 0) })
        if outgoingTransfer.retract(id, stackIndices: ranks, offset: offset,
                                   layoutTime: grab?.startedAt ?? CACurrentMediaTime()) {
            grab = nil
            portal.commitRetraction()
        }
    }

    private func landRetraction(_ request: PhoneOutgoingTransfer.Retraction) async {
        var started = false
        defer {
            if started { finishReturn(request) }
        }
        do {
            let deadline = CACurrentMediaTime() + 0.16
            var targets = request.itemIDs.map { ($0, returnTarget($0)) }
            while targets.contains(where: { $0.1.frame == nil }) && CACurrentMediaTime() < deadline {
                try await Task.sleep(for: .milliseconds(16))
                targets = request.itemIDs.map { ($0, returnTarget($0)) }
            }
            guard !Task.isCancelled, outgoingTransfer.retraction?.id == request.id else { return }

            let now = CACurrentMediaTime()
            let landingTime = now + returnDuration
            let destinations = targets.map { id, target in
                (id, PhotoLanding(frame: target.frame, tileImage: target.image,
                                  startsAt: now, duration: returnDuration, fadeStartsAt: landingTime))
            }
            returningChanged(request.itemIDs)
            returnFlight = ReturnFlight(request: request, landings: Dictionary(uniqueKeysWithValues: destinations))
            started = true
            try await Task.sleep(for: .seconds(max(0, landingTime - CACurrentMediaTime())))
            revealReturnedTiles(request.itemIDs)
            try await Task.sleep(for: .seconds(PhotoLanding.fadeDuration))
        } catch { }
    }

    private func finishReturn(_ request: PhoneOutgoingTransfer.Retraction) {
        guard returnFlight?.request.id == request.id else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            returnFlight = nil
            returningChanged([])
            outgoingTransfer.finishRetraction(request.id)
        }
    }

    private var cards: [Card] {
        guard tabActive else { return [] }
        let confirmed = returnFlight == nil ? arrivals + transitArrivals : []
        let arriving = confirmed.enumerated().map { index, arrival in
            Card(id: arrival.preview.id, preview: arrival.preview, receiving: true,
                 index: arrival.stackIndex, image: arrival.preview.image ?? remote.landingImages[arrival.preview.id],
                 filename: arrival.preview.items.first?.name ?? arrival.fileURL?.lastPathComponent,
                 destination: arrival.destination, receiptAt: arrival.startsAt, waitingDepth: index,
                 localArtworkURL: arrival.localArtworkURL)
        }
        let departing = outgoingCards
        if !departing.isEmpty || retraction != nil {
            let returning = retraction.map { makeCards(for: $0.preview, ranks: $0.stackIndices) } ?? []
            let returningIDs = Set(returning.map(\.id))
            return arriving + returning + departing.filter { !returningIDs.contains($0.id) }
        }
        guard let preview = remote.value else { return arriving }
        if preview.items.isEmpty {
            return arriving.isEmpty ? [Card(id: preview.id, preview: preview, receiving: true,
                                            index: 0, image: preview.image)] : arriving
        }
        let arrived = Set(arriving.map(\.id))
        let waiting = preview.items.filter { !arrived.contains($0.id) }
        return arriving + waiting.enumerated().map { index, item in
            Card(id: item.id, preview: preview, receiving: true, index: index,
                 image: item.image ?? (index == 0 ? preview.image : nil), filename: item.name)
        }
    }

    private var outgoingCards: [Card] {
        var result: [Card] = []
        for group in outgoingTransfer.previews where group.edge == edge {
            let ranks = Dictionary(uniqueKeysWithValues: group.visibleItemIDs.enumerated().map { (index, id) in
                (id, result.count + index)
            })
            result += makeCards(for: group, ranks: ranks)
        }
        return result
    }

    private func makeCards(for group: PhoneOutgoingTransfer.Preview, ranks: [UUID: Int]) -> [Card] {
        let items = group.snapshot.items
        if items.isEmpty, let rank = ranks[group.id] {
            let position = OutgoingStackPosition(index: rank, dropIndex: 0, anchor: group.anchorY,
                                                 releasedAt: group.releasedAt, departureAt: group.departures[group.id])
            return [Card(id: group.id, preview: group.snapshot, receiving: false, index: 0,
                         image: group.snapshot.image, destination: group.source, queuePosition: position)]
        }
        return items.enumerated().compactMap { index, item in
            guard let rank = ranks[item.id] else { return nil }
            let position = OutgoingStackPosition(index: rank, dropIndex: index, anchor: group.anchorY,
                                                 releasedAt: group.releasedAt, departureAt: group.departures[item.id])
            return Card(id: item.id, preview: group.snapshot, receiving: false, index: index,
                        image: item.image ?? (index == 0 ? group.snapshot.image : nil),
                        filename: item.name, destination: group.source, queuePosition: position)
        }
    }

    private struct Card: Identifiable {
        let id: UUID
        let preview: PortalFilePreview
        let receiving: Bool
        let index: Int
        let image: Data?
        var filename: String?
        var destination: PortalLink.FileReception.Destination?
        var receiptAt: TimeInterval?
        var waitingDepth = 0
        var localArtworkURL: URL?
        var queuePosition: OutgoingStackPosition?
    }
}

private struct OutgoingStackPosition {
    let index: Int
    let dropIndex: Int
    let anchor: CGFloat
    let releasedAt: TimeInterval
    let departureAt: TimeInterval?

    func departureProgress(at time: TimeInterval) -> CGFloat {
        guard let departureAt else { return 0 }
        return CGFloat(min(1, max(0, (time - departureAt) / PhoneOutgoingTransfer.departureDuration)))
    }

    func layout(for preview: PortalFilePreview, in bounds: CGRect, edge: PortalFilePreview.Edge,
                bottomInset: CGFloat, rank: CGFloat, at time: TimeInterval, animate: Bool) -> PortalFilePreview.Layout {
        let dropped = preview.layout(in: bounds.size, at: edge, receiving: false, time: releasedAt, animate: animate)
        let start = PortalFilePreview.stackLayout(for: dropIndex, in: dropped)
        let width = min(dropped.rect.width, bounds.width * 0.30, bounds.height * 0.40 * preview.pose.aspect)
        let height = width / preview.pose.aspect
        let distance: CGFloat = 16
        let x = edge == .left ? distance : bounds.width - distance
        let minY = height / 2 + 64
        let y = max(minY, min(bounds.height - bottomInset - height / 2 - 64, bounds.height * anchor))
        let park = PortalFilePreview.Layout(
            rect: CGRect(x: x - width / 2, y: y - height / 2, width: width, height: height),
            angle: animate ? (edge == .left ? -5 : 5) : 0)
        let lower = Int(rank)
        let parked = Self.mix(PortalFilePreview.stackLayout(for: lower, in: park),
                              PortalFilePreview.stackLayout(for: lower + 1, in: park), fraction: rank - CGFloat(lower))
        guard animate else { return PortalFilePreview.Layout(rect: parked.rect, angle: 0) }
        let elapsed = CGFloat(min(1, max(0, (time - releasedAt) / PhoneOutgoingTransfer.stackJoinDuration)))
        let joined = Self.mix(start, parked, fraction: 1 - pow(1 - elapsed, 3))
        let departure = departureProgress(at: time)
        guard departure > 0 else { return joined }
        let sink = PortalFilePreview.Layout(
            rect: CGRect(x: edge == .left ? -width * 0.37 : bounds.width + width * 0.12,
                         y: bounds.height * 0.5 - height * 0.10, width: width * 0.25, height: height * 0.20),
            angle: edge == .left ? -12 : 12)
        return Self.mix(joined, sink, fraction: departure * departure)
    }

    private static func mix(_ from: PortalFilePreview.Layout, _ to: PortalFilePreview.Layout,
                            fraction: CGFloat) -> PortalFilePreview.Layout {
        func blend(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * fraction }
        return PortalFilePreview.Layout(rect: CGRect(x: blend(from.rect.minX, to.rect.minX), y: blend(from.rect.minY, to.rect.minY),
                                                     width: blend(from.rect.width, to.rect.width), height: blend(from.rect.height, to.rect.height)),
                                        angle: blend(from.angle, to.angle))
    }
}

private struct PortalPreviewCard: View {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let preview: PortalFilePreview
    let data: Data?
    let localArtworkURL: URL?
    let cubeFlight: PairingCubeFlight?
    let receiving: Bool
    let edge: PortalFilePreview.Edge
    let stackIndex: Int
    let stackSize: CGSize?
    let landing: PhotoLanding?
    let receiptAt: TimeInterval?
    let waitingDepth: Int
    let section: PortalLink.FileReception.Destination
    var filename: String?
    let bounds: CGRect
    let bottomInset: CGFloat
    let now: TimeInterval
    let queuePosition: OutgoingStackPosition?
    let returnLayoutTime: TimeInterval?
    let heldLayoutTime: TimeInterval?
    let pullOffset: CGSize
    let cancellationGesture: AnyGesture<DragGesture.Value>?
    let cancelTransfer: () -> Void
    let onIncomingBitmap: (UUID, UIImage) -> Void
    let onIncomingSize: (CGSize) -> Void

    @State private var bitmap: (data: Data, image: UIImage, readyAt: TimeInterval)?
    @State private var typeIcon: UIImage?
    @State private var localArtwork: UIImage?
    @State private var usesArchiveIcon = false
    @State private var flightStartSize: CGSize?
    @State private var stackShift: (from: CGFloat, startedAt: TimeInterval)?

    private var isMovie: Bool {
        guard let filename, let type = PortalFilePreview.photosMediaType(named: filename) else { return false }
        return type.conforms(to: .movie) || type.conforms(to: .video)
    }

    private var documentIcon: UIImage? {
        PortalFilePreview.documentIcon(named: filename ?? "File")
            ?? UIImage(systemName: "doc.fill")?.withTintColor(.secondaryLabel, renderingMode: .alwaysOriginal)
    }

    var body: some View {
        let matching = bitmap.flatMap { $0.data == data ? $0 : nil }
        // Files uses an iOS document icon for archives even when the Mac supplies its own icon.
        let archiveIcon = usesArchiveIcon ? typeIcon : nil
        let image = cubeFlight?.image ?? localArtwork ?? archiveIcon ?? matching?.image ?? landing?.tileImage ?? typeIcon
        let holdsReleasePose = receiving && section == .photos &&
            (localArtwork != nil || matching?.image.cgImage.map(PortalFilePreview.hasAlpha) == true)
        let dragSize: CGSize
        if section == .photos {
            let dimensions = image?.size ?? CGSize(width: preview.pose.aspect, height: 1)
            dragSize = PhotoCard.dragSize(of: dimensions, in: bounds.size)
        } else {
            dragSize = PortalFileThumbnailView.dragSize(of: image, in: bounds.size)
        }
        // Keep the decoding tasks mounted even before the first bitmap or icon exists.
        return ZStack {
            if let image {
                let time = returnLayoutTime ?? heldLayoutTime ?? landing?.startsAt ?? now
                let base = preview.layout(in: bounds.size, at: edge, receiving: receiving, time: time,
                                          animate: !reduceMotion,
                                          previewSize: receiving ? flightStartSize ?? stackSize ?? dragSize : nil,
                                          dragAngle: receiving && localArtwork == nil ? PortalFilePreview.heldAngle : nil,
                                          holdReleasePose: holdsReleasePose)
                let layout = queuePosition.map {
                    $0.layout(for: preview, in: bounds, edge: edge, bottomInset: bottomInset,
                              rank: stackRank(target: $0.index, at: time), at: time, animate: !reduceMotion)
                } ?? PortalFilePreview.stackLayout(for: stackIndex, in: base)
                let release = cubeFlight?.sample(at: time, reduceMotion: reduceMotion)
                let rect = release.map { pose in
                    CGRect(x: pose.center.x - bounds.minX - pose.size.width / 2,
                           y: pose.center.y - bounds.minY - pose.size.height / 2,
                           width: pose.size.width, height: pose.size.height)
                } ?? (receiving && !reduceMotion && matching != nil && typeIcon == nil && landing == nil
                    ? layout.entering(at: edge, in: bounds.size, elapsed: time - (matching?.readyAt ?? time)) : layout.rect)
                let t = landing?.flight(at: now) ?? 0
                let target = landing?.frame?.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
                let fraction = reduceMotion || (target == nil && section == .photos) ? 0 : t
                let emergence = receiptAt.map { CGFloat(min(1, max(0, (time - $0) / 0.24))) } ?? 0
                let exitDistance = reduceMotion || release != nil || holdsReleasePose
                    ? 0 : (36 + 7 * CGFloat(min(8, waitingDepth))) * emergence * (2 - emergence)
                let start = CGPoint(x: rect.midX + pullOffset.width + (edge == .right ? -exitDistance : exitDistance), y: rect.midY + pullOffset.height)
                let fallbackY = bounds.height - bottomInset - 52 - start.y
                let center = target.map {
                    PhotoLanding.flightCenter(from: start, to: CGPoint(x: $0.midX, y: $0.midY), fraction: fraction)
                } ?? (returnLayoutTime == nil
                    ? CGPoint(x: start.x + (bounds.width * 0.5 - start.x) * fraction,
                              y: start.y + fallbackY * fraction - min(46, abs(fallbackY) * 0.12) * sin(.pi * fraction))
                    : start)
                let destinationSize = target?.size ?? (returnLayoutTime == nil ? CGSize(width: 44, height: 44) : rect.size)
                let width = rect.width + (destinationSize.width - rect.width) * fraction
                let height = rect.height + (destinationSize.height - rect.height) * fraction
                let fade = target == nil || reduceMotion ? 1 - t : landing?.overlayOpacity(at: now) ?? 1
                let departure = queuePosition?.departureProgress(at: now) ?? 0
                let departureOpacity = reduceMotion ? 1 - departure : min(1, (1 - departure) * 4)
                let corner = PhotoCard.dragCornerRadius(in: rect.size) * (target == nil ? 1 : 1 - fraction)
                let size = CGSize(width: width, height: height)
                let tileImage = landing?.tileImage
                let blend = target != nil && tileImage != nil && image !== tileImage
                    ? min(1, max(0, (fraction - 0.76) / 0.24)) : 0

                let card = Group {
                    if release != nil, blend < 1 {
                        Image(uiImage: image)
                            .resizable()
                            .allowedDynamicRange(.high)
                            .scaledToFit()
                            .frame(width: size.width, height: size.height)
                    } else {
                        artwork(blend == 1 ? tileImage : image, size: size, corner: corner)
                    }
                }.overlay {
                        if blend > 0 && blend < 1, let tileImage {
                            artwork(tileImage, size: size, corner: corner).opacity(blend)
                        }
                    }
                card
                    .rotationEffect(.degrees(reduceMotion ? 0 : (release?.angle ?? layout.angle) * (1 - fraction)))
                    .opacity(fade * departureOpacity)
                    .position(center)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                if let cancellationGesture {
                    let clipWidth: CGFloat = 44
                    let seam = CGRect(x: edge == .left ? 0 : bounds.width - clipWidth, y: 0,
                                      width: clipWidth, height: bounds.height)
                    let touchArea = CGRect(x: center.x - pullOffset.width - size.width / 2,
                                           y: center.y - pullOffset.height - size.height / 2,
                                           width: size.width, height: size.height)
                        .intersection(seam)
                    if !touchArea.isNull {
                        Color.clear
                            .frame(width: touchArea.width, height: touchArea.height)
                            .contentShape(Rectangle())
                            .gesture(cancellationGesture)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Outgoing file preview")
                            .accessibilityValue(filename ?? "")
                            .accessibilityAction(named: Text("Cancel transfer"), cancelTransfer)
                            .position(x: touchArea.midX, y: touchArea.midY)
                    }
                }
            }
        }
        .frame(width: bounds.width, height: bounds.height)
        .task(id: localArtworkURL) {
            guard let localArtworkURL, let image = UIImage(contentsOfFile: localArtworkURL.path) else { return }
            localArtwork = image
            onIncomingBitmap(preview.id, image)
        }
        .task(id: filename) {
            guard localArtworkURL == nil else { return }
            let type = filename.flatMap { UTType(filenameExtension: ($0 as NSString).pathExtension) }
            usesArchiveIcon = receiving && section == .files && type?.conforms(to: .archive) == true
            if data == nil || usesArchiveIcon { typeIcon = documentIcon }
            if usesArchiveIcon, let type {
                // The type and display scale determine the native archive icon even before the file arrives.
                let url = URL.temporaryDirectory.appending(path: "File").appendingPathExtension(for: type)
                let native = await PortalFilePreview.systemDocumentIcon(at: url, contentType: type, scale: displayScale)
                if !Task.isCancelled, let native { typeIcon = native }
            }
        }
        .task(id: data) {
            guard let data, bitmap?.data != data else { return }
            let decoded = await Task.detached(priority: .userInitiated) { PortalFilePreview.decode(data) }.value
            guard !Task.isCancelled else { return }
            guard let decoded else {
                typeIcon = documentIcon
                return
            }
            let image = UIImage(cgImage: decoded)
            bitmap = (data, image, CACurrentMediaTime())
            // Movie frames are JPEG. A transparent native fallback is artwork for the drag only.
            if receiving, !isMovie || !PortalFilePreview.hasAlpha(decoded) { onIncomingBitmap(preview.id, image) }
        }
        .onChange(of: dragSize, initial: true) { _, size in
            // The local lift bases the size and offsets of every stacked item on the lead card.
            if receiving, landing == nil { onIncomingSize(size) }
        }
        .onChange(of: landing?.startsAt, initial: true) { _, start in
            // Late artwork can crossfade during flight without moving its starting point.
            flightStartSize = start == nil ? nil : stackSize ?? dragSize
        }
        .onChange(of: queuePosition?.index) { old, new in
            guard let old, new != nil else { return }
            let time = CACurrentMediaTime()
            stackShift = (stackRank(target: old, at: time), time)
        }
    }

    private func stackRank(target: Int, at time: TimeInterval) -> CGFloat {
        guard !reduceMotion, let stackShift else { return CGFloat(target) }
        let t = CGFloat(min(1, max(0, (time - stackShift.startedAt) / 0.19)))
        return stackShift.from + (CGFloat(target) - stackShift.from) * t * (3 - 2 * t)
    }

    @ViewBuilder private func artwork(_ image: UIImage?, size: CGSize, corner: CGFloat) -> some View {
        if section == .files {
            PortalFileThumbnailView(image: image, symbol: "doc")
                .frame(width: size.width, height: size.height)
        } else {
            PhotoCard(image: image, size: size, cornerRadius: corner, cropped: image !== typeIcon, clearBackground: true,
                      held: localArtworkURL != nil, boostsSDR: localArtworkURL == nil)
        }
    }
}

private struct Viewer {
    let id: UUID
    let assets: PhotoAssets
    let index: Int
    let asset: PHAsset
    let placeholder: UIImage?
    let opening: ViewerOpening?
    let pages = NSMapTable<NSString, ViewerPhoto.Canvas>.strongToWeakObjects()
}

@MainActor private final class ViewerOpening {
    static let standardDuration: TimeInterval = 0.36

    let source: CGRect
    let image: UIImage
    let duration: TimeInterval
    let start: () -> Void
    let finish: () -> Void
    var started = false

    init(source: CGRect, image: UIImage, duration: TimeInterval,
         start: @escaping () -> Void, finish: @escaping () -> Void) {
        self.source = source
        self.image = image
        self.duration = duration
        self.start = start
        self.finish = finish
    }
}

private struct GalleryVideoPlayer: View {
    let asset: PHAsset
    let images: PHImageManager
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var request: PHImageRequestID?
    @State private var generation = UUID()
    @State private var failed = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if let player { VideoPlayer(player: player) }
                else if failed { Text("Couldn’t load this video.") }
                else { ProgressView() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Button("Done") { dismiss() }
                .padding()
        }
        .background(.black)
        .preferredColorScheme(.dark)
        .onAppear {
            let token = generation
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            request = images.requestPlayerItem(forVideo: asset, options: options) { item, _ in
                Task { @MainActor in
                    guard token == generation else { return }
                    guard let item else { failed = true; return }
                    let ready = AVPlayer(playerItem: item)
                    player = ready
                    ready.play()
                }
            }
        }
        .onDisappear {
            generation = UUID()
            if let request { images.cancelImageRequest(request) }
            player?.pause()
        }
    }
}

private struct ViewerMotion: Equatable {
    let offset: CGSize
    let scale: CGFloat
    let rotation: Angle
    let cornerRadius: CGFloat

    static func scaledTranslation(_ translation: CGSize) -> CGSize {
        CGSize(width: translation.width * 0.86, height: translation.height * 0.82)
    }
}

@Observable private final class ViewerPagePresentation {
    var motion: ViewerMotion
    var hidesPhotos: Bool

    init(motion: ViewerMotion, hidesPhotos: Bool) {
        self.motion = motion
        self.hidesPhotos = hidesPhotos
    }
}

private struct PhotoViewer: UIViewControllerRepresentable {
    let photos: PortalPhotos
    let viewer: Viewer
    let motion: ViewerMotion
    let hidesPhotos: Bool
    let passesTouchesToGrid: Bool
    let canSelect: () -> Bool
    let drag: (PhotoGestureEvent, PHAsset, UIImage?, CGRect) -> Void
    let dismiss: (PhotoGestureEvent) -> Void
    let tap: (PHAsset) -> Void
    let send: (PHAsset) -> Void
    let didPage: (PHAsset) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(source: self) }

    func makeUIViewController(context: Context) -> Container {
        let pager = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal,
                                         options: [.interPageSpacing: NSNumber(value: 10)])
        pager.view.backgroundColor = .clear
        pager.dataSource = context.coordinator
        pager.delegate = context.coordinator
        pager.setViewControllers([context.coordinator.page(at: viewer.index)], direction: .forward, animated: false)
        return Container(pager: pager)
    }

    func updateUIViewController(_ controller: Container, context: Context) {
        let coordinator = context.coordinator
        coordinator.source = self
        controller.surface.passesTouchesToGrid = passesTouchesToGrid
        withTransaction(context.transaction) {
            if coordinator.presentation.motion != motion { coordinator.presentation.motion = motion }
            if coordinator.presentation.hidesPhotos != hidesPhotos { coordinator.presentation.hidesPhotos = hidesPhotos }
        }
    }

    final class Container: UIViewController {
        let surface = TouchSurface()
        private let pager: UIPageViewController

        init(pager: UIPageViewController) {
            self.pager = pager
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("Use init(pager:)") }

        override func loadView() {
            view = surface
            addChild(pager)
            pager.view.frame = surface.bounds
            pager.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            surface.addSubview(pager.view)
            pager.didMove(toParent: self)
        }

        final class TouchSurface: UIView {
            var passesTouchesToGrid = false

            // UIKit keeps the first touch with its original recognizer until it ends.
            override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
                passesTouchesToGrid ? nil : super.hitTest(point, with: event)
            }
        }
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var source: PhotoViewer
        let presentation: ViewerPagePresentation

        init(source: PhotoViewer) {
            self.source = source
            presentation = ViewerPagePresentation(motion: source.motion, hidesPhotos: source.hidesPhotos)
        }

        func pageViewController(_ controller: UIPageViewController,
                                viewControllerBefore current: UIViewController) -> UIViewController? {
            guard let index = (current as? PageController)?.index, index > source.viewer.assets.startIndex else { return nil }
            return page(at: index - 1)
        }

        func pageViewController(_ controller: UIPageViewController,
                                viewControllerAfter current: UIViewController) -> UIViewController? {
            guard let index = (current as? PageController)?.index, index + 1 < source.viewer.assets.endIndex else { return nil }
            return page(at: index + 1)
        }

        func pageViewController(_ controller: UIPageViewController, didFinishAnimating finished: Bool,
                                previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            guard completed, let page = controller.viewControllers?.first as? PageController else { return }
            source.didPage(page.rootView.asset)
        }

        func page(at index: Int) -> UIViewController {
            let viewer = source.viewer
            let asset = index == viewer.index ? viewer.asset : viewer.assets[index]
            let page = PhotoPage(photos: source.photos, asset: asset, presentation: presentation,
                                 placeholder: index == viewer.index ? viewer.placeholder : nil,
                                 opening: index == viewer.index ? viewer.opening : nil,
                                 pages: viewer.pages,
                                 canSelect: { [weak self] in self?.source.canSelect() == true },
                                 drag: { [weak self] in self?.source.drag($0, $1, $2, $3) },
                                 dismiss: { [weak self] in self?.source.dismiss($0) },
                                 tap: { [weak self] in self?.source.tap(asset) },
                                 send: { [weak self] in self?.source.send(asset) })
            return PageController(index: index, page: page)
        }
    }

    private final class PageController: UIHostingController<PhotoPage> {
        let index: Int

        init(index: Int, page: PhotoPage) {
            self.index = index
            super.init(rootView: page)
            safeAreaRegions = []
            view.backgroundColor = .clear
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("Use init(index:page:)") }
    }
}

private struct PhotoPage: View {
    let photos: PortalPhotos
    let asset: PHAsset
    let presentation: ViewerPagePresentation
    let placeholder: UIImage?
    let opening: ViewerOpening?
    let pages: NSMapTable<NSString, ViewerPhoto.Canvas>
    let canSelect: () -> Bool
    let drag: (PhotoGestureEvent, PHAsset, UIImage?, CGRect) -> Void
    let dismiss: (PhotoGestureEvent) -> Void
    let tap: () -> Void
    let send: () -> Void

    var body: some View {
        GeometryReader { geometry in
            let motion = presentation.motion
            let size = asset.fitted(in: geometry.size)
            let rect = CGRect(x: (geometry.size.width - size.width) / 2,
                              y: (geometry.size.height - size.height) / 2,
                              width: size.width, height: size.height)
            let global = geometry.frame(in: .global)
            let globalRect = rect.offsetBy(dx: global.minX, dy: global.minY)
            LoadedPhoto(photos: photos, asset: asset, size: size, placeholder: placeholder) { image in
                ViewerPhoto(image: image, rect: globalRect, cornerRadius: motion.cornerRadius, opening: opening) { canvas in
                    let key = asset.localIdentifier as NSString
                    if pages.object(forKey: key) !== canvas { pages.setObject(canvas, forKey: key) }
                }
                .frame(width: size.width, height: size.height)
                .opacity(presentation.hidesPhotos ? 0 : 1)
                .scaleEffect(motion.scale)
                .rotationEffect(motion.rotation)
                .offset(motion.offset)
                .accessibilityElement()
                .accessibilityLabel(asset.photoLabel)
                .accessibilityAddTraits(.isImage)
                .accessibilityAction(.default, tap)
                .accessibilityAction(named: Text("Send to Mac"), send)
                .position(x: rect.midX, y: rect.midY)
                .frame(width: geometry.size.width, height: geometry.size.height)
                .overlay {
                    PhotoTouches(tap: tap, dismiss: dismiss, canTap: canSelect, canHold: { canSelect() && rect.contains($0) }) {
                        drag($0, asset, image, globalRect)
                    }
                }
            }
        }
    }
}

private struct ViewerPhoto: UIViewRepresentable {
    let image: UIImage?
    let rect: CGRect
    let cornerRadius: CGFloat
    let opening: ViewerOpening?
    let register: (Canvas) -> Void

    func makeUIView(context: Context) -> Canvas { Canvas() }

    func updateUIView(_ view: Canvas, context: Context) {
        register(view)
        view.configure(image: image, rect: rect, cornerRadius: cornerRadius, opening: opening)
    }

    final class Canvas: UIView {
        private let crop = UIView()
        private let photo = UIImageView()
        private var pendingImage: UIImage?
        private var opening: ViewerOpening?
        private var destination = CGRect.zero
        private var zooming = false
        private var appliedRadius: CGFloat = 0

        var currentImage: UIImage? { photo.image }

        init() {
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            crop.clipsToBounds = true
            crop.layer.cornerCurve = .continuous
            photo.contentMode = .scaleToFill
            photo.preferredImageDynamicRange = .high
            crop.addSubview(photo)
            addSubview(crop)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("Use init()") }

        func configure(image: UIImage?, rect: CGRect, cornerRadius: CGFloat, opening: ViewerOpening?) {
            pendingImage = image
            destination = CGRect(origin: .zero, size: rect.size)
            guard !zooming else { return }
            if let opening, !opening.started, !rect.isEmpty {
                let source = opening.source.offsetBy(dx: -rect.minX, dy: -rect.minY)
                let scale = max(source.width / rect.width, source.height / rect.height)
                let size = CGSize(width: rect.width * scale, height: rect.height * scale)
                crop.frame = source
                photo.frame = CGRect(x: (source.width - size.width) / 2,
                                     y: size.height > size.width ? 0 : (source.height - size.height) / 2,
                                     width: size.width, height: size.height)
                photo.image = opening.image
                self.opening = opening
                startZoomIfVisible()
                return
            }
            applyDestination()
            setImage(image)
            if appliedRadius != cornerRadius {
                appliedRadius = cornerRadius
                UIView.animate(withDuration: 0.12, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
                    self.crop.layer.cornerRadius = cornerRadius
                }
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            startZoomIfVisible()
        }

        private func startZoomIfVisible() {
            guard window != nil, !zooming, let opening, !opening.started else { return }
            opening.started = true
            zooming = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                opening.start()
                UIView.animate(withDuration: opening.duration, delay: 0,
                               options: [.curveEaseInOut, .beginFromCurrentState]) {
                    self.applyDestination()
                } completion: { _ in
                    self.zooming = false
                    self.opening = nil
                    self.applyDestination()
                    opening.finish()
                    self.setImage(self.pendingImage)
                }
            }
        }

        private func applyDestination() {
            crop.frame = destination
            photo.frame = crop.bounds
        }

        private func setImage(_ image: UIImage?) {
            guard photo.image !== image else { return }
            if photo.image != nil, let image, !image.isHighDynamicRange {
                UIView.transition(with: photo, duration: 0.15,
                                  options: [.transitionCrossDissolve, .allowUserInteraction]) {
                    self.photo.image = image
                }
            } else {
                photo.image = image
            }
        }
    }
}

struct MacConnectionBadge: View {
    static let diameter: CGFloat = 44
    @Environment(\.openURL) private var openURL
    @ObservedObject var link: PortalLink
    @ObservedObject var phoneLink: PortalLink
    let openPairing: () -> Void
    let openPhonePairing: () -> Void
    let closePairing: (() -> Void)?

    var body: some View {
        glassControl
            .alert("Mac portal", isPresented: Binding(
                get: { closePairing == nil && !link.needsPairing && link.status != .pairing && link.issue != nil },
                set: { if !$0 { link.clearIssue() } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(link.issue ?? "")
            }
    }

    @ViewBuilder private var glassControl: some View {
        if #available(iOS 26, *) {
            control.glassEffect(.regular.interactive(), in: Circle())
        } else {
            control.background(.regularMaterial, in: Circle())
        }
    }

    private var control: some View {
        ZStack {
            if let closePairing {
                Button(action: closePairing) {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: Self.diameter, height: Self.diameter)
                        .contentShape(Circle())
                }
                .accessibilityLabel("Close portal setup")
                .transition(.identity)
            } else if link.needsPairing && phoneLink.needsPairing {
                Button(action: openPairing) { connectionLabel }
                    .accessibilityLabel("Portals")
                    .accessibilityHint("Shows the pairing cube")
                    .transition(.identity)
            } else {
                menu
                    .accessibilityLabel("Portals")
                    .transition(.identity)
            }
        }
        .buttonStyle(.plain)
        .frame(width: Self.diameter, height: Self.diameter)
        .contentShape(Circle())
    }

    private var menu: some View {
        let macTitle = statusTitle(for: link, defaultName: "Mac")
        let phoneTitle = statusTitle(for: phoneLink, defaultName: "iPhone")
        return Menu {
            if link.needsPairing {
                connectButton(macTitle, action: openPairing)
            } else {
                Menu(macTitle) {
                    Button("Forget Mac", role: .destructive, action: link.forget)
                }
                if let value = Bundle.main.object(forInfoDictionaryKey: "PortalWebPushSetupURL") as? String,
                   let page = URL(string: value), page.scheme == "https", page.host != nil,
                   page.user == nil, page.password == nil, page.query == nil, page.fragment == nil,
                   URLComponents(url: page, resolvingAgainstBaseURL: false)?.percentEncodedPath.hasSuffix("/") == true {
                    Button { openURL(page) } label: {
                        Label("Set Up Notifications", systemImage: "bell")
                    }
                }
            }
            if phoneLink.needsPairing {
                connectButton(phoneTitle, action: openPhonePairing)
            } else {
                Menu(phoneTitle) {
                    Button("Forget iPhone", role: .destructive, action: phoneLink.forget)
                }
            }
        } label: {
            connectionLabel
        }
        .menuIndicator(.hidden)
        .menuOrder(.fixed)
    }

    private var connectionLabel: some View {
        ConnectionGlyph(macStatus: link.status, phoneStatus: phoneLink.status)
            .frame(width: 33, height: 30)
            .frame(width: Self.diameter, height: Self.diameter)
            .contentShape(Circle())
    }

    private func statusTitle(for link: PortalLink, defaultName: String) -> LocalizedStringKey {
        let name = link.needsPairing ? defaultName : link.peerDisplayName ?? defaultName
        switch link.status {
        case .unpaired: return "\(name): Not paired"
        case .pairing: return "\(name): Connecting…"
        case .disconnected: return "\(name): Searching…"
        case .connected where link.isTransferring: return "\(name): Transferring…"
        case .connected: return "\(name): Ready"
        }
    }

    private func connectButton(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label {
                Text(title)
            } icon: {
                Image("PortalCubeMenuGlyph").renderingMode(.template)
            }
        }
    }
}

private struct ConnectionGlyph: View {
    let macStatus: PortalLink.Status
    let phoneStatus: PortalLink.Status
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var motion = PortalStatusGlyph.Motion()

    private var searching: Bool {
        guard macStatus != .connected, phoneStatus != .connected else { return false }
        return [macStatus, phoneStatus].contains {
            PortalStatusGlyph.Mode($0, searchesWhenOffline: true) == .searching
        }
    }

    var body: some View {
        Group {
            if searching {
                let now = CACurrentMediaTime()
                let current = searchingMotion(at: now)
                if reduceMotion {
                    glyph(current.frame(at: now, reduceMotion: true))
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 60)) { _ in
                        glyph(current.frame(at: CACurrentMediaTime()))
                    }
                }
            } else {
                glyph(.connections(mac: macStatus == .connected, phone: phoneStatus == .connected))
            }
        }
        .onChange(of: searching, initial: true) { _, active in
            motion.update(active ? .searching : .idle, at: CACurrentMediaTime(), reduceMotion: reduceMotion)
        }
    }

    private func searchingMotion(at now: TimeInterval) -> PortalStatusGlyph.Motion {
        var current = motion
        current.update(.searching, at: now, reduceMotion: reduceMotion)
        return current
    }

    private func glyph(_ frame: PortalStatusGlyph.Frame) -> some View {
        Rectangle()
            .fill(.primary)
            .mask {
                Canvas { graphics, size in
                    graphics.withCGContext {
                        PortalStatusGlyph.draw(frame, in: $0, size: size, verticalPadding: 1.5)
                    }
                }
            }
    }
}

private struct PhotoSelectionButton: View {
    let number: Int?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(number == nil ? Color.black.opacity(0.18) : Color(uiColor: .systemBlue))
                if let number {
                    Text(number, format: .number)
                        .font(.system(size: 17, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white)
                } else {
                    Circle().strokeBorder(.white, lineWidth: 2)
                }
            }
            .frame(width: 32, height: 32)
            .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(number == nil ? Text("Select photo") : Text("Deselect photo"))
        .accessibilityValue(number.map { Text("Selection \($0)") } ?? Text(""))
        .accessibilityAddTraits(number == nil ? [] : .isSelected)
    }
}
