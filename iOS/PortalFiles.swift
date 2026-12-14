import CryptoKit
import ImageIO
import QuickLook
import QuickLookThumbnailing
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

struct PortalFiles: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.portalTabActive) private var tabActive
    @EnvironmentObject private var outgoing: PhoneOutgoingTransfer
    @ObservedObject var link: PortalLink
    @State private var showingImporter = false
    @State private var importing = false
    @State private var previewURL: URL?
    @State private var previewLease: PortalFilePreviewLease?
    @State private var previewTask: Task<Void, Never>?
    @State private var refreshing: UUID?
    @State private var scrollToLatest = UUID()
    @State private var selectedFile: PortalFileEntry.ID?
    @State private var initialGridShown = false
    @State private var initialWaitExpired = false
    @State private var reflow: UUID?
    @State private var iconFrames: [PortalFileEntry.ID: CGRect] = [:]
    @State private var cellFrames: [PortalFileEntry.ID: CGRect] = [:]
    @State private var lastRowHeights: [PortalFileEntry.ID: CGFloat] = [:]
    @State private var thumbnailRevision = 0
    @State private var thumbnails: [PortalFileEntry.ID: PortalFileThumbnail] = [:]
    @State private var landings: [UUID: PhotoLanding] = [:]
    @State private var completedArrivals: Set<UUID> = []
    @State private var concealedFiles: Set<PortalFileEntry.ID> = []
    @State private var lift: Lift?
    @State private var releasedTiles: [UUID: PortalFileEntry.ID] = [:]
    @State private var pairingCubeReturn: PairingCubeTileReturn?
    @State private var returningIDs: Set<UUID> = []
    private var returningTransfer: Bool { !returningIDs.isEmpty }
    @State private var trashPull: CGFloat = 0
    @State private var trashing: Set<PortalFileEntry.ID> = []
    @State private var pendingTrash: PendingTrash?
    @State private var pendingTrashTask: Task<Void, Never>?
    @State private var visibleUnburnBatch: UUID?

    let safeArea: EdgeInsets
    let portal: PortalControls
    let effects: PortalEffects
    let phone: PhonePortalRoute
    let phoneEffects: PortalEffects
    @State private var dragToPhone = false

    private var dragLink: PortalLink { dragToPhone ? phone.link : link }
    private var dragPortal: PortalControls { dragToPhone ? phone.controls : portal }

    let arrivals: [PortalLink.PreviewArrival]
    var transitArrivals: [PortalLink.PreviewArrival] = []
    var pairingCubeFlight: PairingCubeFlight?
    let reselectToken: UUID?
    let isPairingCube: (PortalFileEntry.ID) -> Bool
    let connectWithCube: (PairingCubeSide, PortalFilePreview.Pose, Double, PairingCubeDragSource?) -> Bool
    let warmPairingDiscovery: () -> Void
    let trackPairingPreview: (PairingCubeSide?, Double, PortalFilePreview.Pose?) -> Void
    let captionHeight: CGFloat
    @Binding var loadedEntries: [PortalFileEntry]?
    @Binding var issue: String?
    @Binding var dragUsesFooter: Bool
    var onLandingComplete: ([UUID]) -> Void = { _ in }

    private static let bottom = "entries-files-bottom"
    private static let previewWait: Duration = .milliseconds(250)

    private var entries: [PortalFileEntry] {
        let hidden = trashing.union(pendingTrash?.ids ?? [])
        return (loadedEntries ?? []).filter { !hidden.contains($0.id) }
    }
    private var fileArrivals: [PortalLink.PreviewArrival] { arrivals.filter { $0.fileURL != nil } }
    private var canLift: Bool {
        lift == nil && !returningTransfer && trashing.isEmpty && !importing &&
            (!link.isTransferring || outgoing.isSending(through: link)) &&
            (!phone.link.isTransferring || outgoing.isSending(through: phone.link))
    }
    private var showsTrash: Bool { lift?.consuming == true || trashPull > CGFloat(PortalAppearance.approachStart) }
    private var liftedFiles: Set<PortalFileEntry.ID> {
        let held = lift?.landed == false ? lift?.items.map { $0.file.id } ?? [] : []
        return Set(held).union(releasedTiles.values)
    }

    var body: some View {
        GeometryReader { screen in
            let bounds = screen.frame(in: .global)
            let grid = GridLayout(width: bounds.width, captionHeight: captionHeight)
            let viewportHeight = bounds.height - safeArea.top - safeArea.bottom - PortalFooterAction.reservedHeight
            let recoveryInset = safeArea.bottom + PortalFooterAction.reservedHeight + PortalFooterAction.toastSpacing
            let initialKeys = initialGridShown ? [] : grid.initialKeys(in: entries, height: viewportHeight, scale: displayScale)
            let showGrid = loadedEntries != nil && (initialGridShown || initialWaitExpired ||
                initialKeys.allSatisfy { thumbnail(for: $0.file) != nil })
            ZStack {
                Color(uiColor: .systemGroupedBackground)
                fileGrid(in: bounds, layout: grid, shown: showGrid && tabActive)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.2)) { content in
                        content.opacity(showGrid ? 1 : 0)
                    }
                    .animation(nil, value: lift?.landed == true)
                    .allowsHitTesting(showGrid)
                    .accessibilityHidden(!showGrid)
                if !showGrid && initialWaitExpired {
                    ProgressView()
                        .padding(.top, safeArea.top)
                        .padding(.bottom, safeArea.bottom + PortalFooterAction.reservedHeight)
                }
                effects.zIndex(effects.isBottom ? 1 : 0)
                phoneEffects
                PortalPreviewOverlay(remote: link.remotePreview, section: .files,
                                     arrivals: fileArrivals.filter { $0.edge == .left && !completedArrivals.contains($0.preview.id) },
                                     transitArrivals: transitArrivals.filter { $0.edge == .left },
                                     landings: landings, bounds: bounds, bottomInset: safeArea.bottom,
                                     portal: portal, pairingCubeFlight: pairingCubeFlight, returnTarget: { id in
                                         guard let file = releasedTiles[id] else { return (nil, nil) }
                                         let frame = iconFrames[file].flatMap { bounds.intersects($0) ? $0 : nil }
                                         return (frame, thumbnails[file]?.image)
                                     }, returningChanged: { returningIDs = $0 },
                                     revealReturnedTiles: revealReleasedTiles)
                PortalPreviewOverlay(remote: phone.link.remotePreview, section: .files,
                                     arrivals: fileArrivals.filter { $0.edge == .right && !completedArrivals.contains($0.preview.id) },
                                     transitArrivals: transitArrivals.filter { $0.edge == .right },
                                     landings: landings, bounds: bounds, bottomInset: safeArea.bottom,
                                     portal: phone.controls, edge: .right, pairingCubeFlight: pairingCubeFlight, returnTarget: { id in
                                         guard let file = releasedTiles[id] else { return (nil, nil) }
                                         let frame = iconFrames[file].flatMap { bounds.intersects($0) ? $0 : nil }
                                         return (frame, thumbnails[file]?.image)
                                     }, returningChanged: { returningIDs = $0 },
                                     revealReturnedTiles: revealReleasedTiles)
                if let pairingCubeReturn {
                    PairingCubeTileReturnView(flight: pairingCubeReturn, bounds: bounds,
                                              revealTile: { revealReleasedTiles([pairingCubeReturn.id]) },
                                              finish: { self.pairingCubeReturn = nil })
                }
                let count = lift?.items.count ?? 1
                effects.bottomPrompt(count == 1 ? "Drop to Burn File" : "Drop to Burn \(count) Files",
                                     held: lift?.consuming == false)
                if let lift {
                    ZStack {
                        ForEach(Array(lift.stack.enumerated().reversed()), id: \.element.id) { index, member in
                            stackedCard(member, index: index + 1, in: lift, within: bounds)
                                .task {
                                    await Task.yield()
                                    guard !Task.isCancelled, self.lift?.id == lift.id, self.lift?.returning == false,
                                          let index = self.lift?.stack.firstIndex(where: { $0.id == member.id }) else { return }
                                    withAnimation(.snappy(duration: 0.24)) { self.lift?.stack[index].joined = true }
                                }
                        }
                        liftedCard(lift, within: bounds)
                    }
                    .portalDragShadow(lift.expanded && !lift.consuming ? 1 : 0)
                    .opacity(lift.landed ? 0 : 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .bottom) {
                PortalChooseFileButton(importing: importing) { showingImporter = true }
                    .disabled(importing || outgoing.isActive || returningTransfer || !trashing.isEmpty)
                    .allowsHitTesting(lift == nil)
                    .padding(.bottom, safeArea.bottom)
                    .modifier(PortalBurnFooter(hidden: effects.bottomUsesFooter || (showsTrash && lift != nil)))
            }
            .overlay(alignment: .bottom) {
                if !reduceMotion {
                    PortalRecoveryPlume(cue: tabActive ? pendingTrash?.cue : nil, bottomInset: recoveryInset)
                }
            }
            .overlay(alignment: .bottom) {
                if let pendingTrash, pendingTrash.id == visibleUnburnBatch, tabActive {
                    TimelineView(.animation) { _ in
                        let remaining = max(0, pendingTrash.deadline - CACurrentMediaTime())
                        PortalUnburnButton(progress: min(1, remaining / PendingTrash.duration),
                                           seconds: Int(ceil(remaining))) {
                            restorePendingTrash(pendingTrash)
                        }
                        .allowsHitTesting(remaining > 0 && lift == nil)
                        .accessibilityHidden(remaining <= 0 || lift != nil)
                    }
                    .padding(.bottom, recoveryInset)
                    .transition(PortalRecoveryCue.transition(bottomInset: recoveryInset, reduceMotion: reduceMotion))
                }
            }
            .clipped()
            .task(id: initialKeys) {
                await PortalFileThumbnail.prepare(initialKeys) { result in
                    thumbnails[result.key.file.id] = result
                }
            }
            .task(id: tabActive) {
                guard tabActive, !showGrid else { return }
                do { try await Task.sleep(for: Self.previewWait) } catch { return }
                if !initialGridShown { initialWaitExpired = true }
            }
            .onChange(of: showGrid, initial: true) { _, shown in
                guard shown, !initialGridShown else { return }
                initialGridShown = true
            }
            .task(id: tabActive ? fileArrivals.first?.preview.id : nil) {
                if tabActive { await landReceivedFiles(layout: grid) }
            }
        }
        .onChange(of: showsTrash) { _, visible in dragUsesFooter = visible }
        .onChange(of: lift.map { !$0.returning && !$0.consuming } == true) { _, held in
            if !held { portal.endFileHold() }
        }
        .task(id: pendingTrash?.id) {
            guard let batch = pendingTrash else { return }
            do { try await Task.sleep(for: .seconds(max(0, batch.cue.noticeAt - CACurrentMediaTime()))) }
            catch { return }
            guard !Task.isCancelled, pendingTrash?.id == batch.id else { return }
            withAnimation(batch.cue.animation) {
                visibleUnburnBatch = batch.id
            }
        }
        .onChange(of: tabActive) { _, active in
            if !active { cancelLift(returning: false) }
        }
        .sheet(isPresented: $showingImporter) {
            PortalOpenDocumentPicker { url in
                showingImporter = false
                if let url { registerFile(url) }
            }
        }
        .quickLookPreview($previewURL)
        .onChange(of: previewURL) { _, url in
            if url == nil { previewLease = nil }
        }
        .alert("Files", isPresented: Binding(get: { issue != nil }, set: { if !$0 { issue = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(issue ?? "")
        }
        .task(id: refreshing) {
            if refreshing != nil { await refreshFiles() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refreshing = UUID() }
            if phase != .active { cancelLift(returning: false) }
            if phase == .background {
                previewTask?.cancel()
                previewURL = nil
            }
        }
        .onReceive(link.fileReception) { event in
            switch event {
            case .saved(_, .files, _, _, _) where !link.canPreviewFiles, .interrupted:
                refreshing = UUID()
            default:
                break
            }
        }
        .onDisappear {
            cancelLift(returning: false)
            portal.endFileHold()
            dragUsesFooter = false
        }
    }

    private func fileGrid(in bounds: CGRect, layout: GridLayout, shown: Bool) -> some View {
        let viewport = bounds.inset(by: UIEdgeInsets(top: safeArea.top, left: 0,
                                                     bottom: safeArea.bottom + PortalFooterAction.reservedHeight, right: 0))
        let lastIDs = Set(entries.suffix(BottomAlignedGridLayout.columns).map(\.id))
        let measuredHeights = lastIDs.compactMap { lastRowHeights[$0] }
        let lastHeight = measuredHeights.count == lastIDs.count ? measuredHeights.max() ?? layout.cellHeight : layout.cellHeight
        return ScrollViewReader { scroll in
            ScrollView {
                VStack(spacing: 0) {
                    if entries.isEmpty {
                        if loadedEntries != nil { Text("No Files").foregroundStyle(.secondary) }
                    } else {
                        LazyVGrid(columns: layout.columns, alignment: .leading, spacing: GridLayout.rowSpacing) {
                            ForEach(0..<BottomAlignedGridLayout.leadingSlots(for: entries.count), id: \.self) { _ in
                                Color.clear.frame(height: 0).allowsHitTesting(false).accessibilityHidden(true)
                            }
                            ForEach(entries) { file in
                                let isLastRow = lastIDs.contains(file.id)
                                cell(for: file, within: bounds, layout: layout,
                                     height: isLastRow ? lastHeight : layout.cellHeight, measuresHeight: isLastRow,
                                     visible: shown && cellFrames[file.id]?.intersects(viewport) == true)
                                    .transition(.identity)
                            }
                        }
                    }
                    Color.clear
                        .frame(height: 0)
                        .accessibilityHidden(true)
                        .id(Self.bottom)
                }
                .padding(.horizontal, GridLayout.horizontalInset)
                .frame(maxWidth: .infinity)
                .background {
                    PortalFileGridGestures(
                        canHold: { canLift && file(at: $0, within: bounds)?.isAvailable == true },
                        hold: { handleHold($0, in: bounds) }
                    )
                }
            }
            .scrollDisabled(returningTransfer)
            .defaultScrollAnchor(.bottom)
            .contentMargins(.top, safeArea.top, for: .scrollContent)
            .contentMargins(.bottom, safeArea.bottom + PortalFooterAction.reservedHeight, for: .scrollContent)
            .refreshable {
                await refreshFiles()
                thumbnailRevision &+= 1
            }
            .onChange(of: reselectToken) {
                guard lift == nil, !importing, selectedFile == nil else { return }
                withAnimation(reduceMotion ? nil : .default) {
                    scroll.scrollTo(Self.bottom, anchor: .bottom)
                }
            }
            .onChange(of: scrollToLatest) {
                if let selectedFile {
                    scroll.scrollTo(selectedFile, anchor: .bottom)
                    self.selectedFile = nil
                } else {
                    scroll.scrollTo(Self.bottom, anchor: .bottom)
                }
            }
            .onPreferenceChange(PortalFileIconFrames.self) { iconFrames = $0 }
            .onPreferenceChange(PortalFileCellFrames.self) { cellFrames = $0 }
            .onPreferenceChange(PortalFileLastRowHeights.self) { measured in
                guard !measured.isEmpty else { return }
                lastRowHeights = lastRowHeights.filter { lastIDs.contains($0.key) }.merging(measured) { _, current in current }
            }
        }
    }

    private func cell(for file: PortalFileEntry, within bounds: CGRect, layout: GridLayout,
                      height: CGFloat, measuresHeight: Bool, visible: Bool) -> some View {
        let key = PortalFileThumbnail.Key(file: file, scale: displayScale)
        let thumbnail = thumbnail(for: file)
        let image = thumbnail?.image
        let lifted = liftedFiles.contains(file.id)
        let concealed = trashing.contains(file.id) || concealedFiles.contains(file.id) ||
            (lifted && lift?.consuming == true)
        let placeholderRequest = visible && !concealed && image == nil ? key : nil
        let retryIcon = visible && scenePhase == .active && file.isAvailable &&
            thumbnail?.usesSystemIcon == true && !file.type.conforms(to: .archive)
        let retry = retryIcon ? PortalFileThumbnail.Retry(key: key, revision: thumbnailRevision) : nil
        return PortalFileCell(file: file, image: image, usesSystemIcon: thumbnail?.usesSystemIcon == true,
                              side: layout.previewSide, height: height, measuresHeight: measuresHeight,
                              thumbnailOpacity: concealed ? 0 : lifted ? portalLiftedTileOpacity : 1,
                              placeholderRequest: placeholderRequest,
                              activate: { activate(file, image: image, in: bounds) })
            .task(id: key) {
                guard thumbnails[file.id]?.key != key else { return }
                let result = await PortalFileThumbnail.load(key)
                if !Task.isCancelled { thumbnails[file.id] = result }
            }
            .task(id: retry) {
                guard let retry else { return }
                // A file provider can make content available after Quick Look first returned only its type icon.
                // Keep the icon visible while retrying once per appearance or explicit refresh.
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                let result = await PortalFileThumbnail.load(retry.key, retrySystemIcon: true)
                if !Task.isCancelled { thumbnails[file.id] = result }
            }
            .onDisappear { thumbnails[file.id] = nil }
            .accessibilityAction(named: Text("Send to Mac")) {
                guard file.isAvailable, canLift else { return }
                let origin = CGPoint(x: bounds.minX + 24, y: iconFrames[file.id]?.midY ?? bounds.midY)
                let cubePose = PortalFilePreview.Pose(y: (origin.y - bounds.minY) / max(1, bounds.height),
                                                      fraction: 0, width: 215, aspect: 1344.0 / 1170)
                if link.needsPairing, isPairingCube(file.id),
                   connectWithCube(.mac, cubePose, 0.84, nil) { return }
                guard maySend(through: link) else { return }
                let source = iconFrames[file.id] ?? CGRect(origin: origin, size: .init(width: 1, height: 1))
                let card = Lift(lead: DraggedFile(file: file, image: image, source: source),
                                start: origin, center: origin)
                dragToPhone = false
                _ = portal.track(origin.x)
                trackPreview(card, pose: previewPose(card, in: bounds, toPhone: false), through: link)
                if !send(card, at: origin, in: bounds) {
                    link.clearFilePreview(onlyWhileDragging: true)
                    portal.cancel()
                }
            }
    }

    private func thumbnail(for file: PortalFileEntry) -> PortalFileThumbnail? {
        let key = PortalFileThumbnail.Key(file: file, scale: displayScale)
        if let visible = thumbnails[file.id], visible.key == key { return visible }
        return PortalFileThumbnail.cached(key)
    }

    private func openPreview(_ file: PortalFileEntry) {
        guard file.isAvailable else {
            issue = PortalFileLibraryError.sourceUnavailable.localizedDescription
            return
        }
        previewTask?.cancel()
        previewTask = Task {
            do {
                let access = try await PortalFileLibrary.shared.preparePreview(file.id)
                try Task.checkCancellation()
                guard QLPreviewController.canPreview(access.url as NSURL) else {
                    issue = String(localized: "Quick Look can’t preview this file.")
                    return
                }
                previewLease = PortalFilePreviewLease(access)
                previewURL = access.url
            } catch is CancellationError {
                return
            } catch {
                issue = error.localizedDescription
            }
        }
    }

    private func registerFile(_ url: URL) {
        guard !importing else { return }
        importing = true
        Task {
            defer { importing = false }
            do {
                let selected = try await PortalFileLibrary.shared.register(url)
                if thumbnail(for: selected)?.usesSystemIcon == true { thumbnailRevision &+= 1 }
                await refreshFiles()
                selectedFile = entries.last?.id == selected.id ? nil : selected.id
                scrollToLatest = UUID()
            } catch is CancellationError {
                return
            } catch {
                issue = error.localizedDescription
            }
        }
    }

    private func refreshFiles() async {
        do {
            let result = try await PortalFileLibrary.shared.files()
            guard !Task.isCancelled, loadedEntries != result else { return }
            guard tabActive, initialGridShown, !reduceMotion, !entries.isEmpty, result.count > (loadedEntries?.count ?? 0) else {
                loadedEntries = result
                return
            }
            let update = UUID()
            reflow = update
            withAnimation(.easeInOut(duration: 0.30), completionCriteria: .removed) {
                loadedEntries = result
            } completion: {
                if reflow == update { reflow = nil }
            }
        } catch {
            if !Task.isCancelled { issue = error.localizedDescription }
        }
    }

    static func prewarm(_ files: [PortalFileEntry], width: CGFloat, viewportHeight: CGFloat, captionHeight: CGFloat,
                        scale: CGFloat) async {
        let layout = GridLayout(width: width, captionHeight: captionHeight)
        await PortalFileThumbnail.prepare(layout.initialKeys(in: files, height: viewportHeight, scale: scale))
    }

    private func file(at point: CGPoint, within bounds: CGRect) -> PortalFileEntry? {
        guard point.y >= bounds.minY + safeArea.top, point.y <= bounds.maxY - safeArea.bottom,
              let id = cellFrames.first(where: { $0.value.contains(point) })?.key else { return nil }
        return entries.first(where: { $0.id == id })
    }

    private func activate(_ file: PortalFileEntry, image: UIImage?, in bounds: CGRect) {
        guard let current = lift else { openPreview(file); return }
        guard !current.returning, !current.consuming, current.items.count < PortalFilePreview.maxStackItems,
              file.isAvailable, !current.items.contains(where: { $0.file.id == file.id }),
              let source = iconFrames[file.id] else { return }
        lift?.stack.append(DraggedFile(file: file, image: image, source: source))
        if isPairingCube(current.lead.file.id) { trackPairingPreview(nil, 0, nil) }
        if let updated = lift, dragLink.localFilePreview?.id == updated.id {
            let pose = previewPose(updated, in: bounds, toPhone: dragToPhone)
            trackPreview(updated, pose: pose, through: dragLink)
        }
    }

    private func handleHold(_ event: PhotoGestureEvent, in bounds: CGRect) -> Bool {
        switch event.state {
        case .began:
            guard canLift, let file = file(at: event.location, within: bounds), file.isAvailable,
                  let source = iconFrames[file.id] else { return false }
            lift = Lift(lead: DraggedFile(file: file, image: thumbnail(for: file)?.image, source: source),
                        start: event.location, center: CGPoint(x: source.midX, y: source.midY))
            dragToPhone = false
            if isPairingCube(file.id) { warmPairingDiscovery() }
            portal.liftFeedback()
            portal.trackHeldFile(event.location, nil)
            withAnimation(.snappy(duration: 0.24)) {
                lift?.expanded = true
                lift?.center = event.location
            }
            return true
        case .changed, .ended:
            guard var current = lift, current.expanded, !current.returning, !current.consuming else { return false }
            current.center = event.location
            lift = current
            let target = PortalBottomTarget(bounds: bounds, footerInset: safeArea.bottom)
            let deletionPull = outgoing.isActive ? 0 : target.pull(at: event.location, from: current.start)
            let goesToBottom = deletionPull > CGFloat(PortalAppearance.approachStart)
            if goesToBottom {
                if isPairingCube(current.lead.file.id) { trackPairingPreview(nil, 0, nil) }
                updateDragEdge(towardPhone: false)
                portal.trackHeldFile(event.location, target)
            }
            defer { if event.state == .ended { portal.endFileHold(); phone.controls.endFileHold() } }
            if trashPull != deletionPull { trashPull = deletionPull }
            if goesToBottom {
                portal.cancel()
                link.clearFilePreview(onlyWhileDragging: true)
                portal.trackBottom(Double(deletionPull))
                if event.state == .ended {
                    if PortalAppearance.isInDropZone(at: Double(deletionPull)) {
                        trash(current, from: event.location, target: target)
                    } else {
                        cancelLift()
                    }
                }
                return false
            }
            portal.trackBottom(nil)
            let toPhone = event.location.x > current.start.x
            let activeLink = toPhone ? phone.link : link
            let activePortal = toPhone ? phone.controls : portal
            updateDragEdge(towardPhone: toPhone)
            let drag = activePortal.trackSideDrag(at: event.location, from: current.start, held: event.state == .changed)
            let pose = previewPose(current, in: bounds, toPhone: toPhone)
            let isCube = isPairingCube(current.lead.file.id)
            let usesPairing = isCube && current.stack.isEmpty && activeLink.needsPairing
            if drag.pull > 0, usesPairing {
                if event.state == .changed { trackPairingPreview(toPhone ? .iphone : .mac, drag.pull, pose) }
            } else {
                if isCube { trackPairingPreview(nil, 0, nil) }
                if drag.pull > 0 {
                    trackPreview(current, pose: pose, through: activeLink)
                } else {
                    activeLink.clearFilePreview(onlyWhileDragging: true)
                }
            }
            if event.state == .ended {
                let source = drag.ready && usesPairing && toPhone ? pairingSource(for: current, in: bounds) : nil
                if drag.ready, usesPairing, connectWithCube(toPhone ? .iphone : .mac, pose, drag.pull, source) {
                    if source != nil { releasedTiles[current.lead.id] = current.lead.file.id }
                    activePortal.cancel()
                    activePortal.endInvitationDrag(true)
                    lift = nil
                } else if drag.ready && maySend(through: activeLink, toPhone: toPhone),
                          send(current, at: event.location, in: bounds, toPhone: toPhone) {
                    lift = nil
                } else {
                    cancelLift()
                }
            }
        case .cancelled, .failed:
            cancelLift()
        default:
            break
        }
        return false
    }

    private func pairingSource(for held: Lift, in bounds: CGRect) -> PairingCubeDragSource? {
        let lead = held.lead
        guard let image = lead.image ?? thumbnail(for: lead.file)?.image else { return nil }
        return PairingCubeDragSource(returnToTile: { center, width, angle in
            guard let destination = iconFrames[lead.file.id], bounds.intersects(destination) else { return false }
            pairingCubeReturn = PairingCubeTileReturn(id: lead.id, image: image, center: center, width: width,
                                                      angle: angle, destination: destination)
            return true
        }, finish: {
            if pairingCubeReturn?.id != lead.id { revealReleasedTiles([lead.id]) }
        })
    }

    private func trackPreview(_ lift: Lift, pose: PortalFilePreview.Pose, through link: PortalLink) {
        guard !outgoing.isActive, !link.isTransferring, link.canPreviewFiles else { return }
        link.trackFilePreview(id: lift.id, pose: pose)
        let currentIDs = Set(link.localFilePreview?.items.map(\.id) ?? [])
        let additions = lift.items.filter { !currentIDs.contains($0.id) }
        guard !additions.isEmpty else { return }
        link.setFilePreviewItems(lift.items.map { .init(id: $0.id, name: $0.file.name, isPhoto: false) }, for: lift.id)
        let pixelLimit = link.previewPixelLimit
        for item in additions {
            guard let image = item.bitmap else { continue }
            Task {
                let data = await Task.detached(priority: .userInitiated) {
                    PortalFilePreview.artwork(of: image, pixelLimit: pixelLimit)
                }.value
                if item.id == lift.id { link.setFilePreviewImage(data, for: lift.id) }
                link.setFilePreviewItemImage(data, itemID: item.id, for: lift.id)
            }
        }
    }

    private func previewSize(_ lift: Lift, in bounds: CGRect) -> CGSize {
        PortalFileThumbnailView.dragSize(of: lift.lead.image, in: bounds.size)
    }

    private func previewPose(_ lift: Lift, in bounds: CGRect, toPhone: Bool) -> PortalFilePreview.Pose {
        let size = previewSize(lift, in: bounds)
        return .init(center: lift.center, in: bounds, width: size.width, aspect: size.width / size.height,
                     edge: toPhone ? .right : .left, angle: reduceMotion ? 0 : PortalFilePreview.heldAngle)
    }

    private func liftedCard(_ lift: Lift, within bounds: CGRect) -> some View {
        let size = lift.expanded ? previewSize(lift, in: bounds) : lift.destination?.size ?? lift.lead.source.size
        let floating = lift.expanded && !lift.returning && !lift.consuming && !reduceMotion
        return PortalFileThumbnailView(image: lift.lead.image, symbol: lift.lead.file.symbol,
                                       held: lift.expanded && !lift.returning && !lift.consuming)
            .frame(width: size.width, height: size.height)
            .rotationEffect(.degrees(lift.expanded && !reduceMotion ? PortalFilePreview.heldAngle : 0))
            .portalHeldMotion(since: floating ? lift.startedAt : nil)
            .opacity(lift.consuming || (lift.returning && lift.destination == nil) ? 0 : 1)
            .position(x: lift.center.x - bounds.minX, y: lift.center.y - bounds.minY)
    }

    private func stackedCard(_ member: DraggedFile, index: Int, in lift: Lift, within bounds: CGRect) -> some View {
        let size = previewSize(lift, in: bounds)
        let base = CGRect(x: lift.center.x - size.width / 2, y: lift.center.y - size.height / 2,
                          width: size.width, height: size.height)
        let position = PortalFilePreview.stackLayout(for: index, in: .init(rect: base, angle: reduceMotion ? 0 : PortalFilePreview.heldAngle))
        let inStack = member.joined && member.destination == nil
        let floating = inStack && lift.expanded && !lift.returning && !lift.consuming && !reduceMotion
        let frame = member.destination ?? (inStack ? position.rect : member.source)
        return PortalFileThumbnailView(image: member.image, symbol: member.file.symbol)
            .frame(width: frame.width, height: frame.height)
            .rotationEffect(.degrees(inStack && !reduceMotion ? position.angle : 0))
            .portalHeldMotion(since: floating ? member.startedAt : nil, item: index)
            .opacity(lift.consuming || (lift.returning && member.destination == nil) ? 0 : 1)
            .position(x: frame.midX - bounds.minX, y: frame.midY - bounds.minY)
    }

    private func updateDragEdge(towardPhone: Bool) {
        guard dragToPhone != towardPhone else { return }
        dragPortal.endFileHold()
        dragPortal.cancel()
        dragLink.clearFilePreview(onlyWhileDragging: true)
        dragToPhone = towardPhone
    }

    private func cancelLift(returning: Bool = true, restoringBurn: Bool = false) {
        guard let current = lift else { return }
        trashPull = 0
        if isPairingCube(current.lead.file.id) { trackPairingPreview(nil, 0, nil) }
        if current.consuming && !restoringBurn {
            if !returning { lift = nil }
            return
        }
        phone.controls.endFileHold()
        portal.trackBottom(nil)
        dragLink.clearFilePreview(onlyWhileDragging: true)
        dragPortal.cancel()
        guard returning else { lift = nil; return }
        guard !current.returning else { return }
        let destination = iconFrames[current.lead.file.id]
        let stack = current.stack.map { member in
            var member = member
            member.destination = iconFrames[member.file.id]
            return member
        }
        withAnimation(.easeInOut(duration: reduceMotion ? 0.13 : 0.24)) {
            lift?.consuming = false
            lift?.returning = true
            lift?.expanded = false
            lift?.destination = destination
            lift?.stack = stack
            if let destination { lift?.center = CGPoint(x: destination.midX, y: destination.midY) }
        } completion: {
            guard lift?.id == current.id else { return }
            withAnimation(.easeOut(duration: PhotoLanding.fadeDuration)) {
                lift?.landed = true
            } completion: {
                if lift?.id == current.id { lift = nil }
            }
        }
    }

    private func trash(_ current: Lift, from location: CGPoint, target: PortalBottomTarget) {
        let files = current.items.map(\.file)
        let aperture = target.aperture
        let destination = CGRect(origin: aperture, size: .init(width: 8, height: 8))
        withAnimation(reduceMotion ? nil : .easeIn(duration: 0.22)) {
            lift?.consuming = true
            lift?.center = aperture
            lift?.expanded = false
            lift?.destination = destination
            for index in current.stack.indices {
                lift?.stack[index].destination = destination
            }
        }
        portal.releaseBottom(location, true) { finished in
            guard finished, lift?.id == current.id else {
                if lift?.id == current.id {
                    cancelLift(returning: tabActive && scenePhase == .active, restoringBurn: true)
                }
                return
            }
            lift = nil
            trashPull = 0
            queueTrash(files)
        }
    }

    private func queueTrash(_ files: [PortalFileEntry]) {
        let now = CACurrentMediaTime()
        if let pendingTrash, pendingTrash.deadline <= now { commitTrash(pendingTrash) }
        pendingTrashTask?.cancel()
        // Keep originals at their provider until the undo window expires.
        let cue = PortalRecoveryCue(startedAt: now + PortalBurnFooter.duration + 0.08, reduceMotion: reduceMotion)
        let batch = PendingTrash(files: (pendingTrash?.files ?? []) + files, cue: cue)
        withAnimation(.easeOut(duration: 0.2)) { pendingTrash = batch }
        pendingTrashTask = Task {
            do { try await Task.sleep(for: .seconds(max(0, batch.deadline - CACurrentMediaTime()))) }
            catch { return }
            commitTrash(batch)
        }
    }

    private func restorePendingTrash(_ batch: PendingTrash) {
        guard pendingTrash?.id == batch.id, CACurrentMediaTime() < batch.deadline else { return }
        pendingTrashTask?.cancel()
        pendingTrashTask = nil
        withAnimation(.easeOut(duration: 0.2)) { pendingTrash = nil }
    }

    private func commitTrash(_ batch: PendingTrash) {
        guard pendingTrash?.id == batch.id else { return }
        trashing.formUnion(batch.ids)
        pendingTrashTask = nil
        withAnimation(.easeOut(duration: 0.2)) { pendingTrash = nil }
        Task {
            let result = await PortalFileLibrary.shared.trash(batch.files)
            loadedEntries?.removeAll { result.removed.contains($0.id) }
            trashing.subtract(batch.ids)
            if !result.errors.isEmpty { issue = result.errors.joined(separator: "\n") }
        }
    }

    private func maySend(through link: PortalLink, toPhone: Bool = false) -> Bool {
        guard !link.needsPairing || !outgoing.isActive else { return false }
        if toPhone, link.needsPairing { phone.openSetup(); return false }
        guard !link.requestSetupIfUnpaired() else { return false }
        switch link.status {
        case .connected where link.supportsBatches, .disconnected where link.pairedTransferQueueID != nil:
            return true
        case .connected:
            outgoing.reportFailure(FileTransferError.updateMac, toPhone: toPhone)
        default:
            outgoing.reportFailure(FileTransferError.disconnected, toPhone: toPhone)
        }
        return false
    }

    private func releasePreview(for lift: Lift, in bounds: CGRect, through link: PortalLink,
                                toPhone: Bool) -> PortalFilePreview {
        let live = link.localFilePreview.flatMap { $0.id == lift.id ? $0 : nil }
        let existing = Dictionary(uniqueKeysWithValues: (live?.items ?? []).map { ($0.id, $0) })
        let previewItems = lift.items.map { item in
            let fallback = item.id == lift.id ? live?.image : nil
            let image = existing[item.id]?.image ?? fallback ?? item.bitmap.flatMap {
                PortalFilePreview.artwork(of: $0, pixelLimit: PortalFilePreview.legacyPixelLimit)
            }
            return PortalFilePreview.Item(id: item.id, name: item.file.name, isPhoto: false, image: image)
        }
        return PortalFilePreview(id: lift.id, pose: previewPose(lift, in: bounds, toPhone: toPhone),
                                 image: previewItems.first?.image, items: previewItems)
    }

    private func send(_ lift: Lift, at location: CGPoint, in bounds: CGRect, toPhone: Bool = false) -> Bool {
        let link = toPhone ? phone.link : link
        let controls = toPhone ? phone.controls : portal
        let stack = lift.items
        let preview = releasePreview(for: lift, in: bounds, through: link, toPhone: toPhone)
        let ids = Set(stack.map(\.id))
        let started = outgoing.start(link: link, portal: controls, at: location, preview: preview, source: .files,
                                     toPhone: toPhone, revealTiles: revealReleasedTiles) { acknowledge in
            defer { link.abortOutgoingBatch() }
            var sources: [PortalTransferSource] = []
            sources.reserveCapacity(stack.count)
            for item in stack {
                try Task.checkCancellation()
                sources.append(try await PortalFileLibrary.shared.prepareTransfer(item.file.id))
            }
            defer { withExtendedLifetime(sources) {} }
            var confirmation: TimeInterval?
            for (index, staged) in zip(stack, sources).enumerated() {
                try Task.checkCancellation()
                let (item, source) = staged
                confirmation = try await link.sendPhoneFile(at: source.url, named: item.file.name,
                                                            final: index == stack.count - 1, previewID: item.id)
                acknowledge(item.id, confirmation)
            }
            return confirmation
        } completion: { result in
            revealReleasedTiles(ids.subtracting(outgoing.retraction?.itemIDs ?? []))
            if case .success = result {
                let message = if toPhone {
                    stack.count == 1 ? String(localized: "File sent to iPhone") : String(localized: "\(stack.count) files sent to iPhone")
                } else {
                    stack.count == 1 ? String(localized: "File sent to Mac") : String(localized: "\(stack.count) files sent to Mac")
                }
                AccessibilityNotification.Announcement(message).post()
            }
        }
        if started {
            releasedTiles.merge(stack.map { ($0.id, $0.file.id) }, uniquingKeysWith: { _, next in next })
        }
        return started
    }

    private func revealReleasedTiles(_ ids: Set<UUID>) {
        withAnimation(.easeOut(duration: 0.18)) {
            for id in ids { releasedTiles.removeValue(forKey: id) }
        }
    }

    private func landReceivedFiles(layout: GridLayout) async {
        guard let first = fileArrivals.first else { return }
        let pending = fileArrivals.prefix { $0.startsAt == first.startsAt && $0.edge == first.edge }
            .filter { !completedArrivals.contains($0.preview.id) }
        completedArrivals = completedArrivals.intersection(fileArrivals.map(\.preview.id))
        concealedFiles = Set(pending.compactMap { $0.fileURL.map { .document($0.standardizedFileURL) } })
        landings = [:]
        guard !pending.isEmpty else { return }
        let arrivalPortal = first.edge == .right ? phone.controls : portal
        let receipt = first.edge == .right && first.localArtworkURL != nil ? nil : arrivalPortal.beginArrival(first.startsAt)
        defer { if let receipt { arrivalPortal.landArrival(receipt, CACurrentMediaTime()) } }
        await refreshFiles()
        guard !Task.isCancelled else { return }
        scrollToLatest = UUID()
        let earliest = first.startsAt + 0.12
        let duration: TimeInterval = reduceMotion ? 0.18 : 0.52
        do {
            try await Task.sleep(for: .seconds(max(0, earliest - CACurrentMediaTime())))
            let deadline = max(earliest, CACurrentMediaTime()) + 0.6
            while CACurrentMediaTime() < deadline {
                let laidOut = concealedFiles.filter { iconFrames[$0] != nil }
                if reflow == nil && !laidOut.isEmpty && laidOut.allSatisfy({ id in
                    entries.first(where: { $0.id == id }).flatMap(thumbnail(for:)) != nil
                }) { break }
                try await Task.sleep(for: .milliseconds(16))
            }
            let start = CACurrentMediaTime()
            let frames = arrivalFrames(for: pending, layout: layout)
            landings = Dictionary(uniqueKeysWithValues: pending.map { arrival in
                let id = arrival.preview.id
                let idKey = arrival.fileURL.map { PortalFileEntry.ID.document($0.standardizedFileURL) }
                let file = idKey.flatMap { id in entries.first(where: { $0.id == id }) }
                let image = file.flatMap { thumbnail(for: $0)?.image } ?? file.map(PortalFileThumbnail.symbolImage)
                return (id, PhotoLanding(frame: frames[id], tileImage: image, startsAt: start, duration: duration))
            })
            if let receipt { arrivalPortal.landArrival(receipt, start + duration) }
            try await Task.sleep(for: .seconds(duration + PhotoLanding.displayFrame))
            concealedFiles = []
            let fade = CACurrentMediaTime() + PhotoLanding.displayFrame
            for id in frames.keys { landings[id]?.fadeStartsAt = fade }
            try await Task.sleep(for: .seconds(PhotoLanding.fadeDuration + 2 * PhotoLanding.displayFrame))
            completedArrivals.formUnion(pending.map(\.preview.id))
            landings = [:]
            onLandingComplete(pending.map(\.preview.id))
        } catch {}
    }

    private func arrivalFrames(for arrivals: [PortalLink.PreviewArrival], layout: GridLayout) -> [UUID: CGRect] {
        let files = entries
        let anchor = files.enumerated().compactMap { index, file in
            iconFrames[file.id].map { (index, $0) }
        }.first
        return Dictionary(uniqueKeysWithValues: arrivals.compactMap { arrival in
            guard let url = arrival.fileURL else { return nil }
            let id = PortalFileEntry.ID.document(url.standardizedFileURL)
            if let exact = iconFrames[id] { return (arrival.preview.id, exact) }
            guard let anchor, let index = files.firstIndex(where: { $0.id == id }) else { return nil }
            let delta = layout.offset(from: anchor.0, to: index, count: files.count)
            let size = PortalFileThumbnailView.fittedSize(of: thumbnail(for: files[index])?.image, side: layout.previewSide)
            let frame = CGRect(x: anchor.1.midX + delta.width - size.width / 2,
                               y: anchor.1.midY + delta.height - size.height / 2,
                               width: size.width, height: size.height)
            return (arrival.preview.id, frame)
        })
    }

    private struct GridLayout {
        static let horizontalInset: CGFloat = 18
        static let rowSpacing: CGFloat = 24
        static let columnSpacing: CGFloat = 12
        static let columnCount = BottomAlignedGridLayout.columns

        let width: CGFloat
        let captionHeight: CGFloat

        var columns: [GridItem] {
            Array(repeating: GridItem(.fixed(columnWidth), spacing: Self.columnSpacing, alignment: .top),
                  count: Self.columnCount)
        }
        var columnWidth: CGFloat {
            max(1, (width - 2 * Self.horizontalInset - 2 * Self.columnSpacing) / CGFloat(Self.columnCount))
        }
        var previewSide: CGFloat { min(128, columnWidth * 0.78) }
        var cellHeight: CGFloat { previewSide + captionHeight }

        func initialKeys(in files: [PortalFileEntry], height: CGFloat, scale: CGFloat) -> [PortalFileThumbnail.Key] {
            let rows = max(1, Int(((height + Self.rowSpacing) / (cellHeight + Self.rowSpacing)).rounded(.up)))
            return files.suffix(rows * Self.columnCount).filter(\.isAvailable).map {
                PortalFileThumbnail.Key(file: $0, scale: scale)
            }
        }

        func offset(from start: Int, to end: Int, count: Int) -> CGSize {
            let leading = BottomAlignedGridLayout.leadingSlots(for: count)
            let column = (leading + end) % Self.columnCount - (leading + start) % Self.columnCount
            let row = (leading + end) / Self.columnCount - (leading + start) / Self.columnCount
            return CGSize(width: CGFloat(column) * (columnWidth + Self.columnSpacing),
                          height: CGFloat(row) * (cellHeight + Self.rowSpacing))
        }
    }

    private struct PendingTrash {
        static let duration: TimeInterval = 5
        let id = UUID()
        let files: [PortalFileEntry]
        let cue: PortalRecoveryCue

        var deadline: TimeInterval { cue.noticeAt + Self.duration }
        var ids: Set<PortalFileEntry.ID> { Set(files.map(\.id)) }
    }

    private struct Lift {
        let lead: DraggedFile
        let start: CGPoint
        let startedAt = CACurrentMediaTime()
        var center: CGPoint
        var expanded = false
        var returning = false
        var landed = false
        var consuming = false
        var destination: CGRect?
        var stack: [DraggedFile] = []

        var id: UUID { lead.id }
        var items: [DraggedFile] { [lead] + stack }
    }

    private struct DraggedFile {
        let id = UUID()
        let startedAt = CACurrentMediaTime()
        let file: PortalFileEntry
        let image: UIImage?
        let source: CGRect
        var joined = false
        var destination: CGRect?

        var bitmap: CGImage? { (image ?? PortalFileThumbnail.symbolImage(for: file)).cgImage }
    }
}

private struct PortalFileCell: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.phonePortalRipple) private var ripple
    let file: PortalFileEntry
    let image: UIImage?
    let usesSystemIcon: Bool
    let side: CGFloat
    let height: CGFloat
    let measuresHeight: Bool
    let thumbnailOpacity: Double
    let placeholderRequest: PortalFileThumbnail.Key?
    @State private var elapsedPlaceholder: PortalFileThumbnail.Key?
    let activate: () -> Void

    private var thumbnailSize: CGSize { PortalFileThumbnailView.fittedSize(of: image, side: side) }
    private var thumbnailShadow: Color {
        if usesSystemIcon { return .clear }
        if colorScheme == .dark { return .white.opacity(0.18) }
        return .black.opacity(image == nil ? 0.24 : 0.15)
    }

    private var card: some View {
        VStack(spacing: 7) {
            Group {
                if let image {
                    PortalFileThumbnailView(image: image, symbol: file.symbol, restingDynamicRange: .standard)
                } else if let placeholderRequest, elapsedPlaceholder == placeholderRequest {
                    PortalBlankFilePage()
                } else {
                    Color.clear
                }
            }
            .frame(width: thumbnailSize.width, height: thumbnailSize.height)
            .clipped()
            .compositingGroup()
            .shadow(color: thumbnailShadow, radius: 1.5, y: colorScheme == .dark ? 0 : 1)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(key: PortalFileIconFrames.self, value: [file.id: proxy.frame(in: .global)])
                }
            }
            .frame(width: side, height: side)
            .opacity(thumbnailOpacity)
            VStack(spacing: 3) {
                Text(file.name)
                    .font(.subheadline)
                    .lineLimit(2)
                    .truncationMode(.middle)
                VStack(spacing: 2) {
                    if file.date != .distantPast {
                        Text(file.date.formatted(date: .numeric, time: .omitted))
                    }
                    if !file.isAvailable {
                        Text("Choose again")
                    } else if let size = file.size {
                        Text(size.formatted(.byteCount(style: .file)))
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            .multilineTextAlignment(.center)
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let frame = proxy.frame(in: .global)
            let visuals = card
                .fixedSize(horizontal: false, vertical: true)
                .background {
                    if measuresHeight {
                        GeometryReader { content in
                            Color.clear.preference(key: PortalFileLastRowHeights.self, value: [file.id: content.size.height])
                        }
                    }
                }
                .frame(width: frame.width, height: frame.height, alignment: .top)
                .clipped()
            Group {
                if ripple.affects(frame) {
                    // Keep the shader's clamped boundaries in transparent pixels, away from thumbnails and labels.
                    visuals
                        .padding(.horizontal, 26)
                        .padding(.vertical, 18)
                        .drawingGroup()
                        .modifier(PortalRefraction(tileFrame: frame.insetBy(dx: -26, dy: -18),
                                                   hasTransparentMargin: ripple.bottom))
                        .clipped()
                        .frame(width: frame.width, height: frame.height)
                } else {
                    visuals
                }
            }
            .overlay {
                PortalFileControl(activate: activate)
                    .frame(width: frame.width, height: frame.height)
            }
            .preference(key: PortalFileCellFrames.self, value: [file.id: frame])
        }
        .frame(height: height)
        .task(id: placeholderRequest) {
            elapsedPlaceholder = nil
            guard let placeholderRequest else { return }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard !Task.isCancelled else { return }
            elapsedPlaceholder = placeholderRequest
        }
        .onDisappear { elapsedPlaceholder = nil }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { activate() }
    }
}

private struct PortalFileIconFrames: PreferenceKey {
    static let defaultValue: [PortalFileEntry.ID: CGRect] = [:]

    static func reduce(value: inout [PortalFileEntry.ID: CGRect], nextValue: () -> [PortalFileEntry.ID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

private struct PortalFileCellFrames: PreferenceKey {
    static let defaultValue: [PortalFileEntry.ID: CGRect] = [:]

    static func reduce(value: inout [PortalFileEntry.ID: CGRect], nextValue: () -> [PortalFileEntry.ID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

private struct PortalFileLastRowHeights: PreferenceKey {
    static let defaultValue: [PortalFileEntry.ID: CGFloat] = [:]

    static func reduce(value: inout [PortalFileEntry.ID: CGFloat], nextValue: () -> [PortalFileEntry.ID: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

private struct PortalFileControl: UIViewRepresentable {
    let activate: () -> Void

    func makeUIView(context: Context) -> Control {
        let control = Control(frame: .zero)
        control.addTarget(control, action: #selector(Control.activateFromTouch), for: .touchUpInside)
        control.isAccessibilityElement = false
        return control
    }

    func updateUIView(_ view: Control, context: Context) { view.activate = activate }

    final class Control: UIButton {
        var activate: (() -> Void)?

        @objc func activateFromTouch() { activate?() }
    }
}

private struct PortalFileGridGestures: UIViewRepresentable {
    let canHold: (CGPoint) -> Bool
    let hold: (PhotoGestureEvent) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(source: self) }

    func makeUIView(context: Context) -> Anchor {
        let view = Anchor()
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        view.didAttach = { [weak coordinator = context.coordinator] in coordinator?.attach(to: $0) }
        return view
    }

    func updateUIView(_ view: Anchor, context: Context) {
        context.coordinator.source = self
        context.coordinator.attach(to: view)
    }

    static func dismantleUIView(_ view: Anchor, coordinator: Coordinator) { coordinator.detach() }

    final class Anchor: UIView {
        var didAttach: ((UIView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            didAttach?(self)
        }
    }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var source: PortalFileGridGestures
        private weak var scrollView: UIScrollView?
        private var installedPress: UILongPressGestureRecognizer?
        private var originalPanEnabled: Bool?
        private var stackScrollStart: CGFloat?
        private lazy var press = PhotoTouches.Coordinator(actions: PhotoTouches(
            canHold: { [weak self] point in
                guard let self, let scrollView = self.scrollView, let window = scrollView.window else { return false }
                return self.source.canHold(scrollView.convert(point, to: window))
            },
            hold: { [weak self] in self?.primaryChanged($0) }
        ))
        private lazy var stackPan = UIPanGestureRecognizer(target: self, action: #selector(scrollDraggedStack(_:)))

        init(source: PortalFileGridGestures) { self.source = source }

        func attach(to anchor: UIView) {
            var ancestor = anchor.superview
            while ancestor != nil, !(ancestor is UIScrollView) { ancestor = ancestor?.superview }
            let next = anchor.window == nil ? nil : ancestor as? UIScrollView
            guard next !== scrollView else { return }
            detach()
            guard let next else { return }
            scrollView = next
            let recognizer = press.install(on: next)
            recognizer.cancelsTouchesInView = true
            installedPress = recognizer
            stackPan.maximumNumberOfTouches = 1
            stackPan.cancelsTouchesInView = true
            stackPan.delegate = self
            next.addGestureRecognizer(stackPan)
        }

        func detach() {
            if originalPanEnabled != nil {
                _ = source.hold(.init(state: .cancelled, location: .zero, translation: .zero, velocity: .zero))
            }
            restorePrimaryPan()
            if let installedPress { scrollView?.removeGestureRecognizer(installedPress) }
            scrollView?.removeGestureRecognizer(stackPan)
            installedPress = nil
            scrollView = nil
        }

        private func primaryChanged(_ event: PhotoGestureEvent) {
            switch event.state {
            case .began:
                guard let scrollView, source.hold(event) else { return }
                originalPanEnabled = scrollView.panGestureRecognizer.isEnabled
                scrollView.panGestureRecognizer.isEnabled = false
            case .changed:
                if originalPanEnabled != nil { _ = source.hold(event) }
            case .ended, .cancelled, .failed:
                guard originalPanEnabled != nil else { return }
                _ = source.hold(event)
                restorePrimaryPan()
            default:
                break
            }
        }

        private func restorePrimaryPan() {
            guard let wasEnabled = originalPanEnabled else { return }
            originalPanEnabled = nil
            stackScrollStart = nil
            scrollView?.panGestureRecognizer.isEnabled = wasEnabled
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            originalPanEnabled != nil
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            otherGestureRecognizer === installedPress
        }

        @objc private func scrollDraggedStack(_ pan: UIPanGestureRecognizer) {
            guard originalPanEnabled != nil, let scrollView else { return }
            switch pan.state {
            case .began:
                stackScrollStart = scrollView.contentOffset.y
            case .changed, .ended:
                guard let start = stackScrollStart else { return }
                let inset = scrollView.adjustedContentInset
                let top = -inset.top
                let bottom = max(top, scrollView.contentSize.height - scrollView.bounds.height + inset.bottom)
                let offset = start - pan.translation(in: scrollView.superview).y
                scrollView.contentOffset.y = min(bottom, max(top, offset))
                if pan.state == .ended { stackScrollStart = nil }
            case .cancelled, .failed:
                stackScrollStart = nil
            default:
                break
            }
        }
    }
}

private final class PortalFileThumbnail {
    struct Key: Hashable {
        let file: PortalFileEntry
        let scale: CGFloat

        var isTorrent: Bool { (file.name as NSString).pathExtension.lowercased() == "torrent" }

        func acceptsContent(_ bitmap: CGImage) -> Bool {
            !isTorrent || PortalFilePreview.isUsableDocumentArtwork(bitmap, as: .torrentContent)
        }

        var diskName: String {
            let source: String
            switch file.id {
            case let .document(url): source = "document:" + url.lastPathComponent
            case let .reference(id): source = "reference:" + id.uuidString
            }
            let components = [source, file.name, file.type.identifier, String(file.date.timeIntervalSinceReferenceDate),
                              file.modificationDate.map { String($0.timeIntervalSinceReferenceDate) } ?? "",
                              file.size.map { String($0) } ?? "", String(Double(scale))]
            let bytes = components.map { "\($0.utf8.count):\($0)" }.joined().utf8
            return SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
        }
    }

    struct Retry: Equatable {
        let key: Key
        let revision: Int
    }

    let key: Key
    let image: UIImage?
    let usesSystemIcon: Bool

    private init(key: Key, image: UIImage?, usesSystemIcon: Bool = false) {
        self.key = key
        self.image = image
        self.usesSystemIcon = usesSystemIcon
    }

    @MainActor private convenience init(key: Key, typeIcon: UIImage?) {
        if key.isTorrent, typeIcon?.cgImage.map({ PortalFilePreview.isUsableDocumentArtwork($0, as: .torrentIcon) }) != true {
            self.init(key: key, image: UIImage(named: "TorrentBlankDocument"), usesSystemIcon: true)
        } else {
            self.init(key: key, image: typeIcon, usesSystemIcon: true)
        }
    }

    @MainActor private static let cache: NSCache<CacheKey, PortalFileThumbnail> = {
        let cache = NSCache<CacheKey, PortalFileThumbnail>()
        cache.countLimit = 128
        cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()

    @MainActor static func cached(_ key: Key) -> PortalFileThumbnail? {
        cache.object(forKey: CacheKey(key))
    }

    @MainActor private static var inFlight: [Key: Task<PortalFileThumbnail, Never>] = [:]
    @MainActor private static var working = 0
    @MainActor private static var waiting: [CheckedContinuation<Void, Never>] = []
    private static let parallelism = 4
    private static let diskCache = PortalFileThumbnailDiskCache()

    @MainActor static func prepare(_ keys: [Key], onResult: (PortalFileThumbnail) -> Void = { _ in }) async {
        await withTaskGroup(of: PortalFileThumbnail?.self) { group in
            for key in keys.reversed() {
                group.addTask {
                    guard !Task.isCancelled else { return nil }
                    return await load(key)
                }
            }
            for await result in group {
                guard !Task.isCancelled else { return }
                if let result { onResult(result) }
            }
        }
    }

    @MainActor static func load(_ key: Key, retrySystemIcon: Bool = false) async -> PortalFileThumbnail {
        if let result = cached(key), !retrySystemIcon || !result.usesSystemIcon { return result }
        if let existing = inFlight[key] { return await existing.value }
        // Let an admitted request finish across row or tab changes, so a warm row can render immediately.
        let task = Task {
            defer { inFlight[key] = nil }
            let diskName = key.diskName
            let result: PortalFileThumbnail
            if let bitmap = await diskCache.image(for: key) {
                result = PortalFileThumbnail(key: key, image: UIImage(cgImage: bitmap, scale: key.scale, orientation: .up))
            } else {
                await acquireSlot()
                result = await render(key)
                releaseSlot()
                if !result.usesSystemIcon, let bitmap = result.image?.cgImage {
                    Task { await diskCache.store(bitmap, named: diskName) }
                }
            }
            if let cgImage = result.image?.cgImage {
                cache.setObject(result, forKey: CacheKey(key), cost: cgImage.bytesPerRow * cgImage.height)
            }
            return result
        }
        inFlight[key] = task
        return await task.value
    }

    @MainActor private static func acquireSlot() async {
        if working < parallelism {
            working += 1
        } else {
            await withCheckedContinuation { waiting.append($0) }
        }
    }

    @MainActor private static func releaseSlot() {
        if waiting.isEmpty {
            working -= 1
        } else {
            waiting.removeFirst().resume()
        }
    }

    @MainActor private static func render(_ key: Key) async -> PortalFileThumbnail {
        guard key.file.isAvailable, let access = try? await PortalFileLibrary.shared.access(key.file.id) else {
            let icon = PortalFilePreview.documentIcon(named: key.file.name, contentType: key.file.type)
            return PortalFileThumbnail(key: key, typeIcon: icon)
        }
        defer { withExtendedLifetime(access) {} }
        if !key.file.type.conforms(to: .archive), let thumbnail = await thumbnail(for: key, access: access),
           let bitmap = thumbnail.cgImage, key.acceptsContent(bitmap) {
            return PortalFileThumbnail(key: key, image: thumbnail)
        }
        let icon = await PortalFilePreview.systemDocumentIcon(at: access.url, contentType: key.file.type, scale: key.scale)
        return PortalFileThumbnail(key: key, typeIcon: icon)
    }

    @MainActor private static func thumbnail(for key: Key, access: PortalFileAccess) async -> UIImage? {
        let side: CGFloat = 176
        let pixels = Int((side * key.scale).rounded(.up))
        let type = key.file.type
        if type.conforms(to: .image) || type.conforms(to: .pdf) {
            let bitmap = await Task.detached(priority: .utility) {
                if access.isExternal {
                    return try? PortalCoordinatedRead().read(access.url, options: .withoutChanges) {
                        makeBitmap(at: $0, type: type, pixels: pixels)
                    }
                }
                return makeBitmap(at: access.url, type: type, pixels: pixels)
            }.value
            if let bitmap { return UIImage(cgImage: bitmap, scale: key.scale, orientation: .up) }
        }

        let request = QLThumbnailGenerator.Request(fileAt: access.url, size: CGSize(width: side, height: side),
                                                   scale: key.scale, representationTypes: [.thumbnail, .lowQualityThumbnail])
        request.contentType = type
        return await withCheckedContinuation { result in
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { thumbnail, _ in
                guard let thumbnail, thumbnail.type != .icon else {
                    result.resume(returning: nil)
                    return
                }
                result.resume(returning: UIImage(cgImage: thumbnail.cgImage, scale: key.scale, orientation: .up))
            }
        }
    }

    private static func makeBitmap(at url: URL, type: UTType, pixels: Int) -> CGImage? {
        if type.conforms(to: .pdf) {
            return PortalFilePreview.pdfThumbnail(CGPDFDocument(url as CFURL), pixelLimit: pixels)
        }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else { return nil }
        let thumbnailOptions = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                kCGImageSourceCreateThumbnailWithTransform: true,
                                kCGImageSourceThumbnailMaxPixelSize: pixels] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions)
    }

    private final class CacheKey: NSObject {
        let value: Key

        init(_ value: Key) { self.value = value }

        override var hash: Int { value.hashValue }

        override func isEqual(_ object: Any?) -> Bool {
            (object as? CacheKey)?.value == value
        }
    }

    static func symbolImage(for file: PortalFileEntry) -> UIImage {
        let configuration = UIImage.SymbolConfiguration(pointSize: 110, weight: .regular)
        guard let symbol = UIImage(systemName: file.symbol, withConfiguration: configuration) else { return UIImage() }
        return UIGraphicsImageRenderer(size: symbol.size).image { _ in
            symbol.withTintColor(.lightGray, renderingMode: .alwaysOriginal).draw(at: .zero)
        }
    }
}

private actor PortalFileThumbnailDiskCache {
    private let directory = URL.cachesDirectory.appending(path: "PortalFileThumbnails-v1", directoryHint: .isDirectory)
    private let manager = FileManager.default
    private let byteLimit = 32 * 1024 * 1024

    func image(for key: PortalFileThumbnail.Key) -> CGImage? {
        let url = path(for: key.diskName)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0,
                  [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return nil }
        guard key.acceptsContent(image) else {
            try? manager.removeItem(at: url)
            return nil
        }
        try? manager.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return image
    }

    func store(_ image: CGImage, named name: String) {
        let data = NSMutableData()
        guard let encoder = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(encoder, image, nil)
        guard CGImageDestinationFinalize(encoder), data.length <= byteLimit else { return }
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            try (data as Data).write(to: path(for: name), options: .atomic)
            trim()
        } catch {
            // The in-memory preview remains available if the cache directory cannot be written.
        }
    }

    private func path(for name: String) -> URL {
        directory.appending(path: name).appendingPathExtension("png")
    }

    private func trim() {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys),
                                                           options: .skipsHiddenFiles) else { return }
        let entries = files.compactMap { url -> (url: URL, size: Int, used: Date)? in
            guard let values = try? url.resourceValues(forKeys: keys), let size = values.fileSize else { return nil }
            return (url, size, values.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(0) { $0 + $1.size }
        guard total > byteLimit else { return }
        for entry in entries.sorted(by: { $0.used < $1.used }) {
            if (try? manager.removeItem(at: entry.url)) != nil { total -= entry.size }
            if total <= byteLimit { break }
        }
    }
}
