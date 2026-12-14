import SwiftUI
import UniformTypeIdentifiers

struct PortalClipboard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var outgoing: PhoneOutgoingTransfer
    @ScaledMetric(relativeTo: .title) private var iconSize: CGFloat = 38
    @ScaledMetric(relativeTo: .body) private var pasteWidth: CGFloat = 102
    @State private var loadingClipboard: Task<Void, Never>?
    @State private var showsLoadingIndicator = false
    @State private var pasteReveal: PasteReveal?
    @State private var finger: Finger?
    @State private var stage: Stage?
    @State private var footerHeight = PortalFooterAction.diameter
    @State private var displacedCard: PortalLink.PhoneClipboardCard?
    @State private var liftedID: UUID?
    @State private var artworkStartedAt = CACurrentMediaTime()
    @State private var boardPauseDuration: TimeInterval = 0
    @ObservedObject var link: PortalLink
    let portal: PortalControls
    let effects: PortalEffects
    let safeArea: EdgeInsets
    let screenTopInset: CGFloat

    private static let artworkAmplitude = 2.0

    private enum CardSurface { case resting, lifted, ghost }
    private enum DragPhase { case held, loading, waiting, returning, confirmed, discarding }

    private struct Finger {
        let id = UUID()
        let startedAt = CACurrentMediaTime()
        var boardFrozenAt = CACurrentMediaTime()
        let direction: PortalLink.ClipboardDirection
        var center: CGPoint
        var pull: Double
        let source: ClipboardCard?
        let origin: CGPoint
        var transferID: UUID?
        var phoneCardID: UUID?
        var touchStart: CGPoint?
        var touchLocation: CGPoint?
        var parkedCenter: CGPoint?
        var bottomPull = 0.0
        var localOnly = false
        var phase: DragPhase = .held
        var macLanding: ClipboardCard?
        var isPlaceholder: Bool { source == nil }
        var isOverBottom: Bool { bottomPull > Double(PortalAppearance.approachStart) }
    }

    private struct PlaceholderDrop {
        let movement: CGSize
        let stage: Stage
    }

    private struct PasteReveal {
        static let cardSizedProgress = 0.72

        let target: PhoneCardLayer.ID
        let previous: PhoneCardLayer?
        var progress: Double = 0
    }

    private struct PhoneCardLayer: Identifiable {
        enum ID: Hashable { case preview(UUID), placeholder }

        let card: PortalLink.PhoneClipboardCard?
        var id: ID { card.map { .preview($0.id) } ?? .placeholder }
    }

    private struct Stage: Equatable {
        let bounds: CGRect
        let safeArea: EdgeInsets
        let footerHeight: CGFloat

        var width: CGFloat {
            let centeredSpace = bounds.height - 2 * max(safeArea.top, safeArea.bottom)
            return min(270, max(96, bounds.width * 0.67), max(96, centeredSpace * 1.1))
        }
        var fallbackSize: CGSize {
            let footer = safeArea.bottom + PortalFooterAction.diameter + PortalFooterAction.spacing
            let available = bounds.height - 2 * max(safeArea.top, footer)
            // Leave vertical room for the tilted card above Paste on compact displays.
            let longSide = min(width, max(60, available / 1.1))
            return CGSize(width: longSide / 1.35, height: longSide)
        }
        var fallbackCornerRadius: CGFloat { fallbackSize.width * 0.29 }
        var center: CGPoint { CGPoint(x: bounds.width / 2, y: bounds.height / 2) }
        var bottomTarget: PortalBottomTarget { PortalBottomTarget(bounds: bounds, footerInset: safeArea.bottom) }
        private var mediaBounds: CGRect {
            let padding: CGFloat = 12
            let top = safeArea.top + padding
            let bottom = bounds.height - safeArea.bottom - footerHeight - padding
            return CGRect(x: safeArea.leading + padding, y: top,
                          width: max(0, bounds.width - safeArea.leading - safeArea.trailing - 2 * padding),
                          height: max(0, bottom - top))
        }

        func mediaSize(for aspect: CGFloat) -> CGSize {
            let area = fallbackSize.width * fallbackSize.height
            let width = min(sqrt(area * aspect), mediaBounds.width, mediaBounds.height * aspect)
            return CGSize(width: width, height: width / aspect)
        }

        func position(for card: ClipboardCard, atEdge: Bool = false) -> CGPoint {
            let preferred = atEdge ? edge(for: card.size) : center
            guard card.image != nil else { return preferred }
            let halfHeight = card.size.height / 2
            let y = max(mediaBounds.minY + halfHeight, min(preferred.y, mediaBounds.maxY - halfHeight))
            return CGPoint(x: atEdge ? preferred.x : mediaBounds.midX, y: y)
        }

        private func edge(for cardSize: CGSize) -> CGPoint {
            let rise = min(126, bounds.height * 0.16, max(0, center.y - safeArea.top - cardSize.height * 0.6))
            let visible = min(92, max(cardSize.width * 0.37, min(44, cardSize.width)))
            return CGPoint(x: -cardSize.width / 2 + visible, y: center.y - rise)
        }
        func global(_ local: CGPoint) -> CGPoint {
            CGPoint(x: bounds.minX + local.x, y: bounds.minY + local.y)
        }

        func local(_ global: CGPoint) -> CGPoint {
            CGPoint(x: global.x - bounds.minX, y: global.y - bounds.minY)
        }
    }

    private struct ClipboardGrip: ViewModifier {
        @Environment(\.portalArtworkTime) private var time
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        let center: CGPoint
        let target: CGPoint?
        let startedAt: TimeInterval

        func body(content: Content) -> some View {
            content.position(Self.position(from: center, to: target,
                                           elapsed: (time ?? startedAt) - startedAt,
                                           reduceMotion: reduceMotion))
        }

        static func position(from center: CGPoint, to target: CGPoint?, elapsed: TimeInterval,
                             reduceMotion: Bool) -> CGPoint {
            guard let target else { return center }
            let progress = reduceMotion ? 1 : PortalHeldMotion.easeInOut(elapsed / 0.28)
            return CGPoint(x: center.x + (target.x - center.x) * progress,
                           y: center.y + (target.y - center.y) * progress)
        }
    }

    private var showsBottomPrompt: Bool { finger?.isOverBottom == true || effects.bottomUsesFooter }
    private var screenBackground: Color { Color(uiColor: .systemGroupedBackground) }

    private var gridBackdrop: some View {
        ZStack {
            screenBackground
            ClipboardGrid(major: false, displayScale: displayScale, screenTopInset: screenTopInset)
                .stroke(Color.gray.opacity(colorScheme == .dark ? 0.11 : 0.09), lineWidth: 1 / displayScale)
            ClipboardGrid(major: true, displayScale: displayScale, screenTopInset: screenTopInset)
                .stroke(Color.gray.opacity(colorScheme == .dark ? 0.34 : 0.26), lineWidth: 0.5)
        }
        .modifier(PortalRefraction())
    }

    var body: some View {
        GeometryReader { geometry in
            let stage = Stage(bounds: geometry.frame(in: .global), safeArea: safeArea, footerHeight: footerHeight)
            board(stage)
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped()
                .onChange(of: stage, initial: true) { _, value in self.stage = value }
        }
        .background {
            gridBackdrop
                .ignoresSafeArea(.container)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottom) {
            pasteFooter.modifier(PortalBurnFooter(hidden: showsBottomPrompt))
        }
        .task {
            while !Task.isCancelled {
                link.refreshClipboardOffers()
                do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            }
        }
        .task(id: loadingClipboard != nil) {
            showsLoadingIndicator = false
            guard loadingClipboard != nil else { return }
            do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
            showsLoadingIndicator = true
        }
        .task(id: pasteReveal?.target) {
            guard let target = pasteReveal?.target else { return }
            withAnimation(.easeInOut(duration: 0.43), completionCriteria: .removed) {
                pasteReveal?.progress = 1
            } completion: {
                if pasteReveal?.target == target { pasteReveal = nil }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                if finger?.phase == .held { returnCard() }
                link.cancelClipboardDrag()
            }
            if phase == .background { cancelClipboardLoading() }
        }
        .onChange(of: finger?.id) { _, id in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { liftedID = id }
        }
        .onChange(of: link.clipboardTabVisible) { _, visible in
            if !visible { leaveBoard() }
        }
        .onChange(of: link.clipboardDrag?.id) { _, _ in reconcileDrag() }
        .onChange(of: link.clipboardActivity) { _, _ in reconcileDrag() }
        .task(id: link.clipboardDrag?.confirmationAt) {
            guard let drag = link.clipboardDrag, let start = drag.confirmationAt else { return }
            do { try await Task.sleep(for: .seconds(max(0, start - CACurrentMediaTime()))) } catch { return }
            guard finger?.transferID == drag.id, let stage else { return }
            confirmDrop(in: stage)
        }
        .onDisappear(perform: leaveBoard)
        .onAppear { reconcileDrag() }
    }

    private var pasteFooter: some View {
        let error = link.clipboardNotice.flatMap { $0.success ? nil : $0.text }
        return VStack(spacing: PortalFooterAction.spacing) {
            if link.clipboardActivity != nil || error != nil {
                PortalClipboardStatus(link: link, error: error,
                                      cancel: finger?.phase == .waiting ? nil : cancelPendingTransfer)
            } else if link.status == .connected && !link.supportsClipboardDrag {
                Text("Update Portal on your Mac to drag clipboard items.")
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
            }
            ZStack {
                Color.clear
                    .modifier(PortalFooterCapsule())
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                ClipboardPasteControl(colorScheme: colorScheme) { loadClipboard($0) }
                    .id(colorScheme)
                    .padding(1)
                    .disabled(finger != nil)
            }
            .frame(width: min(pasteWidth, 300), height: PortalFooterAction.diameter)
        }
        .padding(.horizontal, 16)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { footerHeight = $0 }
        .padding(.bottom, safeArea.bottom)
    }

    private var cardMotion: Animation { .easeInOut(duration: reduceMotion ? 0.15 : 0.29) }
    private var ghostMotion: Animation { .easeInOut(duration: reduceMotion ? 0.15 : 0.18) }

    private struct PasteRetirement: ViewModifier, Animatable {
        var progress: Double

        var animatableData: Double {
            get { progress }
            set { progress = newValue }
        }

        func body(content: Content) -> some View {
            let start = PasteReveal.cardSizedProgress
            let fade = min(1, max(0, (progress - start) / (1 - start)))
            content.opacity(1 - fade)
        }
    }

    private struct PasteMask: ViewModifier, Animatable {
        var progress: Double
        let size: CGSize
        let cornerRadius: CGFloat
        // Give the card's shadow room inside the mask's rendering bounds.
        private let bleed = 2 * PortalFilePreview.shadowRadius + 7

        var animatableData: Double {
            get { progress }
            set { progress = newValue }
        }

        func body(content: Content) -> some View {
            let cardSized = PasteReveal.cardSizedProgress
            let shapeProgress = min(1, max(0, progress / cardSized))
            let overflow = bleed * min(1, max(0, (progress - cardSized) / (1 - cardSized)))
            let diameter: CGFloat = 2
            let width = diameter + (size.width - diameter) * shapeProgress
            let height = diameter + (size.height - diameter) * shapeProgress
            let radius = diameter / 2 + (cornerRadius - diameter / 2) * shapeProgress

            content
                .padding(bleed)
                .mask {
                    RoundedRectangle(cornerRadius: radius + overflow, style: .continuous)
                        .frame(width: width + 2 * overflow, height: height + 2 * overflow)
                        .blur(radius: 1 + 10 * min(1, shapeProgress * 3))
                }
                .padding(-bleed)
        }
    }

    @ViewBuilder private func revealing(_ artwork: some View, layer: PhoneCardLayer, size: CGSize,
                                        cornerRadius: CGFloat) -> some View {
        if let reveal = pasteReveal, reveal.target == layer.id {
            artwork.modifier(PasteMask(progress: reveal.progress, size: size, cornerRadius: cornerRadius))
        } else {
            artwork
        }
    }

    @ViewBuilder private func board(_ stage: Stage) -> some View {
        let receiving = finger?.direction == .toPhone
        let sending = finger?.direction == .toMac
        let returning = finger?.phase == .returning
        let confirmed = finger?.phase == .confirmed
        let discarding = finger?.phase == .discarding
        let overBottom = finger?.isOverBottom == true
        let phoneGhost = (sending && !confirmed) || (receiving && !returning)
        let landingGlassOnMac = finger?.macLanding.map { $0.image == nil } == true
        let returningGlassToMac = receiving && returning && finger?.source?.image == nil
        let macGhost = landingGlassOnMac || returningGlassToMac ||
            (finger != nil && !returning && !confirmed && !overBottom && !discarding)
        let phoneReplaced = receiving && confirmed
        let peerAvailable = link.clipboardTabVisible && link.status == .connected && link.supportsClipboardDrag &&
            link.pairedTransferQueueID != nil && !link.isTransferring && !outgoing.isActive
        let remote = peerAvailable ? link.macClipboardOffer : nil
        let current = PhoneCardLayer(card: receiving ? displacedCard : link.phoneClipboardCard)
        let reveal = finger == nil ? pasteReveal.flatMap { $0.target == current.id ? $0 : nil } : nil
        let phoneLayers = reveal?.previous.map { [$0, current] } ?? [current]

        ZStack {
            ForEach(phoneLayers) { layer in
                let retiring = layer.id != current.id
                let surface: CardSurface = phoneGhost ? .ghost : .resting
                Group {
                    if let local = layer.card {
                        let card = ClipboardCard(preview: local.preview, stage: stage, phone: local)
                        boardCard(revealing(previewCard(card, stage: stage, surface: surface), layer: layer,
                                            size: card.size, cornerRadius: card.cornerRadius(in: stage)),
                                  size: card.size, position: stage.position(for: card),
                                  angle: rotation(for: card, text: -7), source: .phone,
                                  ghost: phoneGhost, hasGlassSurface: card.image == nil,
                                  interactive: !receiving, stage: stage)
                            .accessibilityLabel("iPhone clipboard")
                            .accessibilityValue(local.preview.text ?? String(localized: kindLabel(local.preview.kind)))
                            .accessibilityAction(named: Text("Send to Mac")) { accessibleDrop(.toMac, stage: stage) }
                    } else {
                        boardCard(revealing(placeholderCard(stage, surface: surface), layer: layer,
                                            size: stage.fallbackSize, cornerRadius: stage.fallbackCornerRadius),
                                  size: stage.fallbackSize, position: stage.center,
                                  angle: -7, source: .placeholder,
                                  ghost: phoneGhost, hasGlassSurface: true,
                                  interactive: !receiving && !discarding, stage: stage)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("iPhone clipboard")
                            .accessibilityValue(showsLoadingIndicator ? "Loading" : "No preview")
                            .accessibilityAddTraits(.isButton)
                            .accessibilityAction { pastePlaceholder() }
                    }
                }
                .animation(ghostMotion, value: phoneGhost)
                .opacity(phoneReplaced || discarding ? 0 : 1)
                .modifier(PasteRetirement(progress: retiring ? reveal?.progress ?? 0 : 0))
                .allowsHitTesting(!retiring)
                .accessibilityHidden(finger != nil || retiring)
                .transition(.asymmetric(insertion: reduceMotion ? .opacity : .identity, removal: .opacity))
                .zIndex(retiring ? 1 : 1.5)
            }

            if let remote {
                let card = ClipboardCard(preview: remote.preview, stage: stage)
                boardCard(previewCard(card, stage: stage, surface: macGhost ? .ghost : .resting)
                    .opacity(finger?.macLanding == nil || landingGlassOnMac ? 1 : 0),
                    size: card.size, position: stage.position(for: card, atEdge: true),
                    angle: rotation(for: card, text: 9, media: 9), source: .mac,
                    ghost: macGhost, hasGlassSurface: card.image == nil,
                    interactive: !sending, stage: stage)
                    .animation(ghostMotion, value: macGhost)
                    .accessibilityLabel("Mac clipboard")
                    .accessibilityValue(remote.preview.text ?? String(localized: kindLabel(remote.preview.kind)))
                    .accessibilityAction(named: Text("Copy from Mac")) { accessibleDrop(.toPhone, stage: stage) }
                    .accessibilityHidden(finger != nil)
                    .transition(.asymmetric(insertion: sending || reduceMotion ? .opacity : .offset(x: -110), removal: .identity))
                    .zIndex(0)
            }

            effects.zIndex(effects.isBottom ? 4 : 2)

            effects.bottomPrompt("Drop to Clear Clipboard", held: finger?.phase == .held)
                .zIndex(2.5)

            if let finger {
                let lifted = liftedID == finger.id && !returning && !confirmed && !discarding
                let cancel = finger.phase == .waiting ? cancelPendingTransfer : nil
                let liveFloat = lifted && !reduceMotion ? artworkStartedAt : nil
                let floatStartedAt = returning ? boardArtworkStartedAt : liveFloat
                let parked = lifted ? finger.parkedCenter : nil
                let grip = finger.phase == .held && parked == nil ? finger.touchLocation.map(stage.local) : nil
                Group {
                    if let card = finger.source {
                        let atEdge = (receiving && finger.phase != .confirmed) || finger.macLanding != nil
                        let angle = rotation(for: card, text: atEdge ? 9 : -7, media: atEdge ? 9 : -8)
                        let display = if let landing = finger.macLanding {
                            card.resized(to: landing.size)
                        } else if receiving && finger.phase == .confirmed && card.image != nil {
                            card.sizedForArrival(link.phoneClipboardCard, stage: stage)
                        } else {
                            card
                        }
                        previewCard(display, stage: stage, surface: lifted ? .lifted : .resting, held: finger.phase == .held)
                            .rotationEffect(.degrees(angle))
                    } else {
                        placeholderCard(stage, surface: lifted ? .lifted : .resting)
                            .rotationEffect(.degrees(-7))
                    }
                }
                .rotationEffect(.degrees(lifted && !reduceMotion ? -3 : 0))
                .scaleEffect(discarding && !reduceMotion ? 0.06 : (lifted && !reduceMotion ? 1.15 : 1))
                .portalHeldMotion(since: floatStartedAt,
                                  item: receiving ? 1 : 0, amplitude: Self.artworkAmplitude,
                                  frozenAt: returning ? finger.boardFrozenAt : nil)
                .opacity(discarding || (sending && confirmed && finger.macLanding == nil) ||
                         (reduceMotion && returning) ? 0 : 1)
                .portalCancellationCard(action: cancel)
                .modifier(ClipboardGrip(center: parked ?? finger.center, target: grip, startedAt: finger.startedAt))
                .allowsHitTesting(cancel != nil)
                .accessibilityHidden(cancel == nil)
                .zIndex(3)
            }
        }
        .animation(cardMotion, value: link.macClipboardOffer?.id)
    }

    private func parkedCenter(for finger: Finger, in stage: Stage) -> CGPoint {
        finger.parkedCenter ?? ClipboardGrip.position(from: finger.center, to: finger.touchLocation.map(stage.local),
                                                      elapsed: CACurrentMediaTime() - finger.startedAt,
                                                      reduceMotion: reduceMotion)
    }

    private var boardArtworkStartedAt: TimeInterval? {
        reduceMotion ? nil : artworkStartedAt + boardPauseDuration
    }

    private func boardCard(_ artwork: some View, size: CGSize, position: CGPoint, angle: Double,
                           source: ClipboardCardTouches.Source, ghost: Bool, hasGlassSurface: Bool,
                           interactive: Bool, stage: Stage) -> some View {
        let floatItem = source == .mac ? 1 : 0
        let positioned = artwork
            .rotationEffect(.degrees(angle))
            .portalHeldMotion(since: boardArtworkStartedAt, item: floatItem,
                              amplitude: Self.artworkAmplitude, frozenAt: finger?.boardFrozenAt)
            .position(position)
        // Fading a live glass surface changes how it composites the backdrop during the swap.
        let transition: AnyTransition = hasGlassSurface ? .identity : .opacity
        return ZStack {
            // Keep the whole card silhouette intact as the grid refracts behind it.
            positioned.id(ghost).transition(transition)
        }
        .overlay {
            touches(source, in: stage)
                .frame(width: size.width, height: size.height)
                .rotationEffect(.degrees(angle))
                .portalHeldMotion(since: boardArtworkStartedAt, item: floatItem,
                                  amplitude: Self.artworkAmplitude, frozenAt: finger?.boardFrozenAt)
                .position(position)
                .allowsHitTesting(interactive)
        }
    }

    private func placeholderCard(_ stage: Stage, surface: CardSurface) -> some View {
        card(in: stage, surface: surface) {
            if showsLoadingIndicator {
                ProgressView()
            } else {
                clipboardGlyph("clipboard", stage: stage)
            }
        }
    }

    private struct ClipboardCard {
        let preview: PortalLink.ClipboardPreview
        let image: UIImage?
        private(set) var size: CGSize

        private static let thumbnails: NSCache<NSData, UIImage> = {
            let cache = NSCache<NSData, UIImage>()
            cache.countLimit = 8
            return cache
        }()

        init(preview: PortalLink.ClipboardPreview, stage: Stage, phone: PortalLink.PhoneClipboardCard? = nil) {
            self.preview = preview
            image = phone?.displayImage ?? (preview.isMedia ? preview.image.flatMap(Self.thumbnail) : nil)
            if let image, image.size.width > 0, image.size.height > 0 {
                size = stage.mediaSize(for: image.size.width / image.size.height)
            } else {
                size = stage.fallbackSize
            }
        }

        func sizedForArrival(_ phone: PortalLink.PhoneClipboardCard?, stage: Stage) -> Self {
            guard let phone else { return self }
            let destination = ClipboardCard(preview: phone.preview, stage: stage, phone: phone)
            guard destination.image != nil else { return self }
            return resized(to: destination.size)
        }

        func resized(to size: CGSize) -> Self {
            var arriving = self
            arriving.size = size
            return arriving
        }

        func cornerRadius(in stage: Stage) -> CGFloat {
            guard image != nil else { return stage.fallbackCornerRadius }
            return preview.kind == .image ? PhotoCard.dragCornerRadius(in: size) : PortalFileThumbnailView.cornerRadius
        }

        private static func thumbnail(_ data: Data) -> UIImage? {
            let key = data as NSData
            if let cached = thumbnails.object(forKey: key) { return cached }
            guard let bitmap = PortalLink.ClipboardPreview.decode(data) else { return nil }
            let image = UIImage(cgImage: bitmap)
            thumbnails.setObject(image, forKey: key)
            return image
        }
    }

    private func rotation(for card: ClipboardCard, text: Double, media: Double = -8) -> Double {
        guard card.image != nil else { return text }
        return reduceMotion ? 0 : media
    }

    @ViewBuilder private func previewCard(_ display: ClipboardCard, stage: Stage, surface: CardSurface, held: Bool = false) -> some View {
        let preview = display.preview
        if let image = display.image {
            Group {
                if preview.kind == .image {
                    PhotoCard(image: image, size: display.size, cornerRadius: display.cornerRadius(in: stage), held: held)
                } else {
                    PortalFileThumbnailView(image: image, symbol: preview.symbol, held: held)
                        .frame(width: display.size.width, height: display.size.height)
                }
            }
            .contentShape(.rect)
            .shadow(color: .black.opacity(PortalFilePreview.shadowOpacity),
                    radius: PortalFilePreview.shadowRadius + (surface == .lifted ? 7 : 0), y: 7)
            .grayscale(surface == .ghost ? 1 : 0)
            .opacity(surface == .ghost ? 0.24 : 1)
            .accessibilityElement(children: .ignore)
        } else {
            card(in: stage, surface: surface) {
                let title = preview.text ?? String(localized: kindLabel(preview.kind))
                cardLabel(Text(title), symbol: preview.symbol, stage: stage)
            }
        }
    }

    private func cardLabel(_ title: Text, symbol: String, stage: Stage) -> some View {
        VStack(spacing: 10) {
            clipboardGlyph(symbol, stage: stage)
            title
                .lineLimit(3)
                .minimumScaleFactor(0.75)
        }
    }

    private func clipboardGlyph(_ symbol: String, stage: Stage) -> some View {
        Image(systemName: symbol)
            .font(.system(size: min(iconSize, 48, stage.fallbackSize.width * 0.32), weight: .medium))
            .accessibilityHidden(true)
    }

    private func card(in stage: Stage, surface: CardSurface, @ViewBuilder content: () -> some View) -> some View {
        let size = stage.fallbackSize
        let shape = RoundedRectangle(cornerRadius: stage.fallbackCornerRadius, style: .continuous)
        return content()
            .font(.subheadline.weight(.medium))
            .multilineTextAlignment(.center)
            .padding(16)
            .frame(width: size.width, height: size.height)
            .foregroundStyle(.primary)
            .opacity(surface == .ghost ? 0.44 : 1)
            .background {
                if surface == .ghost {
                    shape.fill(screenBackground.opacity(0.5))
                        .overlay { shape.strokeBorder(Color(uiColor: .systemGray3), lineWidth: 1) }
                } else if #available(iOS 26, *) {
                    ClipboardCardGlass(radius: stage.fallbackCornerRadius)
                } else {
                    shape.fill(.regularMaterial)
                        .shadow(color: .black.opacity(0.14), radius: surface == .lifted ? 38 : 31, y: 5)
                }
            }
            .contentShape(shape)
    }

    private func kindLabel(_ kind: PortalLink.ClipboardPreview.Kind) -> String.LocalizationValue {
        switch kind {
        case .text: "Text"
        case .link: "Link"
        case .image: "Image"
        case .document: "Document"
        }
    }

    private func touches(_ source: ClipboardCardTouches.Source, in stage: Stage) -> some View {
        ClipboardCardTouches(source: source, tap: { pastePlaceholder() }) { state, movement, location in
            switch state {
            case .began, .changed, .ended:
                guard state == .began || finger?.phase == .held else { return }
                let hasFinger = finger != nil
                if source == .placeholder {
                    trackPlaceholder(movement, location: location, stage: stage)
                    if state == .ended, let finger, finger.isPlaceholder, finger.phase == .held {
                        portal.trackClipboardPlaceholder(nil)
                        if PortalAppearance.isInDropZone(at: finger.pull), !link.requestSetupIfUnpaired() {
                            self.finger?.parkedCenter = parkedCenter(for: finger, in: stage)
                            self.finger?.phase = .loading
                            pastePlaceholder(drop: PlaceholderDrop(movement: movement, stage: stage))
                        } else {
                            returnCard()
                        }
                    }
                } else {
                    let direction: PortalLink.ClipboardDirection = source == .phone ? .toMac : .toPhone
                    track(direction, movement: movement, location: location, stage: stage)
                    if state == .ended { endDrag(direction, location: location, stage: stage) }
                }
                if state == .began && !hasFinger && finger?.phase == .held {
                    portal.liftFeedback()
                }
            case .cancelled, .failed:
                guard finger?.phase == .held else { return }
                returnCard()
                link.cancelClipboardDrag()
            default:
                break
            }
        }
    }

    private func trackPlaceholder(_ movement: CGSize, location: CGPoint?, stage: Stage) {
        guard loadingClipboard == nil, !outgoing.isActive, !link.isTransferring, link.clipboardActivity == nil,
              link.clipboardDrag == nil, finger == nil || finger?.isPlaceholder == true else { return }
        if finger == nil {
            finger = Finger(direction: .toMac, center: stage.center, pull: 0, source: nil, origin: stage.center)
        }
        guard finger?.phase == .held else { return }
        let center = dragCenter(from: stage.center, movement: movement, stage: stage)
        let pull = movement.width < 0 ? outgoingPull(at: center.x, stage: stage) : 0
        finger?.center = center
        finger?.pull = pull
        finger?.touchLocation = location
        portal.trackClipboardPlaceholder(movement.width < 0 ? max(pull, 0.18) : nil)
    }

    private func track(_ direction: PortalLink.ClipboardDirection, movement: CGSize, location: CGPoint? = nil,
                       stage: Stage) {
        let promotingPlaceholder = finger?.isPlaceholder == true && finger?.phase == .loading
        if finger == nil || promotingPlaceholder {
            guard loadingClipboard == nil, !outgoing.isActive, !link.isTransferring, link.clipboardActivity == nil,
                  link.clipboardDrag == nil else {
                if promotingPlaceholder { returnCard() }
                return
            }
            var next: Finger
            if direction == .toMac, let phone = link.phoneClipboardCard {
                let card = ClipboardCard(preview: phone.preview, stage: stage, phone: phone)
                let origin = stage.position(for: card)
                next = Finger(direction: direction, center: origin, pull: 0, source: card,
                              origin: origin, phoneCardID: phone.id, touchStart: location,
                              localOnly: link.pairedTransferQueueID == nil ||
                                  (link.status == .connected && !link.supportsClipboardDrag))
            } else if direction == .toPhone, link.beginClipboardDrag(direction), let drag = link.clipboardDrag {
                let card = ClipboardCard(preview: drag.preview, stage: stage)
                let origin = stage.position(for: card, atEdge: true)
                next = Finger(direction: direction, center: origin, pull: 0, source: card,
                              origin: origin, transferID: drag.id)
            } else {
                if promotingPlaceholder { returnCard() }
                return
            }
            displacedCard = link.phoneClipboardCard
            let parked = promotingPlaceholder ? finger?.parkedCenter : nil
            if let previous = finger { next.boardFrozenAt = previous.boardFrozenAt }
            finger = next
            if promotingPlaceholder {
                finger?.parkedCenter = parked
                liftedID = next.id
            }
        }
        guard var current = finger, current.direction == direction, current.phase == .held,
              let card = current.source else { return }
        let center = dragCenter(from: current.origin, movement: movement, stage: stage)
        current.center = center
        current.touchLocation = location
        if let start = current.touchStart, let location {
            current.bottomPull = Double(stage.bottomTarget.pull(at: location, from: start))
        }
        if current.isOverBottom {
            let transferID = current.transferID
            current.transferID = nil
            current.pull = 0
            finger = current
            if let transferID, link.clipboardDrag?.id == transferID { link.cancelClipboardDrag() }
            portal.trackClipboardPlaceholder(nil)
            portal.trackBottom(current.bottomPull)
            return
        }
        if finger?.isOverBottom == true { portal.trackBottom(nil) }

        let pull: Double
        if direction == .toMac {
            pull = movement.width < 0 ? outgoingPull(at: center.x, stage: stage) : 0
            // A local hold can go directly down without initiating a Mac drag.
            if current.transferID == nil, !current.localOnly, pull > Double(PortalAppearance.approachStart),
               link.phoneClipboardCard?.id == current.phoneCardID, link.beginClipboardDrag(.toMac) {
                current.transferID = link.clipboardDrag?.id
            }
        } else {
            pull = min(1, max(0, Double(movement.width / max(120, stage.bounds.width * 0.33))))
        }
        current.pull = pull
        finger = current
        if current.localOnly {
            portal.trackClipboardPlaceholder(pull > 0 ? pull : nil)
        } else if let transferID = current.transferID, link.clipboardDrag?.id == transferID {
            link.moveClipboardDrag(pull: pull, pose: pose(at: center, direction: direction, card: card, stage: stage))
        }
    }

    private func dragCenter(from start: CGPoint, movement: CGSize, stage: Stage) -> CGPoint {
        CGPoint(x: start.x + movement.width,
                y: min(stage.bounds.height - 55, max(55, start.y + movement.height)))
    }

    private func outgoingPull(at x: CGFloat, stage: Stage) -> Double {
        let range = min(218, stage.bounds.width * 0.58)
        return 1 - min(1, max(0, Double((x - 14) / max(1, range - 14))))
    }

    private func pose(at point: CGPoint, direction: PortalLink.ClipboardDirection, card: ClipboardCard,
                      stage: Stage) -> PortalFilePreview.Pose {
        let sign: CGFloat = direction == .toMac ? -1 : 1
        let media = card.image != nil
        let hasSize = card.size.width > 0 && card.size.height > 0
        return .init(y: point.y / max(1, stage.bounds.height),
                     fraction: hasSize ? 0.5 + sign * point.x / card.size.width : 0.5,
                     width: media ? card.size.width : 112,
                     aspect: hasSize ? card.size.width / card.size.height : 1,
                     angle: rotation(for: card, text: 0))
    }

    private func endDrag(_ direction: PortalLink.ClipboardDirection, location: CGPoint? = nil, stage: Stage) {
        guard let current = finger, current.direction == direction, current.phase == .held else { return }
        if current.isOverBottom {
            if link.clipboardTabVisible, scenePhase == .active, PortalAppearance.isInDropZone(at: current.bottomPull),
               let id = current.phoneCardID, let location,
               link.phoneClipboardCard?.id == id {
                discardCard(current, cardID: id, from: location, stage: stage)
            } else {
                returnCard()
            }
            return
        }
        if current.localOnly {
            if PortalAppearance.isInDropZone(at: current.pull), link.pairedTransferQueueID == nil {
                link.requestSetupIfUnpaired()
            }
            returnCard()
            return
        }
        guard let transferID = current.transferID, link.clipboardDrag?.id == transferID else {
            returnCard()
            return
        }
        if PortalAppearance.isInDropZone(at: current.pull), link.dropClipboardDrag() {
            finger?.parkedCenter = parkedCenter(for: current, in: stage)
            finger?.phase = .waiting
            portal.clipboardRelease(stage.global(current.center))
        } else {
            returnCard()
            link.cancelClipboardDrag()
        }
    }

    private func discardCard(_ current: Finger, cardID: UUID, from location: CGPoint, stage: Stage) {
        let aperture = stage.bottomTarget.aperture
        withAnimation(reduceMotion ? nil : .easeIn(duration: 0.22)) {
            finger?.phase = .discarding
            finger?.center = CGPoint(x: aperture.x - stage.bounds.minX, y: aperture.y - stage.bounds.minY)
        }
        portal.releaseBottom(location, false) { finished in
            guard finger?.id == current.id else { return }
            if finished, link.clearPhoneClipboard(cardID: cardID), !reduceMotion {
                pasteReveal = PasteReveal(target: .placeholder, previous: nil)
            }
            clearFinger()
        }
    }

    private func reconcileDrag() {
        guard let current = finger, current.transferID != nil, link.clipboardDrag == nil else { return }
        // An offline drop uses the clipboard queue until the Mac acknowledges its write.
        if current.phase == .waiting, link.clipboardActivity == nil, link.clipboardNotice?.success == true,
           let stage {
            confirmDrop(in: stage)
        } else if current.phase == .held || (current.phase == .waiting && link.clipboardActivity == nil) {
            returnCard()
        }
    }

    private var cancelPendingTransfer: (() -> Void)? {
        guard link.clipboardActivity?.canCancel == true else { return nil }
        let id = finger?.id
        return {
            guard finger?.id == id, link.clipboardActivity?.canCancel == true else { return }
            link.cancelClipboardRequest()
            if finger?.phase == .waiting { returnCard() }
        }
    }

    private func confirmDrop(in stage: Stage) {
        guard let current = finger, current.phase == .waiting else { return }
        let macLanding = current.direction == .toMac && !reduceMotion
            ? link.macClipboardOffer.map { ClipboardCard(preview: $0.preview, stage: stage) } : nil
        withAnimation(cardMotion) {
            finger?.phase = .confirmed
            if current.direction == .toPhone, let source = current.source {
                finger?.center = stage.position(for: source.sizedForArrival(link.phoneClipboardCard, stage: stage))
            } else if let macLanding {
                finger?.macLanding = macLanding
                finger?.center = stage.position(for: macLanding, atEdge: true)
            } else if !reduceMotion {
                finger?.center.x = -(current.source?.size.width ?? stage.width)
            }
        } completion: {
            finishCardMotion(current.id)
        }
    }

    private func returnCard() {
        guard let current = finger, current.phase != .returning && current.phase != .confirmed &&
              current.phase != .discarding else { return }
        if current.isPlaceholder || current.localOnly { portal.trackClipboardPlaceholder(nil) }
        if current.isOverBottom { portal.trackBottom(nil) }
        withAnimation(cardMotion) {
            self.finger?.phase = .returning
            self.finger?.bottomPull = 0
            if !reduceMotion { self.finger?.center = current.origin }
        } completion: {
            finishCardMotion(current.id)
        }
    }

    private func finishCardMotion(_ id: UUID) {
        guard finger?.id == id else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { clearFinger() }
    }

    private func clearFinger() {
        if finger?.isPlaceholder == true || finger?.localOnly == true { portal.trackClipboardPlaceholder(nil) }
        if finger?.isOverBottom == true && finger?.phase != .discarding { portal.trackBottom(nil) }
        if let finger { boardPauseDuration += max(0, CACurrentMediaTime() - finger.boardFrozenAt) }
        finger = nil
        displacedCard = nil
    }

    private func leaveBoard() {
        cancelClipboardLoading()
        pasteReveal = nil
        if finger?.phase != .waiting { clearFinger() }
    }

    private func accessibleDrop(_ direction: PortalLink.ClipboardDirection, stage: Stage) {
        guard !link.requestSetupIfUnpaired(), finger == nil, loadingClipboard == nil, !outgoing.isActive, link.beginClipboardDrag(direction),
              let drag = link.clipboardDrag else { return }
        displacedCard = link.phoneClipboardCard
        let center = CGPoint(x: direction == .toMac ? 0 : stage.width * 0.30, y: stage.center.y)
        let card = ClipboardCard(preview: drag.preview, stage: stage,
                                 phone: direction == .toMac ? displacedCard : nil)
        let origin = stage.position(for: card, atEdge: direction == .toPhone)
        finger = Finger(direction: direction, center: center, pull: 1, source: card, origin: origin, transferID: drag.id)
        link.moveClipboardDrag(pull: 1, pose: pose(at: center, direction: direction, card: card, stage: stage))
        endDrag(direction, stage: stage)
    }

    private func pastePlaceholder(drop: PlaceholderDrop? = nil) {
        guard (drop != nil || finger == nil), loadingClipboard == nil,
              link.phoneClipboardCard == nil, link.clipboardDrag == nil else { return }
        let pasteboard = UIPasteboard.general
        let changeCount = pasteboard.changeCount
        let providers = pasteboard.itemProviders
        guard !providers.isEmpty else {
            if drop != nil { returnCard() }
            return
        }
        loadClipboard(providers, pasteboardChangeCount: changeCount, drop: drop, ignoresEmpty: true)
    }

    private func loadClipboard(_ providers: [NSItemProvider], pasteboardChangeCount: Int = UIPasteboard.general.changeCount,
                               drop: PlaceholderDrop? = nil, ignoresEmpty: Bool = false) {
        guard drop != nil || finger == nil else { return }
        loadingClipboard?.cancel()
        link.cancelClipboardDrag()
        loadingClipboard = Task {
            let contents = await PortalClipboardItems.load(from: providers)
            guard !Task.isCancelled else { return }
            let bitmap = await Task.detached(priority: .userInitiated) { [contents] in
                PortalLink.phoneClipboardBitmap(contents)
            }.value
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.15)) {
                loadingClipboard = nil
                showsLoadingIndicator = false
                if !ignoresEmpty || !contents.isEmpty {
                    let previous = link.phoneClipboardCard
                    link.stagePhoneClipboard(contents, bitmap: bitmap, pasteboardChangeCount: pasteboardChangeCount)
                    if drop == nil, !reduceMotion, let id = link.phoneClipboardCard?.id, id != previous?.id {
                        pasteReveal = PasteReveal(target: .preview(id), previous: PhoneCardLayer(card: previous))
                    }
                }
            }
            if let drop {
                guard !contents.isEmpty else {
                    returnCard()
                    return
                }
                track(.toMac, movement: drop.movement, stage: drop.stage)
                endDrag(.toMac, stage: drop.stage)
            }
        }
    }

    private func cancelClipboardLoading() {
        loadingClipboard?.cancel()
        loadingClipboard = nil
        showsLoadingIndicator = false
        if finger?.phase == .loading { returnCard() }
    }

}

private struct ClipboardGrid: Shape {
    let major: Bool
    let displayScale: CGFloat

    let screenTopInset: CGFloat

    func path(in rect: CGRect) -> Path {
        guard rect.width >= 24, rect.height >= 24 else { return Path() }
        let island = restingIsland(in: rect.size)
        let corner = DisplayCorner(size: rect.size)
        let columns = Axis(length: rect.width, scale: displayScale)
        let rows = Axis(length: rect.height, scale: displayScale)
        var grid = lines(across: columns, along: rows, corner: corner, island: island, horizontal: false)
        grid.addPath(lines(across: rows, along: columns, corner: corner, island: island, horizontal: true),
                     transform: CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0))
        return grid.offsetBy(dx: rect.minX, dy: rect.minY)
    }

    private func restingIsland(in size: CGSize) -> Island? {
        // UIKit supplies safe-area insets, but no live island outline. Only use
        // the resting capsule measured on the 393 × 852 pt iPhone 15 Pro layout.
        guard abs(size.width - 393) < 1, abs(size.height - 852) < 1,
              displayScale == 3, abs(screenTopInset - 59) < 1 else { return nil }
        return Island(bounds: CGRect(x: (size.width - 125) / 2, y: 11, width: 125, height: 37))
    }

    private struct Axis {
        let length: CGFloat
        let scale: CGFloat
        let intervals: Int
        var step: CGFloat { length / CGFloat(intervals) }

        init(length: CGFloat, scale: CGFloat) {
            self.length = length
            self.scale = scale
            intervals = 5 * max(1, Int((length / 48).rounded()))
        }

        func position(_ index: Int) -> CGFloat {
            let offset = CGFloat(index) * step
            return index.isMultiple(of: 5) ? offset : (floor(offset * scale) + 0.5) / scale
        }
    }

    private struct DisplayCorner {
        private static let tangentOnPhone: CGFloat = 58.5
        private static let nearestRadius: CGFloat = 60
        private let scale: CGFloat
        var tangent: CGFloat { Self.tangentOnPhone * scale }
        var outerEdge: CGFloat { -0.5 * scale }

        init(size: CGSize) {
            scale = min(1, min(size.width, size.height) / (3 * Self.tangentOnPhone))
        }

        func depth(at strength: CGFloat) -> CGFloat {
            // Match the visible reach of the 15 Pro mask. Step down the depth
            // at the edge so adjacent arcs retain room between their strokes.
            let radius = Self.nearestRadius * scale
            let run = tangent - outerEdge
            return strength * (radius - sqrt(radius * radius - run * run))
        }
    }

    private struct CornerBend {
        private let corner: DisplayCorner
        private let direction: CGFloat
        private let depth: CGFloat
        private let radius: CGFloat
        private let sweep: CGFloat
        private var tangentAngle: CGFloat { direction > 0 ? .pi : 0 }

        init(corner: DisplayCorner, strength: CGFloat, direction: CGFloat) {
            self.corner = corner
            self.direction = direction
            depth = corner.depth(at: strength)
            let run = corner.tangent - corner.outerEdge
            radius = (run * run + depth * depth) / (2 * depth)
            sweep = asin(run / radius)
        }

        func begin(_ path: inout Path, at position: CGFloat) {
            path.move(to: CGPoint(x: position + direction * depth, y: corner.outerEdge))
            path.addArc(center: CGPoint(x: position + direction * radius, y: corner.tangent), radius: radius,
                        startAngle: .radians(tangentAngle + direction * sweep), endAngle: .radians(tangentAngle),
                        clockwise: direction > 0)
        }

        func end(_ path: inout Path, at position: CGFloat, length: CGFloat) {
            path.addArc(center: CGPoint(x: position + direction * radius, y: length - corner.tangent), radius: radius,
                        startAngle: .radians(tangentAngle), endAngle: .radians(tangentAngle - direction * sweep),
                        clockwise: direction > 0)
        }
    }

    private func lines(across axis: Axis, along other: Axis, corner: DisplayCorner, island: Island?, horizontal: Bool) -> Path {
        var path = Path()
        for index in 1..<axis.intervals where index.isMultiple(of: 5) == major {
            let position = axis.position(index)
            let inset = min(index, axis.intervals - index)
            let leading = index * 2 < axis.intervals
            let bend: CornerBend?
            if inset < 8 {
                let strength = CGFloat(8 - inset) / 7
                bend = CornerBend(corner: corner, strength: strength, direction: leading ? 1 : -1)
            } else {
                bend = nil
            }
            let start = bend == nil ? 0 : corner.tangent
            let end = other.length - start

            if let bend {
                bend.begin(&path, at: position)
            } else {
                path.move(to: CGPoint(x: position, y: 0))
            }
            if let island {
                bendLine(&path, at: position, from: start, to: end, around: island, horizontal: horizontal)
            }
            path.addLine(to: CGPoint(x: position, y: end))
            if let bend {
                bend.end(&path, at: position, length: other.length)
            }
        }
        return path
    }

    private struct Island {
        let bounds: CGRect
        private let reach: CGFloat = 24
        private var radius: CGFloat { bounds.height / 2 }
        private var spine: ClosedRange<CGFloat> {
            (bounds.minX + bounds.height / 2)...(bounds.maxX - bounds.height / 2)
        }
        var region: CGRect { bounds.insetBy(dx: -reach, dy: -reach) }

        private func spineX(at x: CGFloat) -> CGFloat { min(spine.upperBound, max(spine.lowerBound, x)) }

        func attract(_ point: CGPoint) -> CGPoint {
            let dx = point.x - spineX(at: point.x)
            let dy = point.y - bounds.midY
            let distance = hypot(dx, dy)
            guard distance > 0, distance < radius + reach else { return point }
            let t = max(0, (distance - radius) / reach)
            let falloff = 1 - t * t * t * (t * (6 * t - 15) + 10)
            // The pull peaks at the capsule and keeps the same direction as the
            // line passes underneath. The system mask clips the hidden segment.
            let core = min(1, distance / radius)
            let weight = 6 * falloff * core * core * (3 - 2 * core) / distance
            let y = min(1, max(0, point.y / bounds.minY))
            let topBlend = y * y * (3 - 2 * y)
            return CGPoint(x: point.x - dx * weight, y: point.y - dy * weight * topBlend)
        }
    }

    private func bendLine(_ path: inout Path, at position: CGFloat, from start: CGFloat, to end: CGFloat,
                          around island: Island, horizontal: Bool) {
        let region = island.region
        let breadth = horizontal ? region.minY...region.maxY : region.minX...region.maxX
        guard breadth.contains(position) else { return }
        let lower = max(start, horizontal ? region.minX : region.minY)
        let upper = min(end, horizontal ? region.maxX : region.maxY)
        guard upper > lower else { return }

        let samples = Int(ceil((upper - lower) / 2))
        for sample in 0...samples {
            let along = lower + (upper - lower) * CGFloat(sample) / CGFloat(samples)
            let point = horizontal ? CGPoint(x: along, y: position) : CGPoint(x: position, y: along)
            let bent = island.attract(point)
            let mapped = horizontal ? CGPoint(x: bent.y, y: bent.x) : bent
            if sample == 0 && lower == 0 {
                path.move(to: mapped)
            } else {
                path.addLine(to: mapped)
            }
        }
    }
}

@MainActor
enum PortalClipboardItems {
    static func load(from providers: [NSItemProvider]) async -> [[String: Data]] {
        guard providers.count <= 32 else { return [] }
        var contents: [[String: Data]] = []
        var remaining = 5 * 1024 * 1024
        for provider in providers {
            var item: [String: Data] = [:]
            for type in PortalLink.clipboardSupportedTypes where provider.registeredTypeIdentifiers.contains(type.identifier) {
                guard !Task.isCancelled else { return [] }
                guard let data = await load(type, from: provider), !data.isEmpty else { continue }
                guard data.count <= remaining else { return [] }
                item[type.identifier] = data
                remaining -= data.count
            }
            if item[UTType.utf8PlainText.identifier] == nil, item[UTType.plainText.identifier] == nil,
               provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
               let data = await loadPlainText(from: provider), !data.isEmpty {
                guard data.count <= remaining else { return [] }
                item[UTType.utf8PlainText.identifier] = data
                remaining -= data.count
            }
            if !item.isEmpty { contents.append(item) }
        }
        return contents
    }

    private static func load(_ type: UTType, from provider: NSItemProvider) async -> Data? {
        await withCheckedContinuation { result in
            provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
                result.resume(returning: data)
            }
        }
    }

    private static func loadPlainText(from provider: NSItemProvider) async -> Data? {
        if provider.registeredTypeIdentifiers.contains(UTType.utf16PlainText.identifier),
           let data = await load(.utf16PlainText, from: provider),
           let text = String(data: data, encoding: .utf16) {
            return Data(text.utf8)
        }
        guard provider.canLoadObject(ofClass: NSString.self) else { return nil }
        return await withCheckedContinuation { result in
            provider.loadObject(ofClass: NSString.self) { value, _ in
                result.resume(returning: (value as? String).map { Data($0.utf8) })
            }
        }
    }
}

struct PortalClipboardStatus: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var link: PortalLink
    let error: String?
    let cancel: (() -> Void)?

    var body: some View {
        Group {
            if #available(iOS 26, *) {
                statusContents.glassEffect(.regular, in: .capsule)
            } else {
                statusContents.background(.regularMaterial, in: Capsule())
            }
        }
        .portalCancellationCard(action: cancel)
    }

    private var statusContents: some View {
        HStack(spacing: 8) {
            if let activity = link.clipboardActivity {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)
                Text(label(for: activity))
                    .padding(.vertical, 8)
            } else if let error {
                Label(error, systemImage: "exclamationmark.circle")
                    .padding(.vertical, 8)
            }
        }
        .font(.subheadline.weight(.semibold))
        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
        .fixedSize(horizontal: false, vertical: true)
        .frame(minHeight: 44)
        .padding(.horizontal, 14)
    }

    private func label(for activity: PortalLink.ClipboardActivity) -> LocalizedStringKey {
        switch activity {
        case .waiting: "Waiting for Mac"
        case .copyingFromMac: "Copying from Mac"
        case .writingToMac: "Updating Mac clipboard"
        }
    }
}

private struct ClipboardCardTouches: UIViewRepresentable {
    enum Source { case phone, placeholder, mac }

    let source: Source
    let tap: () -> Void
    let drag: (UIGestureRecognizer.State, CGSize, CGPoint) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.accessibilityElementsHidden = true
        let coordinator = context.coordinator
        let hold = UILongPressGestureRecognizer(target: coordinator, action: #selector(Coordinator.hold(_:)))
        hold.minimumPressDuration = 0.09
        view.addGestureRecognizer(hold)
        if source != .phone {
            // A quick swipe can start the drag before the stationary hold recognises.
            let pan = UIPanGestureRecognizer(target: coordinator, action: #selector(Coordinator.pan(_:)))
            pan.maximumNumberOfTouches = 1
            pan.delegate = coordinator
            view.addGestureRecognizer(pan)
            if source == .placeholder {
                let tap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.tap))
                tap.require(toFail: hold)
                tap.require(toFail: pan)
                view.addGestureRecognizer(tap)
            }
        }
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { context.coordinator.actions = self }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var actions: ClipboardCardTouches
        private var start: CGPoint = .zero

        init(_ actions: ClipboardCardTouches) { self.actions = actions }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            let delta = pan.translation(in: nil)
            return (actions.source == .mac ? delta.x : -delta.x) > abs(delta.y)
        }

        @objc func tap() { actions.tap() }

        @objc func hold(_ recognizer: UILongPressGestureRecognizer) {
            let location = recognizer.location(in: nil)
            if recognizer.state == .began { start = location }
            actions.drag(recognizer.state, CGSize(width: location.x - start.x, height: location.y - start.y), location)
        }

        @objc func pan(_ recognizer: UIPanGestureRecognizer) {
            let delta = recognizer.translation(in: nil)
            actions.drag(recognizer.state, CGSize(width: delta.x, height: delta.y), recognizer.location(in: nil))
        }
    }
}

@available(iOS 26, *)
private struct ClipboardCardGlass: UIViewRepresentable {
    let radius: CGFloat

    func makeUIView(context: Context) -> UIVisualEffectView {
        let view = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UIVisualEffectView, context: Context) {
        view.cornerConfiguration = .corners(radius: .fixed(radius))
    }
}

private struct ClipboardPasteControl: UIViewRepresentable {
    let colorScheme: ColorScheme
    let action: ([NSItemProvider]) -> Void

    func makeUIView(context: Context) -> Recipient {
        let recipient = Recipient()
        let types = PortalLink.clipboardSupportedTypes + [.utf16PlainText]
        recipient.pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: types.map(\.identifier))
        // TabView can create this control while Photos is forcing the window's dark appearance.
        recipient.overrideUserInterfaceStyle = colorScheme == .dark ? .dark : .light
        let traits = UITraitCollection(userInterfaceStyle: recipient.overrideUserInterfaceStyle)

        let configuration = UIPasteControl.Configuration()
        configuration.baseBackgroundColor = UIColor.systemBackground.resolvedColor(with: traits).withAlphaComponent(0.04)
        configuration.baseForegroundColor = UIColor.label.resolvedColor(with: traits)
        configuration.cornerStyle = .capsule
        configuration.displayMode = .iconAndLabel

        let control = UIPasteControl(configuration: configuration)
        control.target = recipient
        control.accessibilityHint = String(localized: "Previews the iPhone clipboard")
        control.translatesAutoresizingMaskIntoConstraints = false
        recipient.addSubview(control)
        NSLayoutConstraint.activate([
            control.leadingAnchor.constraint(equalTo: recipient.leadingAnchor),
            control.trailingAnchor.constraint(equalTo: recipient.trailingAnchor),
            control.topAnchor.constraint(equalTo: recipient.topAnchor),
            control.bottomAnchor.constraint(equalTo: recipient.bottomAnchor)
        ])
        return recipient
    }

    func updateUIView(_ recipient: Recipient, context: Context) {
        recipient.action = action
    }

    final class Recipient: UIView {
        var action: (([NSItemProvider]) -> Void)?

        override func paste(itemProviders: [NSItemProvider]) {
            action?(itemProviders)
        }
    }
}
