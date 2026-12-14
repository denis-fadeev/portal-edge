import os
import Photos
import SwiftUI

@MainActor final class TileLocations: ObservableObject {
    weak var collection: UICollectionView?
    var settledFrame: ((String) -> CGRect?)?
    var scrollToNewest: ((_ animated: Bool) -> Void)?
    var stopScroll: (() -> Void)?

    func frame(for id: String, in bounds: CGRect) -> CGRect? {
        guard let tile = tile(for: id),
              let frame = tile.frameInWindow, !frame.isEmpty else { return nil }
        return frame.intersection(bounds).height >= frame.height * 0.55 ? frame : nil
    }

    func image(for id: String) -> UIImage? { tile(for: id)?.image }

    func supplyImage(_ image: UIImage, for id: String) {
        guard let tile = tile(for: id), tile.image == nil else { return }
        tile.show(image)
    }

    private func tile(for id: String) -> GalleryCell? {
        collection?.visibleCells.lazy.compactMap { $0 as? GalleryCell }.first { $0.asset?.localIdentifier == id }
    }
}

struct GalleryCaptureSlot: Equatable {
    let captureID: UUID
    let assetID: OSAllocatedUnfairLock<String?>
    var thumbnail: UIImage?

    var id: String { "capture:\(captureID)" }

    init(captureID: UUID, assetID: String? = nil) {
        self.captureID = captureID
        self.assetID = OSAllocatedUnfairLock(initialState: assetID)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.captureID == rhs.captureID && lhs.thumbnail === rhs.thumbnail
    }
}

struct GalleryGrid: UIViewControllerRepresentable {
    @Environment(\.phonePortalRipple) private var ripple
    let photos: PortalPhotos
    let assets: PhotoAssets
    let cachedPhotos: [RecentPhoto]
    let tiles: TileLocations
    let topInset: CGFloat
    let bottomInset: CGFloat
    let recentCapacity: Int
    let captureSlots: [GalleryCaptureSlot]
    let showsCells: Bool
    let hiddenAssets: Set<String>
    let dimmedAssets: Set<String>
    let deletingAssets: Set<String>
    let arrivingAssets: Set<String>
    let viewerVisible: Bool
    let canScroll: Bool
    let canSelect: () -> Bool
    let canLift: () -> Bool
    let canAddToDrag: Bool
    let open: (Int, PHAsset, UIImage?, CGRect) -> Void
    let drag: (PhotoGestureEvent, PHAsset, UIImage?, CGRect) -> Void
    let addToDrag: (PHAsset, UIImage?, CGRect) -> Void
    let send: (PHAsset) -> Void
    let initialFrameReady: () -> Void
    let didRemoveAssets: (Set<String>) -> Void

    func makeUIViewController(context: Context) -> Controller { Controller(source: self) }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.update(self, animating: context.transaction.animation != nil && !context.transaction.disablesAnimations)
    }

    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) { controller.stopLoading() }

    final class Controller: UICollectionViewController, UICollectionViewDataSourcePrefetching, UIGestureRecognizerDelegate {
        private static let scrollHandleHitWidth: CGFloat = 18
        private let gridLayout = BottomAlignedGridLayout()
        private let thumbnails: GridThumbnails
        private let scrollHandle = UIView()
        private static let darkEdgeColor = UIColor.systemBackground.resolvedColor(with: .init(userInterfaceStyle: .dark))
        private var source: GalleryGrid
        private var activeDrag: (asset: PHAsset, image: UIImage?, frame: CGRect)?
        private lazy var primaryHold = PhotoTouches.Coordinator(actions: PhotoTouches(
            canHold: { [weak self] point in
                guard let self, self.scrubStart == nil, self.source.canLift() else { return false }
                return point.x < self.collectionView.bounds.maxX - Self.scrollHandleHitWidth
                    && self.collectionView.indexPathForItem(at: point) != nil
            },
            hold: { [weak self] in self?.handlePrimaryHold($0) }
        ))
        private lazy var stackScroll = UIPanGestureRecognizer(target: self, action: #selector(scrollWhileDragging(_:)))
        private var stackScrollOffset: CGFloat?
        private var displayedAssets = PhotoAssets()
        private var displayedCache: [String: UIImage] = [:]
        private var displayedIDs: [String] = []
        private var displayedCaptureSlots: [GalleryCaptureSlot] = []
        // Keep a capture's collection identity once PhotoKit publishes its asset.
        private var captureIDsByAsset: [String: String] = [:]
        private var assetIDsByCapture: [String: String] = [:]
        private lazy var dataSource = UICollectionViewDiffableDataSource<Int, String>(collectionView: collectionView) {
            [weak self] collectionView, indexPath, id in
            self?.makeCell(in: collectionView, at: indexPath, for: id)
        }
        private var applyingSnapshot = false
        private var needsBottom = true
        private var anchoringInitialSnapshot = false
        private var followsNewest = true
        private var laidOutViewport = CGSize.zero
        private var lastWarmRow: Int?
        private var warming: Task<Void, Never>?
        private var initialFrameTimeout: Task<Void, Never>?
        private var didPrepareInitialFrame = false
        private var scrubStart: (y: CGFloat, progress: CGFloat)?

        init(source: GalleryGrid) {
            self.source = source
            thumbnails = GridThumbnails(photos: source.photos)
            super.init(collectionViewLayout: gridLayout)
            thumbnails.onImage = { [weak self] asset, image in
                guard let self else { return }
                self.visibleTiles.first {
                    $0.asset?.localIdentifier == asset.localIdentifier && $0.asset?.modificationDate == asset.modificationDate
                }?.show(image)
                self.checkInitialFrame()
            }
            thumbnails.onUnavailable = { [weak self] in self?.checkInitialFrame() }
            thumbnails.isVisible = { [weak self] asset in
                guard let self, self.scrubStart == nil else { return false }
                return self.visibleTiles.contains { $0.asset == asset }
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("Use init(source:)") }

        override func loadView() {
            let collection = PhotoCollectionView(frame: .zero, collectionViewLayout: gridLayout)
            collection.delegate = self
            collection.didScrollForAccessibility = { [weak self] in self?.followsNewest = false }
            collectionView = collection
            view = collection
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            overrideUserInterfaceStyle = .dark
            collectionView.register(GalleryCell.self, forCellWithReuseIdentifier: GalleryCell.reuseID)
            collectionView.prefetchDataSource = self
            collectionView.allowsSelection = false
            // The collection background also supplies the color used by the native scroll edge.
            collectionView.backgroundColor = Self.darkEdgeColor
            let canvas = UIView()
            canvas.backgroundColor = .systemGroupedBackground
            collectionView.backgroundView = canvas
            collectionView.contentInsetAdjustmentBehavior = .never
            collectionView.automaticallyAdjustsScrollIndicatorInsets = false
            collectionView.alwaysBounceVertical = true
            collectionView.delaysContentTouches = false
            collectionView.showsVerticalScrollIndicator = true
            collectionView.showsHorizontalScrollIndicator = false
            primaryHold.install(on: collectionView)
            stackScroll.maximumNumberOfTouches = 1
            stackScroll.delegate = self
            collectionView.addGestureRecognizer(stackScroll)
            let scrub = UILongPressGestureRecognizer(target: self, action: #selector(scrubScrollIndicator(_:)))
            scrub.minimumPressDuration = 0.095
            scrub.delegate = self
            collectionView.addGestureRecognizer(scrub)
            scrollHandle.backgroundColor = UIColor.label.withAlphaComponent(0.78)
            scrollHandle.layer.cornerRadius = 4
            scrollHandle.layer.zPosition = 2
            scrollHandle.isUserInteractionEnabled = false
            scrollHandle.accessibilityElementsHidden = true
            scrollHandle.isHidden = true
            collectionView.addSubview(scrollHandle)
            if #available(iOS 26, *) {
                collectionView.topEdgeEffect.style = .soft
            }
            source.tiles.collection = collectionView
            source.tiles.settledFrame = { [weak self] id in self?.settledFrame(for: id) }
            source.tiles.scrollToNewest = { [weak self] animated in self?.requestNewest(animated: animated) }
            source.tiles.stopScroll = { [weak self] in
                guard let self else { return }
                self.collectionView.setContentOffset(self.collectionView.contentOffset, animated: false)
            }
            updateInsets()
            applySnapshotIfNeeded()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            let viewport = collectionView.bounds.size
            let scale = max(1, collectionView.traitCollection.displayScale)
            let side = BottomAlignedGridLayout.itemSide(for: viewport.width, scale: scale)
            guard side > 0, viewport.height > 0 else { return }
            let viewportChanged = viewport != laidOutViewport
            laidOutViewport = viewport
            let pixels = BottomAlignedGridLayout.thumbnailTarget(for: side, scale: scale)
            if thumbnails.resize(to: CGSize(width: pixels, height: pixels)) {
                lastWarmRow = nil
                for cell in visibleTiles {
                    if let asset = cell.asset { thumbnails.load(asset, visible: true) }
                }
            }
            if needsBottom {
                anchorInitialSnapshot()
            } else if viewportChanged, !applyingSnapshot, isFollowingBottom {
                scrollToBottom()
            }
            warmNearby()
            positionScrollHandle()
            checkInitialFrame()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            collectionView.flashScrollIndicators()
        }

        func stopLoading() {
            warming?.cancel()
            initialFrameTimeout?.cancel()
            thumbnails.resetRequests()
        }

        func update(_ next: GalleryGrid, animating: Bool) {
            let changedVisibility = next.showsCells != source.showsCells
            let changedAppearance = next.hiddenAssets != source.hiddenAssets || next.dimmedAssets != source.dimmedAssets ||
                next.deletingAssets != source.deletingAssets
                || next.ripple != source.ripple
            let changedInset = next.topInset != source.topInset || next.bottomInset != source.bottomInset
            let changedCapacity = next.recentCapacity != source.recentCapacity
            if next.assets.result == nil && source.assets.result != nil {
                didPrepareInitialFrame = false
                initialFrameTimeout?.cancel()
                initialFrameTimeout = nil
                needsBottom = true
                followsNewest = true
            }
            source = next
            guard isViewLoaded else { return }
            if !next.canAddToDrag { stackScrollOffset = nil }
            if changedVisibility {
                for cell in visibleTiles { refresh(cell) }
            }
            let pan = collectionView.panGestureRecognizer
            if pan.isEnabled != next.canScroll { pan.isEnabled = next.canScroll }
            collectionView.scrollsToTop = next.canScroll
            if changedInset {
                let followBottom = isFollowingBottom
                updateInsets()
                if followBottom { scrollToBottom() }
            }
            applySnapshotIfNeeded()
            finishDeletedAssets()
            if changedCapacity {
                lastWarmRow = nil
                warmNearby()
            }
            if changedAppearance {
                for cell in visibleTiles {
                    cell.present(hides: next.hiddenAssets, dims: next.dimmedAssets,
                                 deleting: isDeleting(cell.identifier), ripple: next.ripple, animating: animating)
                }
            }
        }

        private func applySnapshotIfNeeded() {
            guard !source.viewerVisible, !applyingSnapshot else { return }
            let next = source.assets
            let captureSlots = source.captureSlots
            let cache = Dictionary(uniqueKeysWithValues: source.cachedPhotos.map { ($0.id, $0.image) })
            let changedAssets = next.revision != displayedAssets.revision
            guard changedAssets || captureSlots != displayedCaptureSlots || cache != displayedCache else { return }
            let previousCaptureIDs = Set(displayedCaptureSlots.map(\.id))
            let nextCaptureIDs = Set(captureSlots.map(\.id))
            let addedCapture = !nextCaptureIDs.isSubset(of: previousCaptureIDs)
            displayedAssets = next
            displayedCaptureSlots = captureSlots
            displayedCache = cache
            if changedAssets {
                warming?.cancel()
                lastWarmRow = nil
            }
            for slot in captureSlots {
                if let id = slot.assetID.withLock({ $0 }), next.index(for: id) != nil {
                    captureIDsByAsset[id] = slot.id
                    assetIDsByCapture[slot.id] = id
                }
            }
            // Keep cached rows in the same scroll view so the native top edge sees them from launch.
            let identifiers = next.result == nil && captureSlots.isEmpty ? source.cachedPhotos.map(\.id) : next.identifiers
            var nextIDs = captureIDsByAsset.isEmpty ? identifiers : identifiers.map(gridID(forAsset:))
            for slot in captureSlots where asset(forGridID: slot.id) == nil { nextIDs.append(slot.id) }
            guard nextIDs != displayedIDs else {
                anchorInitialSnapshot()
                for cell in visibleTiles { refresh(cell) }
                warmNearby()
                checkInitialFrame()
                return
            }
            displayedIDs = nextIDs
            let followBottom = isFollowingBottom || (addedCapture && activeDrag == nil && scrubStart == nil)
            // A new capture slot shifts the existing tiles just like an inserted library asset.
            // Keep slot cleanup silent when a capture is removed or its save fails.
            let animate = didPrepareInitialFrame && previousCaptureIDs.isSubset(of: nextCaptureIDs) && !needsBottom
                && collectionView.window != nil && !UIAccessibility.isReduceMotionEnabled
            var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
            snapshot.appendSections([0])
            snapshot.appendItems(nextIDs)

            applyingSnapshot = true
            gridLayout.followsBottomDuringUpdate = followBottom
            dataSource.apply(snapshot, animatingDifferences: animate) { [weak self] in
                guard let self else { return }
                self.applyingSnapshot = false
                self.gridLayout.followsBottomDuringUpdate = false
                if self.needsBottom {
                    self.anchorInitialSnapshot()
                } else if followBottom, self.canFollowBottom, self.followsNewest || addedCapture {
                    self.followsNewest = true
                    self.scrollToBottom()
                }
                for cell in self.visibleTiles { self.refresh(cell) }
                self.applySnapshotIfNeeded()
                self.finishDeletedAssets()
                self.warmNearby()
                self.checkInitialFrame()
            }
        }

        private func finishDeletedAssets() {
            guard !applyingSnapshot, displayedAssets.result != nil, !source.deletingAssets.isEmpty else { return }
            let removed = source.deletingAssets.filter {
                displayedAssets.index(for: $0) == nil && !displayedIDs.contains(gridID(forAsset: $0))
            }
            guard !removed.isEmpty else { return }
            // Keep the black face through the collection view's removal animation.
            let didRemoveAssets = source.didRemoveAssets
            Task { didRemoveAssets(removed) }
        }

        private func checkInitialFrame() {
            guard canRevealInitialFrame else { return }
            let visible = visibleTiles.compactMap(\.asset)
            if displayedAssets.isEmpty || (!visible.isEmpty && visible.allSatisfy(thumbnails.isResolved)) {
                finishInitialFrame()
            } else if initialFrameTimeout == nil {
                initialFrameTimeout = Task { [weak self] in
                    // iCloud originals can take arbitrarily long. Missing cells can show a placeholder.
                    do { try await Task.sleep(for: .seconds(1.2)) } catch { return }
                    self?.finishInitialFrame()
                }
            }
        }

        private func finishInitialFrame() {
            initialFrameTimeout?.cancel()
            initialFrameTimeout = nil
            guard canRevealInitialFrame else { return }
            didPrepareInitialFrame = true
            Task { [weak self] in
                guard let self, didPrepareInitialFrame, source.assets.result != nil else { return }
                source.initialFrameReady()
            }
        }

        private var canRevealInitialFrame: Bool {
            !didPrepareInitialFrame && !needsBottom && !applyingSnapshot && displayedAssets.result != nil
                && displayedAssets.revision == source.assets.revision && collectionView.window != nil
                && collectionView.bounds.width > 0 && collectionView.bounds.height > 0
        }

        private var visibleTiles: [GalleryCell] { collectionView.visibleCells.compactMap { $0 as? GalleryCell } }

        private var bottomOffset: CGFloat {
            max(-collectionView.adjustedContentInset.top,
                collectionView.contentSize.height - collectionView.bounds.height + collectionView.adjustedContentInset.bottom)
        }

        private var canFollowBottom: Bool {
            scrubStart == nil && activeDrag == nil && !source.viewerVisible && !collectionView.isTracking
                && !collectionView.isDragging && !collectionView.isDecelerating
        }

        private var isFollowingBottom: Bool { followsNewest && canFollowBottom }

        private func anchorInitialSnapshot() {
            guard needsBottom, !applyingSnapshot, !anchoringInitialSnapshot,
                  collectionView.bounds.width > 0, collectionView.bounds.height > 0 else { return }
            anchoringInitialSnapshot = true
            defer { anchoringInitialSnapshot = false }
            scrollToBottom()
            // Cached rows can be visible before the full, much taller PhotoKit snapshot arrives.
            // Keep the startup anchor until that snapshot has been applied and laid out.
            if displayedAssets.result != nil, displayedAssets.revision == source.assets.revision { needsBottom = false }
        }

        private func updateInsets() {
            collectionView.contentInset.top = source.topInset
            collectionView.verticalScrollIndicatorInsets.top = source.topInset
            collectionView.contentInset.bottom = source.bottomInset
            collectionView.verticalScrollIndicatorInsets.bottom = source.bottomInset
            gridLayout.invalidateLayout()
        }

        private func scrollToBottom(animated: Bool = false) {
            guard isViewLoaded else { return }
            collectionView.layoutIfNeeded()
            if abs(collectionView.contentOffset.y - bottomOffset) > 0.5 {
                collectionView.setContentOffset(CGPoint(x: collectionView.contentOffset.x, y: bottomOffset), animated: animated)
            }
        }

        private func requestNewest(animated: Bool) {
            followsNewest = true
            scrollToBottom(animated: animated)
        }

        private func settledFrame(for id: String) -> CGRect? {
            guard !needsBottom, let window = collectionView.window,
                  let path = dataSource.indexPath(for: gridID(forAsset: id)) else { return nil }
            if applyingSnapshot {
                // When the newest item anchors the batch, the layout already defines
                // its final bottom offset. The card and grid can animate together.
                guard source.arrivingAssets.contains(id), gridLayout.followsBottomDuringUpdate, let last = displayedIDs.last,
                      source.arrivingAssets.contains(assetIDsByCapture[last] ?? last),
                      source.assets.revision == displayedAssets.revision,
                      !collectionView.isTracking, !collectionView.isDecelerating,
                      displayedIDs.indices.contains(path.item), displayedIDs[path.item] == gridID(forAsset: id),
                      let frame = gridLayout.bottomAnchoredFrame(at: path, count: displayedIDs.count)
                else { return nil }
                return collectionView.convert(frame, to: window)
            }
            // Layout attributes are available for items outside the visible viewport.
            guard let frame = collectionView.layoutAttributesForItem(at: path)?.frame, !frame.isEmpty else { return nil }
            return collectionView.convert(frame, to: window)
        }

        private func gridID(forAsset id: String) -> String { captureIDsByAsset[id] ?? id }

        private func isDeleting(_ id: String?) -> Bool {
            guard let id else { return false }
            return source.deletingAssets.contains(assetIDsByCapture[id] ?? id)
        }

        private func asset(forGridID id: String) -> PHAsset? {
            guard let index = displayedAssets.index(for: assetIDsByCapture[id] ?? id) else { return nil }
            return displayedAssets[index]
        }

        private func makeCell(in collectionView: UICollectionView, at indexPath: IndexPath, for id: String) -> GalleryCell {
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: GalleryCell.reuseID, for: indexPath) as! GalleryCell
            cell.identifier = id
            refresh(cell, visible: false)
            cell.actionButton.activate = { [weak self, weak cell] in
                guard let self, let cell, !self.isDeleting(cell.identifier), let asset = cell.asset,
                      let frame = cell.frameInWindow, self.scrubStart == nil else { return false }
                if self.source.canAddToDrag {
                    self.source.addToDrag(asset, cell.image, frame)
                    return true
                }
                guard self.source.canSelect(), let index = self.source.assets.index(for: asset.localIdentifier) else {
                    return false
                }
                self.source.open(index, asset, cell.image, frame)
                return true
            }
            cell.actionButton.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "Send to Mac") { [weak self, weak cell] _ in
                guard let self, let cell, !self.isDeleting(cell.identifier), let asset = cell.asset,
                      self.source.canLift() else { return false }
                self.source.send(asset)
                return true
            }]
            return cell
        }

        override func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
            if let cell = cell as? GalleryCell { refresh(cell) }
        }

        private func refresh(_ cell: GalleryCell, visible: Bool = true) {
            guard let id = cell.identifier else { return }
            let deleting = isDeleting(id)
            let cachedThumbnail = displayedCache[assetIDsByCapture[id] ?? id]
            cell.contentView.isHidden = !source.showsCells && cachedThumbnail == nil
            let captureThumbnail = displayedCaptureSlots.first { $0.id == id }?.thumbnail
            guard let asset = asset(forGridID: id) else {
                cell.represent(nil, image: captureThumbnail ?? cachedThumbnail,
                               hiddenAssets: source.hiddenAssets, dimmedAssets: source.dimmedAssets,
                               deleting: deleting, ripple: source.ripple)
                return
            }
            let previous = cell.asset
            let image = thumbnails.cached(asset)
            if previous == nil || previous?.localIdentifier != asset.localIdentifier
                || previous?.modificationDate != asset.modificationDate || previous?.creationDate != asset.creationDate {
                cell.represent(asset, image: image ?? captureThumbnail ?? cachedThumbnail ?? (previous == nil ? cell.image : nil),
                               hiddenAssets: source.hiddenAssets, dimmedAssets: source.dimmedAssets,
                               deleting: deleting, ripple: source.ripple)
            } else {
                cell.present(hides: source.hiddenAssets, dims: source.dimmedAssets, deleting: deleting, ripple: source.ripple)
                if let image { cell.show(image) }
                else if cell.image == nil, let fallback = captureThumbnail ?? cachedThumbnail { cell.show(fallback) }
            }
            thumbnails.load(asset, visible: visible && scrubStart == nil)
        }

        override func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
            guard let asset = (cell as? GalleryCell)?.asset else { return }
            thumbnails.endDisplaying(asset)
        }

        func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
            for path in indexPaths {
                if let id = dataSource.itemIdentifier(for: path), let asset = asset(forGridID: id) {
                    thumbnails.load(asset)
                }
            }
        }

        func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
            for path in indexPaths {
                if let id = dataSource.itemIdentifier(for: path), let asset = asset(forGridID: id) {
                    thumbnails.cancelPrefetch(asset)
                }
            }
        }

        override func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
            followsNewest = scrollView.contentOffset.y >= bottomOffset - 10
        }

        override func scrollViewDidScroll(_ scrollView: UIScrollView) {
            if scrollView.isDragging || scrollView.isDecelerating || scrubStart != nil || stackScrollOffset != nil {
                followsNewest = scrollView.contentOffset.y >= bottomOffset - 10
            }
            warmNearby()
            positionScrollHandle()
        }

        override func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
            guard source.canScroll, scrubStart == nil else { return false }
            followsNewest = false
            Task { [weak self] in
                guard let self else { return }
                for index in self.displayedAssets.indices.prefix(24) { self.thumbnails.load(self.displayedAssets[index]) }
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if gestureRecognizer === stackScroll {
                return source.canAddToDrag
            }
            let x = touch.location(in: collectionView).x
            return source.canScroll && scrollableHeight > 0 && x >= collectionView.bounds.maxX - Self.scrollHandleHitWidth
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            recognizer === stackScroll
        }

        private func handlePrimaryHold(_ event: PhotoGestureEvent) {
            if event.state == .began {
                guard source.canLift(), let window = collectionView.window else { return }
                let point = collectionView.convert(event.location, from: window)
                guard let path = collectionView.indexPathForItem(at: point),
                      let cell = collectionView.cellForItem(at: path) as? GalleryCell,
                      !isDeleting(cell.identifier), let asset = cell.asset, let frame = cell.frameInWindow else { return }
                activeDrag = (asset, cell.image, frame)
            }
            guard let drag = activeDrag else { return }
            source.drag(event, drag.asset, drag.image, drag.frame)
            if event.state == .ended || event.state == .cancelled || event.state == .failed {
                activeDrag = nil
                stackScrollOffset = nil
            }
        }

        @objc private func scrollWhileDragging(_ pan: UIPanGestureRecognizer) {
            guard source.canAddToDrag else {
                stackScrollOffset = nil
                return
            }
            switch pan.state {
            case .began:
                stackScrollOffset = collectionView.contentOffset.y
            case .changed, .ended:
                guard let start = stackScrollOffset else { return }
                let offset = start - pan.translation(in: collectionView).y
                let y = min(bottomOffset, max(-collectionView.adjustedContentInset.top, offset))
                collectionView.contentOffset = CGPoint(x: collectionView.contentOffset.x, y: y)
                if pan.state == .ended { stackScrollOffset = nil }
            case .cancelled, .failed:
                stackScrollOffset = nil
            default:
                break
            }
        }

        @objc private func scrubScrollIndicator(_ gesture: UILongPressGestureRecognizer) {
            let y = gesture.location(in: collectionView).y - collectionView.bounds.minY
            switch gesture.state {
            case .began:
                scrubStart = (y, scrollProgress)
                collectionView.setContentOffset(collectionView.contentOffset, animated: false)
                scrollHandle.isHidden = false
                collectionView.bringSubviewToFront(scrollHandle)
                positionScrollHandle()
            case .changed:
                guard let start = scrubStart else { return }
                let track = handleTrack
                let movement = y - start.y
                // Keep the point that was grabbed, while still reaching either end of the track.
                let distance = movement < 0 ? start.y - track.min : track.max - start.y
                let remaining = movement < 0 ? start.progress : 1 - start.progress
                let progress = min(1, max(0, start.progress + movement * remaining / max(1, distance)))
                let offset = progress * scrollableHeight - collectionView.adjustedContentInset.top
                collectionView.setContentOffset(CGPoint(x: collectionView.contentOffset.x, y: offset), animated: false)
            case .ended, .cancelled, .failed:
                guard scrubStart != nil else { return }
                scrubStart = nil
                scrollHandle.isHidden = true
                collectionView.flashScrollIndicators()
                for cell in visibleTiles {
                    if let asset = cell.asset { thumbnails.load(asset, visible: true) }
                }
            default:
                break
            }
        }

        private var scrollableHeight: CGFloat { max(0, bottomOffset + collectionView.adjustedContentInset.top) }

        private var scrollProgress: CGFloat {
            min(1, max(0, (collectionView.contentOffset.y + collectionView.adjustedContentInset.top) / max(1, scrollableHeight)))
        }

        private var handleTrack: (min: CGFloat, max: CGFloat) {
            let top = collectionView.verticalScrollIndicatorInsets.top + 4
            let bottom = collectionView.bounds.height - collectionView.verticalScrollIndicatorInsets.bottom - 4
            return (top, max(top, bottom))
        }

        private func positionScrollHandle() {
            guard scrubStart != nil else { return }
            let track = handleTrack
            let length = track.max - track.min
            let thumb = min(length, max(36, length * collectionView.bounds.height / max(1, collectionView.contentSize.height)))
            scrollHandle.frame = CGRect(x: collectionView.bounds.maxX - 12,
                                        y: collectionView.bounds.minY + track.min + (length - thumb) * scrollProgress,
                                        width: 8, height: thumb)
        }

        private func warmNearby() {
            let stride = gridLayout.rowStride
            let assets = displayedAssets
            guard !needsBottom, !applyingSnapshot, stride > BottomAlignedGridLayout.spacing,
                  collectionView.bounds.height > 0, !assets.isEmpty else { return }
            let page = max(1, Int(ceil(collectionView.bounds.height / stride)))
            let top = gridLayout.row(at: collectionView.contentOffset.y)
            guard lastWarmRow.map({ abs($0 - top) >= max(1, page / 2) }) ?? true else { return }
            let firstPass = lastWarmRow == nil
            lastWarmRow = top
            let columns = BottomAlignedGridLayout.columns
            let lower = min(assets.count, gridLayout.firstItem(in: max(0, top - page)))
            let upper = min(assets.count, gridLayout.firstItem(in: top + 2 * page))
            let edge = page * columns
            let recentCount = source.recentCapacity
            warming?.cancel()
            warming = Task { [weak self] in
                let next = await Task.detached(priority: .utility) {
                    let indexes = Set(lower..<max(lower, upper)).union(assets.indices.prefix(edge))
                        .union(assets.indices.suffix(max(edge, recentCount)))
                    return indexes.sorted().map { assets[$0] }
                }.value
                guard !Task.isCancelled, let self else { return }
                self.thumbnails.warm(next)
                if firstPass {
                    for index in assets.indices.suffix(recentCount) { self.thumbnails.loadForRecentCache(assets[index]) }
                    for index in assets.indices.prefix(edge) { self.thumbnails.load(assets[index]) }
                }
            }
        }
    }
}

final class BottomAlignedGridLayout: UICollectionViewLayout {
    static let columns = 3
    static let spacing: CGFloat = 3
    var followsBottomDuringUpdate = false

    private var itemCount = 0
    private var itemSide: CGFloat = 0
    private var topPadding: CGFloat = 0
    private var leadingSlots = 0
    private var contentSize = CGSize.zero
    var rowStride: CGFloat { itemSide + Self.spacing }

    static func leadingSlots(for count: Int) -> Int { (columns - count % columns) % columns }

    static func itemSide(for width: CGFloat, scale: CGFloat) -> CGFloat {
        let available = max(0, width - spacing * CGFloat(columns + 1))
        return (available / CGFloat(columns) * scale).rounded(.down) / scale
    }

    static func thumbnailTarget(for side: CGFloat, scale: CGFloat) -> CGFloat {
        min(960, (side * max(3, scale)).rounded(.up))
    }

    static func recentCapacity(for viewport: CGSize, bottomInset: CGFloat, scale: CGFloat) -> Int {
        let stride = max(1, itemSide(for: viewport.width, scale: scale) + spacing)
        let visibleRows = Int(ceil(max(0, viewport.height - bottomInset) / stride))
        return min(12, max(7, visibleRows + 3)) * columns
    }

    override func prepare() {
        super.prepare()
        guard let collectionView else { return }
        let size = collectionView.bounds.size
        let insets = collectionView.adjustedContentInset
        itemCount = collectionView.numberOfSections > 0 ? collectionView.numberOfItems(inSection: 0) : 0
        itemSide = Self.itemSide(for: size.width, scale: max(1, collectionView.traitCollection.displayScale))
        // Read left to right, with the newest photo always in the bottom-right slot.
        leadingSlots = Self.leadingSlots(for: itemCount)
        let rows = (itemCount + leadingSlots) / Self.columns
        let gridHeight = max(0, CGFloat(rows) * rowStride - Self.spacing)
        // At the newest photos, the canvas extends underneath the top bar even for a short library.
        // Scrolling to the top inset remains a distinct user action.
        topPadding = max(0, size.height - insets.bottom - gridHeight)
        contentSize = CGSize(width: size.width, height: topPadding + gridHeight)
    }

    override var collectionViewContentSize: CGSize { contentSize }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        collectionView?.bounds.size != newBounds.size
    }

    override func targetContentOffset(forProposedContentOffset proposedContentOffset: CGPoint) -> CGPoint {
        guard followsBottomDuringUpdate, let collectionView else { return proposedContentOffset }
        let insets = collectionView.adjustedContentInset
        let bottom = contentSize.height - collectionView.bounds.height + insets.bottom
        return CGPoint(x: proposedContentOffset.x, y: max(-insets.top, bottom))
    }

    func bottomAnchoredFrame(at path: IndexPath, count: Int) -> CGRect? {
        guard count == itemCount, let collectionView,
              let frame = layoutAttributesForItem(at: path)?.frame else { return nil }
        let target = targetContentOffset(forProposedContentOffset: collectionView.contentOffset)
        return frame.offsetBy(dx: 0, dy: collectionView.contentOffset.y - target.y)
    }

    func row(at y: CGFloat) -> Int { max(0, Int(floor((y - topPadding) / rowStride))) }

    func firstItem(in row: Int) -> Int { min(itemCount, max(0, row * Self.columns - leadingSlots)) }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard itemCount > 0, itemSide > 0, rect.maxY > topPadding, rect.minY < contentSize.height else { return [] }
        let start = firstItem(in: row(at: rect.minY))
        let end = firstItem(in: row(at: rect.maxY) + 1)
        return (start..<end).compactMap { index in
            let attributes = layoutAttributesForItem(at: IndexPath(item: index, section: 0))
            return attributes.flatMap { $0.frame.intersects(rect) ? $0 : nil }
        }
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard indexPath.section == 0, (0..<itemCount).contains(indexPath.item) else { return nil }
        let slot = leadingSlots + indexPath.item
        let attributes = UICollectionViewLayoutAttributes(forCellWith: indexPath)
        attributes.frame = CGRect(x: Self.spacing + CGFloat(slot % Self.columns) * rowStride,
                                  y: topPadding + CGFloat(slot / Self.columns) * rowStride,
                                  width: itemSide, height: itemSide)
        return attributes
    }
}

private final class PhotoCollectionView: UICollectionView {
    var didScrollForAccessibility: (() -> Void)?

    override func touchesShouldCancel(in view: UIView) -> Bool {
        view is GalleryCell.PhotoButton || super.touchesShouldCancel(in: view)
    }

    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        guard super.accessibilityScroll(direction) else { return false }
        didScrollForAccessibility?()
        return true
    }
}

private final class GalleryCell: UICollectionViewCell {
    static let reuseID = "GalleryPhoto"
    let actionButton = PhotoButton()
    private let artworkView = UIView()
    private let imageView = UIImageView()
    private let videoBadge = UIImageView(image: UIImage(systemName: "play.fill",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)))
    private var hiddenAssets: Set<String> = []
    private var deleting = false
    private var ripple = PhonePortalRipple.defaultValue
    private var rippleView: (UIView & UIContentView)?
    var identifier: String?
    private(set) var asset: PHAsset?
    private(set) var image: UIImage?

    var frameInWindow: CGRect? {
        window.map { convert(bounds, to: $0) }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = false
        contentView.clipsToBounds = true
        artworkView.isUserInteractionEnabled = false
        contentView.addSubview(artworkView)
        imageView.contentMode = .scaleToFill
        imageView.preferredImageDynamicRange = .standard
        artworkView.addSubview(imageView)
        videoBadge.tintColor = .white
        videoBadge.contentMode = .center
        videoBadge.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        videoBadge.layer.cornerRadius = 10
        videoBadge.isHidden = true
        artworkView.addSubview(videoBadge)
        contentView.addSubview(actionButton)
        isAccessibilityElement = false
        actionButton.isAccessibilityElement = true
        actionButton.addTarget(actionButton, action: #selector(PhotoButton.activateFromTouch), for: .touchUpInside)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }

    func represent(_ asset: PHAsset?, image: UIImage?, hiddenAssets: Set<String>, dimmedAssets: Set<String>,
                   deleting: Bool, ripple: PhonePortalRipple) {
        self.asset = asset
        actionButton.isUserInteractionEnabled = asset != nil
        actionButton.isAccessibilityElement = asset != nil
        actionButton.accessibilityLabel = asset?.photoTitle
        self.image = image
        imageView.image = image
        present(hides: hiddenAssets, dims: dimmedAssets, deleting: deleting, ripple: ripple)
        setNeedsLayout()
    }

    func present(hides assetIDs: Set<String>, dims dimmedAssets: Set<String>, deleting: Bool, ripple: PhonePortalRipple,
                 animating: Bool = false) {
        hiddenAssets = assetIDs
        self.deleting = deleting
        self.ripple = ripple
        let dimmed = asset.map { dimmedAssets.contains($0.localIdentifier) } ?? false
        let alpha: CGFloat = dimmed ? portalLiftedTileOpacity : 1
        if artworkView.alpha != alpha {
            if animating {
                UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                    self.artworkView.alpha = alpha
                }
            } else {
                artworkView.layer.removeAnimation(forKey: "opacity")
                artworkView.alpha = alpha
            }
        }
        updatePresentation()
    }

    func show(_ image: UIImage) {
        guard self.image !== image else { return }
        self.image = image
        imageView.image = image
        updatePresentation()
        setNeedsLayout()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        identifier = nil
        asset = nil
        image = nil
        artworkView.layer.removeAnimation(forKey: "opacity")
        artworkView.alpha = 1
        imageView.image = nil
        videoBadge.isHidden = true
        rippleView?.removeFromSuperview()
        rippleView = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let box = contentView.bounds
        artworkView.frame = box
        if let image, image.size.width > 0, image.size.height > 0 {
            let scale = max(box.width / image.size.width, box.height / image.size.height)
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            imageView.frame = CGRect(x: (box.width - size.width) / 2,
                                     y: size.height > size.width ? 0 : (box.height - size.height) / 2,
                                     width: size.width, height: size.height)
        } else {
            imageView.frame = box
        }
        rippleView?.frame = rippleFrame(for: box)
        videoBadge.frame = CGRect(x: box.maxX - 25, y: box.maxY - 25, width: 20, height: 20)
        actionButton.frame = box
    }

    private func updatePresentation() {
        let hidden = deleting || (asset.map { hiddenAssets.contains($0.localIdentifier) } ?? false)
        let box = contentView.bounds
        if !hidden, !box.isEmpty, let frame = frameInWindow, ripple.affects(frame) {
            let margin = PortalRefraction.sampleOffset
            let expanded = rippleFrame(for: frame)
            let videoSymbol = asset?.mediaType == .video ? videoBadge.image : nil
            let configuration = UIHostingConfiguration {
                PhotoCard(image: image, size: box.size, cornerRadius: 0, cropped: true, clearBackground: image != nil)
                    .overlay(alignment: .bottomTrailing) {
                        if let videoSymbol {
                            Image(uiImage: videoSymbol).renderingMode(.template).foregroundStyle(.white)
                                .frame(width: 20, height: 20)
                                .background(.black.opacity(0.55), in: .circle)
                                .padding(5)
                        }
                    }
                    .padding(.horizontal, margin.width)
                    .padding(.vertical, margin.height)
                    .drawingGroup()
                    .modifier(PortalRefraction(tileFrame: expanded, hasTransparentMargin: true))
                    .environment(\.phonePortalRipple, ripple)
                    .ignoresSafeArea()
            }.margins(.all, 0)
            if let rippleView {
                rippleView.configuration = configuration
            } else {
                let overlay = configuration.makeContentView()
                overlay.isUserInteractionEnabled = false
                overlay.accessibilityElementsHidden = true
                overlay.frame = rippleFrame(for: box)
                artworkView.insertSubview(overlay, belowSubview: videoBadge)
                rippleView = overlay
            }
        } else {
            rippleView?.removeFromSuperview()
            rippleView = nil
        }
        imageView.isHidden = hidden || rippleView != nil
        videoBadge.isHidden = hidden || rippleView != nil || asset?.mediaType != .video
        contentView.clipsToBounds = rippleView == nil
        if deleting {
            contentView.backgroundColor = .black
        } else {
            contentView.backgroundColor = hidden || rippleView != nil || image != nil ? .clear : .tertiarySystemFill
        }
    }

    private func rippleFrame(for frame: CGRect) -> CGRect {
        let margin = PortalRefraction.sampleOffset
        return frame.insetBy(dx: -margin.width, dy: -margin.height)
    }

    final class PhotoButton: UIButton {
        var activate: (() -> Bool)?

        @objc func activateFromTouch() { _ = activate?() }

        override func accessibilityActivate() -> Bool { activate?() == true }
    }
}

@MainActor private final class GridThumbnails {
    private final class Entry {
        let image: UIImage
        let modified: Date?

        init(_ image: UIImage, asset: PHAsset) {
            self.image = image
            modified = asset.modificationDate
        }
    }

    private struct Request {
        let id: PHImageRequestID
        let token: UUID
        let networkAllowed: Bool
        let modified: Date?
    }

    private let photos: PortalPhotos
    private let localOptions = PHImageRequestOptions()
    private let networkOptions = PHImageRequestOptions()
    private let prepared = NSCache<NSString, Entry>()
    private var target = CGSize.zero
    private var requests: [String: Request] = [:]
    private var warmed: [String: PHAsset] = [:]
    private var unavailable: Set<String> = []
    var onImage: ((PHAsset, UIImage) -> Void)?
    var onUnavailable: (() -> Void)?
    var isVisible: ((PHAsset) -> Bool)?

    init(photos: PortalPhotos) {
        self.photos = photos
        for options in [localOptions, networkOptions] {
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .fast
        }
        networkOptions.isNetworkAccessAllowed = true
        prepared.totalCostLimit = 48 * 1024 * 1024
        prepared.countLimit = 220
    }

    func resize(to size: CGSize) -> Bool {
        guard target != size else { return false }
        resetRequests()
        prepared.removeAllObjects()
        target = size
        return true
    }

    func resetRequests() {
        for request in requests.values { photos.images.cancelImageRequest(request.id) }
        if !warmed.isEmpty {
            photos.images.stopCachingImages(for: Array(warmed.values), targetSize: target,
                                             contentMode: .aspectFill, options: localOptions)
        }
        warmed = [:]
        requests = [:]
        unavailable = []
    }

    func cached(_ asset: PHAsset) -> UIImage? {
        entry(for: asset)?.image ?? photos.cachedThumbnail(for: asset, atPixels: Int(target.width))
    }

    func isResolved(_ asset: PHAsset) -> Bool {
        cached(asset) != nil || unavailable.contains(asset.localIdentifier)
    }

    func load(_ asset: PHAsset, visible: Bool = false) {
        if let pending = requests[asset.localIdentifier], pending.modified != asset.modificationDate {
            cancel(asset, pending)
        }
        guard cached(asset) == nil else { return }
        request(asset, network: visible && unavailable.contains(asset.localIdentifier))
    }

    func loadForRecentCache(_ asset: PHAsset) {
        guard photos.needsRecentThumbnail(for: asset, atPixels: Int(target.width)) else { return }
        if let loaded = entry(for: asset) {
            photos.cacheThumbnail(loaded.image, for: asset, atPixels: Int(target.width))
        } else {
            load(asset)
        }
    }

    func cancelPrefetch(_ asset: PHAsset) {
        guard let pending = requests[asset.localIdentifier], !pending.networkAllowed, isVisible?(asset) != true,
              !photos.needsRecentThumbnail(for: asset, atPixels: Int(target.width)) else { return }
        cancel(asset, pending)
    }

    func endDisplaying(_ asset: PHAsset) {
        guard let pending = requests[asset.localIdentifier], pending.networkAllowed,
              !photos.needsRecentThumbnail(for: asset, atPixels: Int(target.width)) else { return }
        cancel(asset, pending)
    }

    private func cancel(_ asset: PHAsset, _ pending: Request) {
        photos.images.cancelImageRequest(pending.id)
        requests.removeValue(forKey: asset.localIdentifier)
    }

    func warm(_ assets: [PHAsset]) {
        let next = Dictionary(uniqueKeysWithValues: assets.map { ($0.localIdentifier, $0) })
        let expired = warmed.values.filter { asset in
            guard let replacement = next[asset.localIdentifier] else { return true }
            return replacement.modificationDate != asset.modificationDate
        }
        let added = next.values.filter { asset in
            guard let previous = warmed[asset.localIdentifier] else { return true }
            return previous.modificationDate != asset.modificationDate
        }
        if !expired.isEmpty {
            photos.images.stopCachingImages(for: expired, targetSize: target, contentMode: .aspectFill, options: localOptions)
            for asset in expired where next[asset.localIdentifier] == nil { cancelPrefetch(asset) }
        }
        if !added.isEmpty {
            photos.images.startCachingImages(for: added, targetSize: target, contentMode: .aspectFill, options: localOptions)
        }
        warmed = next
    }

    private func entry(for asset: PHAsset) -> Entry? {
        guard let entry = prepared.object(forKey: asset.localIdentifier as NSString),
              entry.modified == asset.modificationDate else { return nil }
        return entry
    }

    private func request(_ asset: PHAsset, network: Bool, preferPNG: Bool = true) {
        let key = asset.localIdentifier
        guard target.width > 0, requests[key] == nil else { return }
        let token = UUID()
        let id: PHImageRequestID
        if preferPNG, asset.isPNG {
            // Preserve the full aspect ratio so the same transparent bitmap can open the viewer.
            let aspect = CGFloat(max(asset.pixelWidth, asset.pixelHeight)) / CGFloat(max(1, min(asset.pixelWidth, asset.pixelHeight)))
            let pixels = Int(min(max(660, target.width), target.width * max(1, aspect)).rounded(.up))
            id = PNGPhotoPreview.request(asset, using: photos.images, pixelLimit: pixels, hdr: false, network: network) { [weak self] preview in
                guard let self, self.requests[key]?.token == token else { return }
                switch preview {
                case .image(let bitmap):
                    self.store(UIImage(cgImage: bitmap), for: asset)
                case .unsupported:
                    self.requests.removeValue(forKey: key)
                    self.request(asset, network: network, preferPNG: false)
                case .unavailable(let isInCloud):
                    self.receive(nil, asset: asset, token: token, degraded: false, cancelled: false, isInCloud: isInCloud)
                case .cancelled:
                    self.requests.removeValue(forKey: key)
                }
            }
        } else {
            id = photos.images.requestImage(for: asset, targetSize: target, contentMode: .aspectFill,
                                            options: network ? networkOptions : localOptions) { [weak self] image, info in
                let degraded = info?[PHImageResultIsDegradedKey] as? Bool ?? false
                let cancelled = info?[PHImageCancelledKey] as? Bool ?? false
                let isInCloud = info?[PHImageResultIsInCloudKey] as? Bool ?? false
                DispatchQueue.main.async {
                    self?.receive(image, asset: asset, token: token, degraded: degraded, cancelled: cancelled, isInCloud: isInCloud)
                }
            }
        }
        requests[key] = Request(id: id, token: token, networkAllowed: network, modified: asset.modificationDate)
    }

    private func receive(_ image: UIImage?, asset: PHAsset, token: UUID, degraded: Bool, cancelled: Bool, isInCloud: Bool) {
        let key = asset.localIdentifier
        guard let pending = requests[key], pending.token == token else { return }
        // PhotoKit may yield a temporary result even when requesting the high-quality representation.
        if degraded && !isInCloud && !cancelled { return }
        if cancelled {
            requests.removeValue(forKey: key)
            return
        }
        guard let image, !degraded else {
            requests.removeValue(forKey: key)
            let needsNetwork = isVisible?(asset) == true
                || (isInCloud && photos.needsRecentThumbnail(for: asset, atPixels: Int(target.width)))
            if !pending.networkAllowed && needsNetwork {
                request(asset, network: true)
            } else {
                unavailable.insert(key)
                onUnavailable?()
            }
            return
        }

        image.prepareForDisplay { [weak self] ready in
            DispatchQueue.main.async {
                guard let self, self.requests[key]?.token == token else { return }
                self.store(ready ?? image, for: asset)
            }
        }
    }

    private func store(_ image: UIImage, for asset: PHAsset) {
        let key = asset.localIdentifier
        requests.removeValue(forKey: key)
        unavailable.remove(key)
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? Int(image.size.width * image.size.height * 4)
        prepared.setObject(Entry(image, asset: asset), forKey: key as NSString, cost: cost)
        onImage?(asset, image)
        photos.cacheThumbnail(image, for: asset, atPixels: Int(target.width))
    }
}
