import AppKit
import SwiftUI

@MainActor
final class MacPortalTrial: ObservableObject {
    static let artwork = Bundle.main.url(forResource: "Portal Cube", withExtension: "png")
        .flatMap { NSImage(contentsOf: $0) }
    static let heldScale: CGFloat = 1.12
    static let settleDuration: TimeInterval = 0.33
    static let aspect = artwork.map { $0.size.width / $0.size.height } ?? (1344 / 1170)

    struct Hover {
        let offset: CGSize
        let angle: Double

        static let zero = Hover(offset: .zero, angle: 0)
    }

    let id: UUID
    let launchHeight: UInt8
    let arrivalEdgePose: PortalLink.TrialEdgePose?
    let effectStartedAt: TimeInterval
    @Published var dragOffset = CGSize.zero
    @Published var dragging = false
    @Published var returning = false
    @Published var returnHeight: UInt8?
    @Published var waitingForPhone = false
    @Published var dismissed = false
    var ready = false
    private var hoverStartsAt = TimeInterval.infinity
    private var grabResumesAt: TimeInterval = 0
    private var heldHover = Hover.zero

    init(_ trial: PortalLink.MacTrial, effectStartedAt: TimeInterval = CACurrentMediaTime()) {
        id = trial.id
        arrivalEdgePose = trial.arrivalEdgePose
        self.effectStartedAt = effectStartedAt
        launchHeight = trial.launchHeight
        returnHeight = trial.returnHeight
        returning = trial.returnHeight != nil
    }

    static func cubeWidth(in size: CGSize) -> CGFloat {
        min(235, min(size.width, size.height) * 0.36)
    }

    static func centerWidth(in size: CGSize) -> CGFloat {
        min(326, min(size.width, size.height) * 0.42)
    }

    func startHover(at time: TimeInterval) {
        hoverStartsAt = time
    }

    func canGrab(at time: TimeInterval) -> Bool {
        ready && !returning && !dismissed && time >= grabResumesAt
    }

    func hover(at time: TimeInterval, reduceMotion: Bool) -> Hover {
        guard !reduceMotion else { return .zero }
        if dragging { return heldHover }
        let elapsed = max(0, time - hoverStartsAt)
        let progress = min(1, elapsed / 0.35)
        let easeIn = progress * progress * (3 - 2 * progress)
        return Hover(offset: CGSize(width: 4 * sin(elapsed * 1.25) * easeIn,
                                    height: 11 * sin(elapsed * 1.9) * easeIn),
                     angle: 3.2 * sin(elapsed * 1.55) * easeIn)
    }

    func beginGrip(at time: TimeInterval, reduceMotion: Bool) {
        heldHover = hover(at: time, reduceMotion: reduceMotion)
        dragging = true
    }

    func settleGrip(at time: TimeInterval, reduceMotion: Bool) {
        let settled = time + (reduceMotion ? 0 : Self.settleDuration)
        hoverStartsAt = settled
        grabResumesAt = settled
        dragOffset = .zero
        dragging = false
    }
}

struct MacPortalTrialView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var trial: MacPortalTrial
    let onReady: () -> Void

    @State private var cubeArrived = false
    @State private var arrowReady = false

    var body: some View {
        GeometryReader { geometry in
            let pausesHover = !trial.returning && (!cubeArrived || trial.dragging)
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion || pausesHover)) { _ in
                scene(in: geometry.size, at: CACurrentMediaTime())
            }
        }
        .allowsHitTesting(false)
        .task {
            if reduceMotion {
                cubeArrived = true
                arrowReady = true
                onReady()
                return
            }
            do {
                try await Task.sleep(for: .milliseconds(90))
                withAnimation(.spring(response: 0.60, dampingFraction: 0.78)) { cubeArrived = true }
                try await Task.sleep(for: .milliseconds(335))
                arrowReady = true
                try await Task.sleep(for: .milliseconds(165))
                onReady()
            } catch { return }
        }
    }

    private func scene(in size: CGSize, at time: TimeInterval) -> some View {
        let width = MacPortalTrial.centerWidth(in: size)
        let height = width / MacPortalTrial.aspect
        let edgeWidth = MacPortalTrial.cubeWidth(in: size)
        let edgeHeight = edgeWidth / MacPortalTrial.aspect
        let edgeScale = edgeWidth / max(1, width)
        let hover = trial.hover(at: time, reduceMotion: reduceMotion)
        let center = CGPoint(x: size.width / 2 + hover.offset.width, y: size.height / 2 + hover.offset.height)
        let origin = TrialPortalCue.origin(nearCubeAt: center, size: CGSize(width: width, height: height),
                                           rightward: true, angle: hover.angle)
        let length = max(54, min(width * 0.92, size.width - origin.x - 16))
        let exiting = trial.dragging || trial.returning
        let phase = reduceMotion ? 0 : max(0, (time - trial.effectStartedAt) * 1.8)
        let parkedY = min(size.height - edgeHeight * 0.52 - 58, max(edgeHeight * 0.5 + 18,
                          size.height * CGFloat(trial.returnHeight ?? 128) / 255))
        let parkedX = size.width - edgeWidth * 0.49
        let entry = trial.arrivalEdgePose?.center(in: size, width: edgeWidth, at: .right)
            ?? CGPoint(x: size.width + edgeWidth / 2, y: size.height * CGFloat(trial.launchHeight) / 255)
        let cubeX = if trial.returning && trial.dismissed { size.width + edgeWidth / 2 }
                    else if trial.returning { parkedX + 2.5 * sin(phase * 0.75) }
                    else if !cubeArrived { entry.x }
                    else { center.x + trial.dragOffset.width }
        let cubeY = if trial.returning { parkedY + 6 * sin(phase) }
                    else if !cubeArrived { entry.y }
                    else { center.y + trial.dragOffset.height }
        let angle: Double = if reduceMotion { 0 }
                            else if trial.returning { 3.1 * sin(phase * 0.85) }
                            else { hover.angle + (trial.dragging ? 8 : 0) }
        let scale = if trial.returning { edgeScale * 0.80 }
                    else if !cubeArrived { edgeScale }
                    else { trial.dragging ? MacPortalTrial.heldScale : 1 }

        return ZStack {
            if arrowReady && !trial.waitingForPhone && !trial.dismissed {
                TrialPortalHint(origin: origin, length: length, rightward: true,
                                lines: [String(localized: "Drag me back to portal")], exiting: exiting)
            }

            MacPortalTrialCube(width: width, height: height, dragging: trial.dragging)
                .scaleEffect(scale)
                .rotationEffect(.degrees(angle))
                .position(x: cubeX, y: cubeY)
                .accessibilityLabel("Portal Cube")
                .accessibilityHint("Drag back to portal")

            if trial.returning && trial.waitingForPhone {
                offlineCue
                    .position(x: parkedX, y: parkedY + edgeHeight * 0.48 + 25)
            }
        }
        .opacity(trial.dismissed ? 0 : 1)
        .animation(reduceMotion ? nil : .spring(response: MacPortalTrial.settleDuration, dampingFraction: 0.84),
                   value: trial.dragging)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: trial.returning)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.24), value: trial.dismissed)
    }

    @ViewBuilder
    private var offlineCue: some View {
        let label = Text("Open Portal on iPhone")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(TrialPortalCue.brightWhite)
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
        if #available(macOS 26, *) {
            label.allowedDynamicRange(.high).glassEffect(.regular.tint(.black.opacity(0.50)), in: .capsule)
        } else {
            label.background(.black.opacity(0.72), in: .capsule)
        }
    }
}

struct MacPortalTrialPreview: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let pose: PortalLink.TrialEdgePose

    var body: some View {
        GeometryReader { geometry in
            let width = MacPortalTrial.cubeWidth(in: geometry.size)
            MacPortalTrialCube(width: width, height: width / MacPortalTrial.aspect, dragging: false)
                .position(pose.center(in: geometry.size, width: width, at: .right))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.075), value: pose)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct MacPortalTrialCube: View {
    let width: CGFloat
    let height: CGFloat
    let dragging: Bool

    var body: some View {
        Group {
            if let artwork = MacPortalTrial.artwork {
                if #available(macOS 26, *) {
                    Image(nsImage: artwork).resizable().allowedDynamicRange(.high).scaledToFit()
                } else {
                    Image(nsImage: artwork).resizable().scaledToFit()
                }
            }
        }
        .frame(width: width, height: height)
        .shadow(color: .black.opacity(dragging ? 0.37 : 0.21), radius: dragging ? 20 : 13, y: 10)
    }
}
