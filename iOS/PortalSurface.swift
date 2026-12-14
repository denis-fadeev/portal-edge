import QuartzCore
import SwiftUI

struct PhonePortalRoute {
    let link: PortalLink
    let controls: PortalControls
    let openSetup: () -> Void
}

struct PortalControls {
    let liftFeedback: () -> Void
    let trialLiftFeedback: () -> Void
    let invitationThresholdFeedback: () -> Void
    let trackTrial: (CGPoint?, CGFloat) -> Double
    let endTrialDrag: (Bool) -> Void
    let trackInvitation: (Double?, Bool) -> Void
    let trackInvitationDrag: (Double?, Bool, Bool) -> Void
    let endInvitationDrag: (Bool) -> Void
    let trackHeldFile: (CGPoint, PortalBottomTarget?) -> Void
    let endFileHold: () -> Void
    let beginArrival: (TimeInterval) -> UUID
    let landArrival: (UUID, TimeInterval) -> Void
    let track: (CGFloat?) -> Double
    let trackBottom: (Double?) -> Void
    let releaseBottom: (CGPoint, Bool, @escaping (Bool) -> Void) -> Void
    let setFileDropReady: (Bool) -> Void
    let cancel: () -> Void
    let sideDropBoundaryX: CGFloat
    let isOutsideFileDropZone: (CGFloat) -> Bool
    let trackRetraction: (CGFloat?, UUID?) -> Void
    let commitRetraction: () -> Void
    let release: () -> TimeInterval
    let beginSending: (CGPoint) -> Void
    let finish: (Bool, TimeInterval?) -> Void
    let trackClipboardPlaceholder: (Double?) -> Void
    let clipboardRelease: (CGPoint) -> Void

    func trackSideDrag(at point: CGPoint, from start: CGPoint, held: Bool) -> (pull: Double, ready: Bool) {
        let movement = abs(point.x - start.x)
        trackHeldFile(point, nil)
        let pull = track(movement >= 12 ? point.x : nil)
        let ready = movement >= 24 && PortalAppearance.isInDropZone(at: pull)
        setFileDropReady(held && ready)
        return (pull, ready)
    }
}

private struct PortalTabActiveKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var portalTabActive: Bool {
        get { self[PortalTabActiveKey.self] }
        set { self[PortalTabActiveKey.self] = newValue }
    }
}

struct PortalBottomTarget {
    let bounds: CGRect
    let footerInset: CGFloat

    var aperture: CGPoint { CGPoint(x: bounds.midX, y: bounds.maxY + 14) }
    private var depth: CGFloat { footerInset + 52 }
    var dropBoundaryY: CGFloat { bounds.maxY - depth + (depth - 32) * PortalAppearance.dropZoneStart }

    func pull(at point: CGPoint, from start: CGPoint) -> CGFloat {
        let halfWidth = min(220, max(1, bounds.width / 2 - 52))
        guard point.y - start.y >= 28, abs(point.x - bounds.midX) <= halfWidth,
              point.y <= bounds.maxY else { return 0 }
        return min(1, max(0, (point.y - bounds.maxY + depth) / (depth - 32)))
    }
}

private struct BurnPromptPlacement: PreferenceKey {
    struct Sample {
        let center: CGPoint
        let angle: Float
        let opacity: Float
        let text: PortalLight.PromptText

        func relative(to bounds: CGRect) -> PortalLight.BurnPrompt {
            let frame = BurnPromptFrame(
                pose: SIMD4(Float(center.x - bounds.minX), Float(center.y - bounds.minY), angle, opacity),
                geometry: SIMD4(Float(text.size.width + 2 * text.bleed), Float(text.size.height + 2 * text.bleed),
                                Float(text.bleed), 0),
                viewport: SIMD2(Float(bounds.width), Float(bounds.height))
            )
            return .init(frame: frame, text: text)
        }
    }

    static let defaultValue: Sample? = nil

    static func reduce(value: inout Sample?, nextValue: () -> Sample?) {
        if let next = nextValue() { value = next }
    }
}

struct PortalEffects: View {
    @Environment(\.portalTabActive) private var tabActive
    let frame: EffectFrame
    let flash: Canvas<EmptyView>?
    let bottomUsesFooter: Bool
    let bottomPromptReady: Bool
    let isBurningItem: Bool
    var rightEdge = false
    var surfaceBounds = CGRect.zero

    var isBottom: Bool { frame.bottom > 0.5 }

    var body: some View {
        ZStack {
            PortalLight(frame: tabActive && !isBottom ? frame : .init(), pass: .combined)
            if tabActive { flash }
        }
        .scaleEffect(x: rightEdge ? -1 : 1, y: 1)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    var headerLight: some View {
        GeometryReader { geometry in
            let origin = geometry.frame(in: .global).origin
            PortalLight(frame: aboveHeaderFrame, pass: .combined)
                .frame(width: surfaceBounds.width, height: surfaceBounds.height)
                .scaleEffect(x: rightEdge ? -1 : 1, y: 1)
                .position(x: surfaceBounds.midX - origin.x, y: surfaceBounds.midY - origin.y)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var aboveHeaderFrame: EffectFrame {
        // Keep both renderers prepared while tabs change and render only the scissored header pass here.
        guard frame.headerLightFraction > 0, !isBottom else { return .init() }
        var result = frame
        result.lightAboveHeader = 1
        return result
    }

    func bottomPrompt(_ title: LocalizedStringResource, held: Bool) -> some View {
        let bottomInset: CGFloat = 280.6
        let breathPhase = frame.motion.z > 0 ? Double(frame.burnBreathPhase) : 0
        let visible = bottomPromptReady && held
        let motion: Animation = if frame.motion.z > 0 && visible {
            .bouncy(duration: 0.34, extraBounce: 0.04)
        } else if frame.motion.z > 0 && isBurningItem {
            .easeInOut(duration: 0.40)
        } else {
            .easeOut(duration: 0.20)
        }
        let text = String(localized: title)
        return Text(verbatim: text)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .modifier(BottomPromptMotion(title: text, progress: visible ? 1 : 0, phase: breathPhase, bottomInset: bottomInset,
                                         travel: frame.motion.z > 0 ? bottomInset + 36 : 0))
            .animation(motion, value: visible)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private struct BottomPromptMotion: ViewModifier, Animatable {
        @Environment(\.dynamicTypeSize) private var dynamicType
        @Environment(\.displayScale) private var displayScale
        let title: String
        var progress: Double
        let phase: Double
        let bottomInset: CGFloat
        let travel: CGFloat

        var animatableData: Double {
            get { progress }
            set { progress = newValue }
        }

        func body(content: Content) -> some View {
            let opacity = min(1, max(0, progress))
            return content.hidden()
                .background {
                    GeometryReader { geometry in
                        let rect = geometry.frame(in: .global)
                        let rise = -4 * (1 - cos(phase))
                        let slide = travel * CGFloat(1 - progress)
                        let sample = BurnPromptPlacement.Sample(
                            center: CGPoint(x: rect.midX, y: rect.midY + rise + slide),
                            angle: Float((1.5 * .pi / 180) * sin(phase)), opacity: Float(opacity),
                            text: .init(title: title, size: geometry.size, bleed: 5,
                                        dynamicType: dynamicType, scale: displayScale)
                        )
                        Color.clear.preference(key: BurnPromptPlacement.self, value: opacity > 0 ? sample : nil)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, bottomInset)
        }
    }
}

struct PortalSurface<Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var outgoing: PhoneOutgoingTransfer
    @State private var playback: Playback?
    @State private var trialTracking = false
    @State private var invitationDropReady: Bool?
    @State private var trialPlayback: Playback?
    @State private var incoming: Playback?
    @State private var heldPreviewPlayback: Playback?
    @State private var clipboardPlayback: ClipboardPlayback?
    @State private var bottomPlayback: Playback?
    @State private var bottomRelease: BottomRelease?
    @State private var fileEmbers: Burst?
    @State private var burst: Burst?
    @State private var clipboardBurst: Burst?
    @State private var transferStartedAt: TimeInterval?
    @State private var confirmation: PortalConfirmation?
    @State private var confirmationKeepsOpen = false
    @State private var interruptedReceipt: InterruptedReceipt?
    @State private var sideDragPull: Double?
    @State private var incomingTransferStartedAt: TimeInterval?
    @State private var incomingConfirmation: PortalConfirmation?
    @State private var incomingArrivalID: UUID?
    @State private var waitingForReceipt = false
    @State private var retractingTransfer = false
    private struct FileHold {
        let startedAt = CACurrentMediaTime()
        var proximity: Float
    }

    private let filePortalInset: CGFloat = 14
    @State private var fileHold: FileHold?
    @State private var trialLiftCount = 0
    @State private var invitationThresholdCount = 0
    @State private var dropImpactCount = 0
    @State private var successCount = 0
    @StateObject private var haptics = PortalHaptics()

    @State private var incomingDestination: PortalLink.FileReception.Destination?
    @Binding var fileDropReady: Bool
    @ObservedObject var link: PortalLink
    var rightEdge = false
    let tabReady: Bool
    let incomingTabReady: Bool
    let headerBottom: CGFloat?
    let footerClearance: CGFloat
    private var edge: PortalFilePreview.Edge { rightEdge ? .right : .left }
    private var outgoingNeedsPortal: Bool { outgoing.hasWork(for: link) || outgoing.hasPresentation(for: edge) }

    let selectIncomingTab: (PortalLink.FileReception.Destination) -> Void
    let onIncomingVisibilityChanged: (Bool) -> Void
    var heldPreviewPull: Double? = nil
    @ViewBuilder let content: (PortalControls, PortalEffects) -> Content

    var body: some View {
        GeometryReader { geometry in
            let bounds = geometry.frame(in: .global)
            let size = geometry.size
            let edgeX: (CGFloat) -> CGFloat = { rightEdge ? bounds.maxX - $0 : $0 - bounds.minX }
            let headerFraction = if let headerBottom, tabReady, bounds.height > 0 {
                Float(min(1, max(0, (headerBottom - bounds.minY) / bounds.height)))
            } else { Float(0) }
            let bottom = tabReady ? bottomPlayback : nil
            let bottomUsesFooter = bottom != nil && bottom?.fade == nil
            let burnRelease = bottom != nil ? bottomRelease : nil
            let bottomPromptReady = bottomUsesFooter && burnRelease == nil && (bottom?.gradient.isInDropZone ?? false)
            let clipboard = playback == nil && incoming == nil && link.clipboardTabVisible ? clipboardPlayback : nil
            let liveHeldPreview = heldPreviewPull != nil ? heldPreviewPlayback : nil
            let closingHeldPreview = trialPlayback == nil ? heldPreviewPlayback : nil
            let sidePlayback = liveHeldPreview ?? playback ?? (incomingTabReady ? incoming : nil) ?? closingHeldPreview
            let showsTrial = bottom == nil && sidePlayback == nil && clipboard == nil && trialPlayback != nil
            let visible: Playback? = bottom ?? sidePlayback ?? clipboard?.playback ?? trialPlayback
            // Capture the aperture and its receipt together for every tick of this timeline.
            let (transferTime, receipt): (TimeInterval?, PortalConfirmation?) = if bottom != nil {
                (nil, nil)
            } else if let clipboard {
                (clipboard.releasedAt, clipboard.confirmation)
            } else if showsTrial {
                (nil, nil)
            } else if visible?.direction == .exit {
                (incomingTransferStartedAt, incomingConfirmation)
            } else {
                (retractingTransfer ? nil : transferStartedAt, confirmation)
            }
            let visibleBurst = bottom != nil ? nil : (clipboard != nil ? clipboardBurst : (retractingTransfer ? nil : burst))
            let controls = PortalControls(
                liftFeedback: { haptics.playLiftImpact() },
                trialLiftFeedback: { trialLiftCount += 1 },
                invitationThresholdFeedback: { invitationThresholdCount += 1 },
                trackTrial: { trackTrial(at: $0, in: bounds, cubeWidth: $1) },
                endTrialDrag: endTrialDrag,
                trackInvitation: trackInvitation,
                trackInvitationDrag: trackInvitationDrag,
                endInvitationDrag: endInvitationDrag,
                trackHeldFile: { point, bottomTarget in
                    trackHeldFile(at: point, in: bounds, bottomTarget: bottomTarget)
                },
                endFileHold: endFileHold,
                beginArrival: beginArrival, landArrival: landArrival,
                track: { track(at: $0.map(edgeX), width: size.width) },
                trackBottom: trackBottom,
                releaseBottom: { point, isFile, completion in
                    releaseBottom(from: CGPoint(x: point.x - bounds.minX, y: point.y - bounds.minY),
                                  isFile: isFile, completion: completion)
                },
                setFileDropReady: { fileDropReady = $0 },
                cancel: cancel,
                sideDropBoundaryX: rightEdge ? bounds.maxX - sideDropInset(width: size.width)
                    : bounds.minX + sideDropInset(width: size.width),
                isOutsideFileDropZone: { x in
                    !PortalAppearance.isInDropZone(at: sidePull(at: edgeX(x), width: size.width))
                },
                trackRetraction: { x, id in trackRetraction(at: x.map(edgeX), groupID: id, width: size.width) },
                commitRetraction: commitRetraction,
                release: release,
                beginSending: { beginSending(from: CGPoint(x: edgeX($0.x), y: $0.y - bounds.minY)) },
                finish: finish,
                trackClipboardPlaceholder: { pull in
                    guard link.clipboardDrag == nil else { return }
                    updateClipboardPlayback(pull: pull ?? 0, direction: .entrance)
                },
                clipboardRelease: { location in
                    haptics.stop()
                    guard !reduceMotion, link.clipboardTabVisible else { return }
                    clipboardBurst = Burst(startedAt: CACurrentMediaTime(),
                                           origin: CGPoint(x: location.x - bounds.minX, y: location.y - bounds.minY))
                }
            )
            let animatesArtwork = scenePhase == .active && tabReady && !reduceMotion &&
                (fileHold != nil || link.clipboardTabVisible)
            TimelineView(.animation(minimumInterval: 1.0 / 60,
                                    paused: visible == nil && visibleBurst == nil && !animatesArtwork)) { timeline in
                let now = CACurrentMediaTime()
                let pull = Float(visible?.pull.value(at: now) ?? 0)
                let approach = PortalAppearance.approach(at: pull)
                let visibility = burnRelease?.visibility(at: now) ?? visible?.visibility(at: now) ?? 0
                let sideReceipt = bottom == nil && clipboard == nil && !showsTrial && visible?.direction == .entrance
                    ? outgoingReceipt(at: now, transferringSince: transferTime) : nil
                let frame = effectFrame(for: visible, size: size, pull: pull, approach: approach,
                                        visibility: visibility, transferTime: transferTime, confirmation: receipt,
                                        receiptOverride: sideReceipt,
                                        bottom: bottom != nil, bottomRelease: burnRelease,
                                        headerFraction: headerFraction, steady: showsTrial, at: now)
                let flash = visibleBurst.map { transferLight(at: now, receipt: frame.confirmation, burst: $0) }
                content(controls, PortalEffects(frame: frame, flash: flash, bottomUsesFooter: bottomUsesFooter,
                                                bottomPromptReady: bottomPromptReady, isBurningItem: burnRelease?.isFile == true,
                                                rightEdge: rightEdge, surfaceBounds: bounds))
                    .frame(width: size.width, height: size.height)
                    .overlay {
                        // This clock stays active when the fire goes out and the deletion dialog opens.
                        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: fileEmbers == nil || !tabReady)) { _ in
                            let emberFrame = if tabReady, let fileEmbers {
                                EffectFrame(geometry: SIMD4(Float(size.height), Float(size.width), Float(size.width / 2), 0),
                                            motion: SIMD4(0, 0, 1, 1), bottom: 1,
                                            headerLightFraction: headerFraction,
                                            burnBurst: fileEmberFrame(fileEmbers, at: CACurrentMediaTime(),
                                                                      footerClearance: footerClearance))
                            } else {
                                EffectFrame()
                            }
                            PortalLight(frame: emberFrame, pass: .embers)
                        }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                    .overlayPreferenceValue(BurnPromptPlacement.self) { sample in
                        PortalLight(frame: bottom != nil ? frame : .init(), pass: .bottom,
                                    burnPrompt: tabReady ? sample?.relative(to: bounds) : nil)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    .transformEnvironment(\.phonePortalRipple) { ripple in
                        guard !rightEdge else { return }
                        ripple = PhonePortalRipple(bounds: bounds, pull: pull,
                                 strength: reduceMotion ? 0 : frame.geometry.w, phase: frame.pulsePhase,
                                 prism: frame.gradient, bottom: bottom != nil, elapsed: frame.motion.x)
                    }
                    .environment(\.portalArtworkTime, animatesArtwork ? now : nil)
                    .clipped()
                    .onChange(of: timeline.date, initial: true) { _, _ in
                        guard visible != nil, scenePhase == .active,
                              !showsTrial || trialTracking || link.trialDragActive || invitationDropReady != nil,
                              fileHold == nil, !waitingForReceipt, confirmation == nil,
                              incomingTransferStartedAt == nil, incomingConfirmation == nil,
                              clipboard?.releasedAt == nil, bottomRelease == nil else { return }
                        let activePortal = visible?.fade == nil ? visible : nil
                        let insideDropZone = (showsTrial ? invitationDropReady : nil)
                            ?? activePortal?.gradient.isInDropZone ?? false
                        haptics.update(pull: pull, gain: visibility,
                                       insideDropZone: insideDropZone,
                                       tracking: activePortal?.startedAt, at: now)
                    }
            }
            .onChange(of: visible == nil) { _, hidden in
                if hidden && fileHold == nil { haptics.stop() }
            }
            .onChange(of: showsTrial && link.trialDragActive) { wasTracking, isTracking in
                if wasTracking, !isTracking { haptics.stop() }
            }
        }
        .sensoryFeedback(.impact(weight: .medium, intensity: 0.75), trigger: trialLiftCount)
        .sensoryFeedback(.selection, trigger: invitationThresholdCount)
        .sensoryFeedback(.impact(flexibility: .rigid, intensity: 1), trigger: dropImpactCount)
        .sensoryFeedback(.success, trigger: successCount)
        .task(id: scenePhase == .active && tabReady ? fileHold?.startedAt : nil) {
            guard scenePhase == .active, tabReady, let startedAt = fileHold?.startedAt else { return }
            while !Task.isCancelled, let hold = fileHold, hold.startedAt == startedAt {
                let inside = if let bottomPlayback, bottomPlayback.fade == nil {
                    bottomPlayback.gradient.isInDropZone
                } else {
                    fileDropReady
                }
                haptics.update(pull: 0, gain: 1, insideDropZone: inside, tracking: startedAt,
                               fileProximity: hold.proximity, at: CACurrentMediaTime())
                do { try await Task.sleep(for: .milliseconds(16)) }
                catch { return }
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active {
                haptics.prepare()
                if outgoingNeedsPortal { updateSidePlayback(pull: 0.84, at: CACurrentMediaTime()) }
            } else {
                invitationDropReady = nil
                haptics.stop()
                if bottomRelease?.isFile == true { clearBottomPortal() }
                if phase == .background {
                    sideDragPull = nil
                    link.setPreparingLocalTransfer(false)
                    link.setPortalPull(nil)
                    if outgoing.phase != .waiting {
                        retractingTransfer = false
                        waitingForReceipt = false
                        playback = nil
                        burst = nil
                        transferStartedAt = nil
                        confirmation = nil
                        interruptedReceipt = nil
                    }
                    incoming = nil
                    incomingArrivalID = nil
                    incomingTransferStartedAt = nil
                    incomingConfirmation = nil
                    clipboardPlayback = nil
                    clipboardBurst = nil
                    fileEmbers = nil
                    clearBottomPortal()
                }
            }
        }
        .onChange(of: outgoingNeedsPortal) { _, wantsOpen in
            if wantsOpen, scenePhase != .background {
                let now = CACurrentMediaTime()
                interruptClosingReceipt(at: now)
                updateSidePlayback(pull: max(sideDragPull ?? 0, 0.84), at: now)
            } else {
                closeSidePortalIfIdle()
            }
        }
        .onDisappear {
            haptics.stop()
            fileEmbers = nil
            clearBottomPortal()
        }
        .onChange(of: tabReady) { _, ready in
            if !ready {
                endFileHold()
                fileEmbers = nil
                clearBottomPortal()
            }
        }
        .onReceive(link.clipboardDragMotion, perform: updateClipboardPlayback)
        .onReceive(link.$clipboardDrag, perform: updateClipboardPlayback)
        .onChange(of: link.clipboardTabVisible) { _, visible in
            if visible { updateClipboardPlayback(link.clipboardDrag) }
            else {
                clipboardPlayback = nil
                clipboardBurst = nil
            }
        }
        .onReceive(link.incomingDestination) { destination in
            if incomingDestination != destination || incomingConfirmation != nil {
                // A new drag can arrive while its predecessor is fading on the other tab.
                incoming = nil
                incomingArrivalID = nil
                incomingConfirmation = nil
                incomingTransferStartedAt = nil
                incomingDestination = destination
            }
            selectIncomingTab(destination)
        }
        .onChange(of: incoming != nil) { _, visible in onIncomingVisibilityChanged(visible) }
        .onChange(of: incomingTabReady) { _, ready in
            if !ready, let id = incomingArrivalID { landArrival(id, landingAt: CACurrentMediaTime()) }
        }
        .onChange(of: incomingTabReady ? link.remotePortalPull : nil, initial: true) { _, pull in
            Self.updateIncomingPlayback(&incoming, pull: pull,
                                        canFade: incomingTransferStartedAt == nil && incomingConfirmation == nil)
        }
        .onChange(of: heldPreviewPull, initial: true) { _, pull in
            Self.updateIncomingPlayback(&heldPreviewPlayback, pull: pull)
        }
        .task(id: heldPreviewPlayback?.endsAt) {
            guard let end = heldPreviewPlayback?.endsAt else { return }
            do { try await Task.sleep(for: .seconds(max(0, end - CACurrentMediaTime()))) }
            catch { return }
            if heldPreviewPlayback?.endsAt == end { heldPreviewPlayback = nil }
        }
        .onChange(of: link.trialPull, initial: true) { _, pull in
            if let pull {
                updateTrialPlayback(pull: pull, direction: .exit)
            }
        }
        .onChange(of: link.phoneTrial?.stage, initial: true) { _, stage in
            if stage == .ready, link.phoneTrial?.isPairing != true {
                updateTrialPlayback(pull: PortalLink.trialIdlePull, direction: .entrance)
            } else if stage == .returned {
                haptics.stop()
                updateTrialPlayback(pull: 0.84, direction: .exit)
                successCount += 1
            } else if stage == nil || stage == .ready {
                trialPlayback?.beginFade(at: CACurrentMediaTime())
            }
        }
        .task(id: trialPlayback?.endsAt) {
            guard let end = trialPlayback?.endsAt else { return }
            do { try await Task.sleep(for: .seconds(max(0, end - CACurrentMediaTime()))) }
            catch { return }
            if trialPlayback?.endsAt == end { trialPlayback = nil }
        }
        .onReceive(link.remotePreview.$value.map { $0?.releasedAt }.removeDuplicates()) { startedAt in
            if let startedAt {
                if incomingTransferStartedAt == nil { beginIncomingTransfer(at: startedAt) }
            } else if incomingConfirmation == nil, link.remotePortalPull == nil {
                incomingTransferStartedAt = nil
                incoming?.beginFade(at: CACurrentMediaTime())
            }
        }
        .onReceive(link.fileReception, perform: receiveFile)
        .task(id: playback?.endsAt) {
            guard let end = playback?.endsAt else { return }
            do { try await Task.sleep(for: .seconds(max(0, end - CACurrentMediaTime()))) }
            catch { return }
            if playback?.endsAt == end { playback = nil }
        }
        .task(id: incoming?.endsAt) {
            guard let end = incoming?.endsAt else { return }
            do { try await Task.sleep(for: .seconds(max(0, end - CACurrentMediaTime()))) }
            catch { return }
            if incoming?.endsAt == end { incoming = nil }
        }
        .task(id: fileEmbers?.startedAt) {
            guard let startedAt = fileEmbers?.startedAt else { return }
            do { try await Task.sleep(for: .seconds(max(0, startedAt + Double(EffectFrame.fileEmberDuration) - CACurrentMediaTime()))) }
            catch { return }
            if fileEmbers?.startedAt == startedAt { fileEmbers = nil }
        }
        .task(id: bottomRelease?.endsAt ?? bottomPlayback?.endsAt) {
            guard let end = bottomRelease?.endsAt ?? bottomPlayback?.endsAt else { return }
            let displayTime = bottomRelease?.isFile == false ? 1.0 / 30 : 0
            do { try await Task.sleep(for: .seconds(max(0, end + displayTime - CACurrentMediaTime()))) }
            catch { return }
            guard (bottomRelease?.endsAt ?? bottomPlayback?.endsAt) == end else { return }
            clearBottomPortal(finished: scenePhase == .active && tabReady)
        }
        .task(id: clipboardPlayback?.endsAt) {
            guard let end = clipboardPlayback?.endsAt else { return }
            do { try await Task.sleep(for: .seconds(max(0, end - CACurrentMediaTime()))) }
            catch { return }
            if clipboardPlayback?.endsAt == end { clipboardPlayback = nil }
        }
        .task(id: burst?.startedAt) {
            guard let startedAt = burst?.startedAt else { return }
            do { try await Task.sleep(for: .seconds(Burst.duration)) }
            catch { return }
            if burst?.startedAt == startedAt { burst = nil }
        }
        .task(id: clipboardBurst?.startedAt) {
            guard let startedAt = clipboardBurst?.startedAt else { return }
            do { try await Task.sleep(for: .seconds(Burst.duration)) }
            catch { return }
            if clipboardBurst?.startedAt == startedAt { clipboardBurst = nil }
        }
        .task(id: confirmation?.endsAt) {
            guard let end = confirmation?.endsAt else { return }
            do { try await Task.sleep(for: .seconds(max(0, end - CACurrentMediaTime()))) }
            catch { return }
            guard confirmation?.endsAt == end else { return }
            let keptOpen = confirmationKeepsOpen
            confirmation = nil
            if !waitingForReceipt { transferStartedAt = nil }
            if !outgoingNeedsPortal && sideDragPull == nil && !waitingForReceipt {
                if keptOpen { fadeSidePlayback() } else { playback = nil }
            }
        }
        .task(id: incomingConfirmation?.endsAt) {
            guard let end = incomingConfirmation?.endsAt, end.isFinite else { return }
            do { try await Task.sleep(for: .seconds(max(0, end - CACurrentMediaTime()))) }
            catch { return }
            guard incomingConfirmation?.endsAt == end else { return }
            incomingConfirmation = nil
            incomingArrivalID = nil
            if let pull = link.remotePortalPull {
                incoming?.retarget(to: pull, at: CACurrentMediaTime())
            } else {
                incomingTransferStartedAt = nil
                incoming = nil
            }
        }
    }

    private func filePortalTravel(width: CGFloat) -> CGFloat {
        max(1, min(218, width * 0.58) - filePortalInset)
    }

    private func sideDropInset(width: CGFloat) -> CGFloat {
        filePortalInset + (1 - PortalAppearance.dropZoneStart) * filePortalTravel(width: width)
    }

    private func trackHeldFile(at point: CGPoint, in bounds: CGRect, bottomTarget: PortalBottomTarget?) {
        let progress: CGFloat
        if let bottomTarget {
            progress = (point.y - bounds.minY) / max(1, bottomTarget.dropBoundaryY - bounds.minY)
        } else {
            let dropX = sideDropInset(width: bounds.width)
            let travel = rightEdge ? point.x - bounds.minX : bounds.maxX - point.x
            progress = travel / max(1, bounds.width - dropX)
        }
        let proximity = Float(min(1, max(0, progress)))
        if fileHold == nil { fileHold = FileHold(proximity: proximity) }
        else { fileHold?.proximity = proximity }
    }

    private func endFileHold() {
        guard fileHold != nil else { return }
        fileHold = nil
        haptics.stop()
    }

    private func trackTrial(at point: CGPoint?, in bounds: CGRect, cubeWidth: CGFloat) -> Double {
        let distance = point.map { $0.x - bounds.minX }
        let pull = distance.map { sidePull(at: $0, width: bounds.width) } ?? 0
        let target = max(PortalLink.trialIdlePull, pull)
        let position = point.flatMap { point -> (height: CGFloat, fraction: CGFloat)? in
            let fraction = 0.5 - (point.x - bounds.minX) / cubeWidth
            guard fraction > 0, bounds.height > 0 else { return nil }
            return ((point.y - bounds.minY) / bounds.height, fraction)
        }
        if trialTracking && pull <= PortalLink.trialIdlePull { haptics.stop() }
        trialTracking = pull > PortalLink.trialIdlePull
        updateTrialPlayback(pull: target, direction: .entrance)
        link.publishTrialMotion(target, position: position)
        return pull
    }

    private func endTrialDrag(sent: Bool) {
        trialTracking = false
        fileDropReady = false
        haptics.stop()
        if sent {
            dropImpactCount += 1
            if link.phoneTrial?.stage == .sending {
                updateTrialPlayback(pull: 0.84, direction: .entrance)
                trialPlayback?.beginFade(at: CACurrentMediaTime(), duration: 0.40)
            }
        } else if link.phoneTrial?.stage == .ready {
            updateTrialPlayback(pull: PortalLink.trialIdlePull, direction: .entrance)
            link.publishTrialMotion(PortalLink.trialIdlePull)
        }
    }

    private func updateTrialPlayback(pull: Double, direction: PortalDirection) {
        let now = CACurrentMediaTime()
        if trialPlayback?.direction == direction, trialPlayback?.fade == nil {
            trialPlayback?.retarget(to: pull, at: now)
        } else {
            trialPlayback = Playback(startedAt: now, target: pull, direction: direction)
        }
    }

    private func trackInvitation(pull: Double?, receiving: Bool) {
        guard let pull else {
            trialPlayback?.beginFade(at: CACurrentMediaTime())
            return
        }
        updateTrialPlayback(pull: pull, direction: receiving ? .exit : .entrance)
    }

    private func trackInvitationDrag(pull: Double?, receiving: Bool, ready: Bool) {
        guard let pull, PortalAppearance.approach(at: Float(pull)) > 0 else {
            endInvitationDrag(completed: false)
            trackInvitation(pull: nil, receiving: receiving)
            return
        }
        invitationDropReady = ready
        trackInvitation(pull: pull, receiving: receiving)
    }

    private func endInvitationDrag(completed: Bool) {
        if invitationDropReady != nil {
            invitationDropReady = nil
            haptics.stop()
        }
        if completed { dropImpactCount += 1 }
    }

    private static func updateIncomingPlayback(_ playback: inout Playback?, pull: Double?, canFade: Bool = true) {
        let now = CACurrentMediaTime()
        guard let pull else {
            if canFade { playback?.beginFade(at: now) }
            return
        }
        if playback?.fade == nil, playback != nil {
            playback?.retarget(to: pull, at: now)
        } else {
            playback = Playback(startedAt: now, target: pull, direction: .exit)
        }
    }

    private func track(at x: CGFloat?, width: CGFloat) -> Double {
        guard let x else { cancel(); return 0 }
        let pull = sidePull(at: x, width: width)
        guard PortalAppearance.approach(at: Float(pull)) > 0 else { cancel(); return 0 }
        let time = CACurrentMediaTime()
        if bottomRelease == nil { bottomPlayback = nil }
        sideDragPull = pull
        interruptClosingReceipt(at: time)
        updateSidePlayback(pull: outgoingNeedsPortal ? max(0.84, pull) : pull, at: time)
        if !outgoing.isActive && !link.isTransferring { link.setPortalPull(pull) }
        return pull
    }

    private func sidePull(at x: CGFloat, width: CGFloat) -> Double {
        1 - min(1, max(0, Double((x - filePortalInset) / filePortalTravel(width: width))))
    }

    private func updateSidePlayback(pull: Double, at time: TimeInterval) {
        if playback == nil {
            playback = Playback(startedAt: time, target: pull)
        } else {
            playback?.retarget(to: pull, at: time)
        }
    }

    private func interruptClosingReceipt(at time: TimeInterval) {
        guard confirmation != nil, !confirmationKeepsOpen else { return }
        let current = outgoingReceipt(at: time, transferringSince: transferStartedAt)
        interruptedReceipt = InterruptedReceipt(sample: current, startedAt: time)
        confirmation = nil
        if !waitingForReceipt { transferStartedAt = nil }
    }

    private func outgoingReceipt(at time: TimeInterval, transferringSince start: TimeInterval?) -> PortalConfirmation.Sample {
        var sample = PortalConfirmation.sample(at: time, transferringSince: start,
                                               confirmation: confirmation, animate: !reduceMotion)
        if confirmation != nil, confirmationKeepsOpen {
            let closed = 1 - sample.visibility
            // Keep the receipt's swell and return to the open aperture instead of closing it.
            sample.expansion += reduceMotion ? 0 : 0.58 * closed
            sample.tint *= sample.visibility
            sample.visibility = 1
        }
        return interruptedReceipt?.sample(at: time, toward: sample) ?? sample
    }

    private func trackRetraction(at x: CGFloat?, groupID: UUID?, width: CGFloat) {
        let now = CACurrentMediaTime()
        if let x, let groupID {
            guard outgoing.canCancel(groupID) else { return }
            retractingTransfer = true
            let pull = sidePull(at: x, width: width)
            if outgoing.needsPortalWhenRetracting(groupID, on: edge, through: link) || sideDragPull != nil {
                updateSidePlayback(pull: max(0.84, pull, sideDragPull ?? 0), at: now)
            } else if PortalAppearance.approach(at: Float(pull)) > 0 {
                updateSidePlayback(pull: pull, at: now)
            } else {
                fadeSidePlayback()
            }
        } else if retractingTransfer {
            retractingTransfer = false
            if outgoingNeedsPortal || sideDragPull != nil {
                updateSidePlayback(pull: max(outgoingNeedsPortal ? 0.84 : 0, sideDragPull ?? 0), at: now)
            }
        }
    }

    private func commitRetraction() {
        retractingTransfer = false
        if !outgoingNeedsPortal && sideDragPull == nil {
            burst = nil
            fadeSidePlayback()
        }
    }

    private func updateClipboardPlayback(_ drag: PortalLink.ClipboardDrag?) {
        guard link.clipboardTabVisible else { return }
        updateClipboardPlayback(pull: drag?.pull ?? 0, direction: drag?.direction == .toPhone ? .exit : .entrance,
                                drag: drag)
        if let drag, drag.pull > Double(PortalAppearance.approachStart), drag.releasedAt != nil { haptics.stop() }
    }

    private func updateClipboardPlayback(pull: Double, direction: PortalDirection, drag: PortalLink.ClipboardDrag? = nil) {
        guard link.clipboardTabVisible else { return }
        let now = CACurrentMediaTime()
        guard pull > Double(PortalAppearance.approachStart) else {
            // The transport clears a successful drag while its visual tail is still closing.
            if clipboardPlayback?.confirmation == nil {
                clipboardPlayback?.releasedAt = nil
                clipboardPlayback?.playback.beginFade(at: now)
            }
            return
        }
        // An orange clipboard drag can take over while the bottom aperture is still fading.
        if bottomPlayback?.fade != nil, bottomRelease == nil { bottomPlayback = nil }
        var current: ClipboardPlayback
        if let previous = clipboardPlayback, previous.id == drag?.id,
           previous.playback.direction == direction, previous.playback.fade == nil {
            current = previous
            current.playback.retarget(to: pull, at: now)
        } else {
            current = ClipboardPlayback(id: drag?.id, playback: Playback(startedAt: now, target: pull, direction: direction))
        }
        current.releasedAt = drag?.releasedAt
        if current.confirmation == nil, let start = drag?.confirmationAt {
            current.confirmation = .greenReceipt(startedAt: max(start, now))
        }
        clipboardPlayback = current
    }

    private func cancel() {
        fileDropReady = false
        guard sideDragPull != nil else { return }
        sideDragPull = nil
        if fileHold == nil { haptics.stop() }
        if outgoingNeedsPortal {
            updateSidePlayback(pull: 0.84, at: CACurrentMediaTime())
        } else {
            if !link.isTransferring { link.setPortalPull(nil) }
            closeSidePortalIfIdle()
        }
    }

    private func closeSidePortalIfIdle() {
        if sideDragPull == nil && !outgoingNeedsPortal && !waitingForReceipt && confirmation == nil {
            fadeSidePlayback()
        }
    }

    private func fadeSidePlayback() {
        playback?.beginFade(at: CACurrentMediaTime())
    }

    private func release() -> TimeInterval {
        fileDropReady = false
        sideDragPull = nil
        haptics.stop()
        let time = CACurrentMediaTime()
        interruptClosingReceipt(at: time)
        updateSidePlayback(pull: 0.84, at: time)
        return time
    }

    private func beginSending(from location: CGPoint) {
        let now = CACurrentMediaTime()
        interruptClosingReceipt(at: now)
        transferStartedAt = now
        waitingForReceipt = true
        updateSidePlayback(pull: max(0.84, sideDragPull ?? 0), at: now)
        if !reduceMotion { burst = Burst(startedAt: now, origin: location) }
        link.setPreparingLocalTransfer(true)
        link.releaseFilePreview(at: now)
        link.setPortalPull(0.84)
    }

    private func finish(_ saved: Bool, confirmationAt: TimeInterval?) {
        let now = CACurrentMediaTime()
        waitingForReceipt = false
        retractingTransfer = false
        link.setPreparingLocalTransfer(false)
        link.setPortalPull(nil)
        if !saved { link.abortOutgoingBatch() }
        link.finishFilePreview(at: saved ? confirmationAt : nil)
        if saved {
            let previous = confirmation.map { _ in outgoingReceipt(at: now, transferringSince: transferStartedAt) }
            confirmationKeepsOpen = sideDragPull != nil || outgoing.hasWork(for: link)
            confirmation = .greenReceipt(startedAt: max(now, confirmationAt ?? now),
                                         holdUntil: outgoing.departureEnd(for: edge))
            if let previous {
                interruptedReceipt = InterruptedReceipt(sample: previous, startedAt: now)
            }
            dropImpactCount += 1
        } else {
            transferStartedAt = nil
            burst = nil
            closeSidePortalIfIdle()
        }
    }

    private func receiveFile(_ event: PortalLink.FileReception) {
        let now = CACurrentMediaTime()
        switch event {
        case let .started(startedAt):
            if incomingTransferStartedAt == nil { beginIncomingTransfer(at: startedAt ?? now) }
        case let .saved(_, _, _, _, final):
            if final { successCount += 1 }
        case .interrupted, .photoSaveFailed:
            incomingTransferStartedAt = nil
            if incomingConfirmation == nil && link.remotePortalPull == nil { incoming?.beginFade(at: now) }
        }
    }

    private func beginIncomingTransfer(at startedAt: TimeInterval) {
        let now = CACurrentMediaTime()
        incomingTransferStartedAt = startedAt
        incomingConfirmation = nil
        incomingArrivalID = nil
        if incoming == nil || incoming?.fade != nil {
            incoming = Playback(startedAt: now, target: 0.84, direction: .exit)
        } else {
            incoming?.retarget(to: 0.84, at: now)
        }
        haptics.stop()
    }

    private func beginArrival(scheduledAt: TimeInterval) -> UUID {
        let now = CACurrentMediaTime()
        if incoming != nil {
            // Clearing the network preview can start a fade one frame before the grid takes over.
            incoming?.retarget(to: 0.84, at: now)
        } else {
            incoming = Playback(startedAt: now, target: 0.84, direction: .exit)
        }
        incomingTransferStartedAt = incomingTransferStartedAt ?? now
        let id = UUID()
        incomingArrivalID = id
        // The visible destination owns this receipt until its tiles are ready to animate.
        incomingConfirmation = .greenReceipt(startedAt: max(now, scheduledAt), holdUntil: .infinity)
        return id
    }

    private func landArrival(_ id: UUID, landingAt: TimeInterval) {
        // Only the first schedule wins. A cancelled grid task may also release its hold in defer.
        guard incomingArrivalID == id, incomingConfirmation != nil else { return }
        incomingArrivalID = nil
        incomingConfirmation?.holdUntil = landingAt
    }

    private func clearBottomPortal(finished: Bool = false) {
        let release = bottomRelease
        bottomPlayback = nil
        bottomRelease = nil
        release?.completion(finished)
    }

    private func trackBottom(_ pull: Double?) {
        guard tabReady, bottomRelease == nil else { return }
        let now = CACurrentMediaTime()
        guard let pull, PortalAppearance.approach(at: Float(pull)) > 0 else {
            if let bottomPlayback, bottomPlayback.fade == nil {
                if fileHold == nil { haptics.stop() }
                self.bottomPlayback?.beginFade(at: now)
            }
            return
        }
        if bottomPlayback == nil || bottomPlayback?.fade != nil {
            bottomPlayback = Playback(startedAt: now, target: pull)
        } else {
            bottomPlayback?.retarget(to: pull, at: now)
        }
    }

    private func releaseBottom(from location: CGPoint, isFile: Bool, completion: @escaping (Bool) -> Void) {
        guard tabReady, scenePhase == .active, bottomRelease == nil, bottomPlayback != nil else {
            completion(false)
            return
        }
        haptics.stop()
        let now = CACurrentMediaTime()
        let duration: TimeInterval = reduceMotion ? 0.24 : (isFile ? 1.0 : 0.38)
        bottomRelease = BottomRelease(startedAt: now, origin: location,
                                      duration: duration, isFile: isFile, completion: completion)
        if isFile && !reduceMotion { fileEmbers = Burst(startedAt: now, origin: location) }
        dropImpactCount += 1
    }

    private func fileEmberFrame(_ burst: Burst, at time: TimeInterval, footerClearance: CGFloat = 0) -> SIMD4<Float> {
        SIMD4(Float(burst.origin.x), Float(footerClearance), Float(time - burst.startedAt), 2)
    }

    private func transferLight(at time: TimeInterval, receipt: PortalConfirmation.Sample, burst: Burst) -> Canvas<EmptyView> {
        Canvas { context, size in
            let aperture = CGPoint(x: 0, y: size.height / 2)
            let origin = CGPoint(x: max(25, burst.origin.x), y: burst.origin.y)
            let tint = Double(receipt.tint)
            let aura = Color(red: 0.13 * tint, green: 1, blue: 1 - 0.52 * tint)
            let core = Color.white
            for index in 0..<27 {
                let phase = min(1, max(0, ((time - burst.startedAt) - Double(index % 7) * 0.016) / 0.30))
                let flight = phase * phase
                let spread = sin(Double(index) * 2.4) * Double(14 + index * 3)
                let x = origin.x + CGFloat(6 + (index * 17) % 52) * (1 - flight) + (aperture.x - origin.x) * flight
                let y = origin.y + (aperture.y - origin.y) * flight + spread * (1 - flight)
                let width = CGFloat(3 + index % 5) + 12 * flight
                let light = max(0, sin(.pi * phase)) * Double(receipt.visibility)
                let streak = CGRect(x: x, y: y, width: width, height: index.isMultiple(of: 3) ? 0.8 : 0.4)
                context.fill(Path(ellipseIn: streak.insetBy(dx: -5, dy: -0.75)), with: .color(aura.opacity(light * 0.30)))
                context.fill(Path(ellipseIn: streak), with: .color(core.opacity(light)))
            }
        }
    }

    private func effectFrame(for playback: Playback?, size: CGSize, pull: Float, approach: Float, visibility: Float,
                             transferTime: TimeInterval?, confirmation: PortalConfirmation?,
                             receiptOverride: PortalConfirmation.Sample?, bottom: Bool, bottomRelease: BottomRelease?,
                             headerFraction: Float, steady: Bool, at time: TimeInterval) -> EffectFrame {
        let elapsed = playback.map { max(0, time - $0.startedAt) } ?? 0
        let receipt = receiptOverride ?? PortalConfirmation.sample(at: time, transferringSince: transferTime,
                                                                   confirmation: confirmation, animate: !reduceMotion)
        let strength = receipt.intensity(from: PortalAppearance.intensity(at: approach) * visibility)
        var gradient = playback?.gradient.frame(at: time, steady: steady) ?? .zero
        gradient.w = PortalPulse.transferBreath(for: receipt, animate: !reduceMotion)
        let burnBurst: SIMD4<Float> = if bottom, let fileEmbers {
            fileEmberFrame(fileEmbers, at: time)
        } else if let bottomRelease, !bottomRelease.isFile, !reduceMotion {
            SIMD4(Float(bottomRelease.origin.x), Float(bottomRelease.origin.y), Float(time - bottomRelease.startedAt), 1)
        } else { .zero }
        return EffectFrame(
            geometry: SIMD4(Float(bottom ? size.height : size.width), Float(bottom ? size.width : size.height),
                            Float(bottom ? size.width / 2 : size.height / 2), strength),
            motion: SIMD4(Float(reduceMotion ? 1 : elapsed), gradient.x, reduceMotion ? 0 : 1, 1),
            approach: max(approach, receipt.tint * 0.83),
            pulsePhase: PortalPulse.phase(at: link.synchronizedTime(time)),
            pulsePull: pull,
            exitAmount: (playback?.direction ?? .entrance).rawValue,
            gradient: gradient,
            confirmation: receipt,
            bottom: bottom ? 1 : 0,
            headerLightFraction: headerFraction,
            burnBreathPhase: bottom ? max(0, gradient.z - 0.66) * (2 * .pi / 2.3) : 0,
            burnBurst: burnBurst,
            burnShape: bottomRelease?.fireShape(at: time) ?? SIMD3(1, 1, 0)
        )
    }

    private struct BottomRelease {
        let startedAt: TimeInterval
        let origin: CGPoint
        let duration: TimeInterval
        let isFile: Bool
        let completion: (Bool) -> Void

        var endsAt: TimeInterval { startedAt + duration }

        func visibility(at time: TimeInterval) -> Float {
            isFile ? 1 - Self.smooth((time - startedAt - duration * 0.58) / (duration * 0.42))
                : Self.smooth((endsAt - time) / (duration * 0.77))
        }

        func fireShape(at time: TimeInterval) -> SIMD3<Float> {
            guard isFile else { return SIMD3(1, 1, 0) }
            let cooling = Self.smooth((time - startedAt) / duration)
            return SIMD3(max(0.025, 1 - cooling), 1 - 0.68 * cooling, cooling)
        }

        private static func smooth(_ fraction: TimeInterval) -> Float {
            let t = Float(min(1, max(0, fraction)))
            return t * t * (3 - 2 * t)
        }
    }

    private struct Burst {
        static var duration: TimeInterval { 0.43 }
        let startedAt: TimeInterval
        let origin: CGPoint
    }

    private struct ClipboardPlayback {
        let id: UUID?
        var playback: Playback
        var releasedAt: TimeInterval?
        var confirmation: PortalConfirmation?

        var endsAt: TimeInterval? { confirmation?.endsAt ?? playback.endsAt }
    }

    private struct InterruptedReceipt {
        let sample: PortalConfirmation.Sample
        let startedAt: TimeInterval

        func sample(at time: TimeInterval, toward target: PortalConfirmation.Sample) -> PortalConfirmation.Sample {
            let t = Float(min(1, max(0, (time - startedAt) / 0.25)))
            let blend = t * t * (3 - 2 * t)
            func mix(_ from: Float, _ to: Float) -> Float { from + (to - from) * blend }
            return PortalConfirmation.Sample(tint: mix(sample.tint, target.tint),
                                             expansion: mix(sample.expansion, target.expansion),
                                             streamTime: mix(sample.streamTime, target.streamTime),
                                             visibility: mix(sample.visibility, target.visibility))
        }
    }

    private struct Playback {
        let startedAt: TimeInterval
        let direction: PortalDirection
        private(set) var fade: (start: TimeInterval, duration: TimeInterval)?
        private var fadeVisibility: Float = 1
        private var reopening: (time: TimeInterval, visibility: Float)?
        private(set) var pull: PortalPull
        private(set) var gradient: PortalGradient

        init(startedAt: TimeInterval, target: Double, direction: PortalDirection = .entrance) {
            self.startedAt = startedAt
            self.direction = direction
            pull = PortalPull(at: startedAt, target: target)
            gradient = PortalGradient(at: startedAt)
            gradient.update(pull: target, at: startedAt)
        }

        var endsAt: TimeInterval? { fade.map { $0.start + $0.duration } }

        mutating func retarget(to target: Double, at time: TimeInterval) {
            if fade != nil {
                reopening = (time, visibility(at: time))
                fade = nil
            }
            pull.retarget(to: target, at: time)
            gradient.update(pull: target, at: time)
        }

        mutating func beginFade(at time: TimeInterval, duration: TimeInterval = 0.56) {
            guard fade == nil else { return }
            fadeVisibility = visibility(at: time)
            fade = (time, duration)
            reopening = nil
            gradient.update(pull: 0, at: time)
        }

        func visibility(at time: TimeInterval) -> Float {
            func smooth(_ fraction: TimeInterval) -> Float {
                let t = Float(min(1, max(0, fraction)))
                return t * t * (3 - 2 * t)
            }
            if let fade { return fadeVisibility * (1 - smooth((time - fade.start) / fade.duration)) }
            if let reopening {
                return reopening.visibility + (1 - reopening.visibility) * smooth((time - reopening.time) / 0.28)
            }
            return 1
        }
    }
}

struct PhonePortalRipple: EnvironmentKey, Equatable {
    static let defaultValue = PhonePortalRipple(bounds: .zero, pull: 0, strength: 0, phase: 0, prism: .zero)

    let bounds: CGRect
    let pull: Float
    let strength: Float
    let phase: Float
    let prism: SIMD4<Float>
    var bottom = false
    var elapsed: Float = 0

    func affects(_ frame: CGRect) -> Bool {
        guard strength > 0.001 else { return false }
        return bottom ? bounds.maxY - frame.maxY < bounds.height * 0.64 + 1
            : frame.minX - bounds.minX < bounds.width * 0.64 + 1
    }
}

extension EnvironmentValues {
    var phonePortalRipple: PhonePortalRipple {
        get { self[PhonePortalRipple.self] }
        set { self[PhonePortalRipple.self] = newValue }
    }
}

struct PortalRefraction: ViewModifier {
    nonisolated static let sampleOffset = CGSize(width: 26, height: 18)
    @Environment(\.phonePortalRipple) private var ripple
    var tileFrame: CGRect?
    var hasTransparentMargin = false

    func body(content: Content) -> some View {
        // Apply the shader inside the scroll views so UIKit can render and scroll normally.
        content.visualEffect { [ripple] view, geometry in
            let position = tileFrame ?? geometry.frame(in: .global)
            let x = position.minX - ripple.bounds.minX
            return view.layerEffect(
                ShaderLibrary.portalRipple(.boundingRect,
                    .float4(Float(x), Float(position.minY - ripple.bounds.minY),
                            Float(ripple.bounds.width), Float(ripple.bounds.height)),
                    .float(ripple.pull), .float(ripple.strength), .float(ripple.phase),
                    .float4(ripple.prism.x, ripple.prism.y, ripple.prism.z, ripple.prism.w),
                    .float(hasTransparentMargin ? 1 : 0),
                    .float(ripple.bottom ? 1 : 0),
                    .float(ripple.elapsed)),
                maxSampleOffset: Self.sampleOffset,
                isEnabled: ripple.affects(position)
            )
        }
    }
}
