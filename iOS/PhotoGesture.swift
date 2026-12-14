import QuartzCore
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

struct PortalHeldMotion {
    let offset: CGSize
    let angle: Angle

    static let zero = Self(offset: .zero, angle: .zero)

    static func sample(since startedAt: TimeInterval, at time: TimeInterval = CACurrentMediaTime(),
                       item index: Int = 0, amplitude: Double = 1) -> Self {
        let elapsed = max(0, time - startedAt)
        let gain = amplitude * easeInOut(elapsed / 0.50)
        // The fixed stack slot gives each card its own rhythm without changing the stack layout.
        let period = 5.8 + Double(index % 7) * 0.31 + Double(index / 7) * 0.07
        let phase = elapsed * (2 * .pi / period) + Double(index) * 2.4
        let angle = (2.4 - Double(index % 3) * 0.28) * sin(phase + 0.55) * gain
        return Self(offset: CGSize(width: 2.6 * sin(phase) * gain,
                                   height: 3.2 * cos(phase) * gain),
                    angle: .degrees(angle))
    }

    static func easeInOut(_ progress: Double) -> Double {
        let fraction = min(1, max(0, progress))
        return fraction * fraction * (3 - 2 * fraction)
    }
}

private struct PortalArtworkTimeKey: EnvironmentKey {
    static let defaultValue: TimeInterval? = nil
}

extension EnvironmentValues {
    var portalArtworkTime: TimeInterval? {
        get { self[PortalArtworkTimeKey.self] }
        set { self[PortalArtworkTimeKey.self] = newValue }
    }
}

private struct PortalHeldArtwork: ViewModifier {
    @Environment(\.portalArtworkTime) private var time
    let startedAt: TimeInterval?
    let index: Int
    let amplitude: Double
    let frozenAt: TimeInterval?

    func body(content: Content) -> some View {
        let motion = if let startedAt, let sampleTime = frozenAt ?? time {
            PortalHeldMotion.sample(since: startedAt, at: sampleTime, item: index, amplitude: amplitude)
        } else {
            PortalHeldMotion.zero
        }
        content.rotationEffect(motion.angle).offset(motion.offset)
    }
}

extension View {
    func portalHeldMotion(since startedAt: TimeInterval?, item index: Int = 0,
                          amplitude: Double = 1, frozenAt: TimeInterval? = nil) -> some View {
        modifier(PortalHeldArtwork(startedAt: startedAt, index: index, amplitude: amplitude, frozenAt: frozenAt))
    }
}

struct PhotoGestureEvent {
    let state: UIGestureRecognizer.State
    let location: CGPoint
    let translation: CGSize
    let velocity: CGPoint
}

struct PhotoTouches: UIViewRepresentable {
    var tap: (() -> Void)?
    var dismiss: ((PhotoGestureEvent) -> Void)?
    var canTap: () -> Bool = { true }
    var canHold: (CGPoint) -> Bool = { _ in true }
    let hold: (PhotoGestureEvent) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(actions: self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.accessibilityElementsHidden = true
        context.coordinator.install(on: view)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.actions = self
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var actions: PhotoTouches

        init(actions: PhotoTouches) { self.actions = actions }

        @discardableResult func install(on view: UIView) -> UILongPressGestureRecognizer {
            let press = PrimaryTouchHold(target: self, action: #selector(handleHold(_:)))
            press.minimumPressDuration = 0.145
            press.allowableMovement = 11
            press.numberOfTouchesRequired = 1
            press.delegate = self
            view.addGestureRecognizer(press)

            if actions.tap != nil {
                let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
                tap.require(toFail: press)
                tap.delegate = self
                view.addGestureRecognizer(tap)
            }

            if actions.dismiss != nil {
                let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
                pan.maximumNumberOfTouches = 1
                pan.delegate = self
                view.addGestureRecognizer(pan)
            }
            return press
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if gestureRecognizer is UITapGestureRecognizer { return actions.canTap() }
            guard gestureRecognizer is UILongPressGestureRecognizer else { return true }
            guard gestureRecognizer.state == .possible else { return false }
            return actions.canHold(touch.location(in: gestureRecognizer.view))
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            let velocity = pan.velocity(in: pan.view)
            return abs(velocity.y) > abs(velocity.x)
        }

        @objc func handleTap() {
            if actions.canTap() { actions.tap?() }
        }

        @objc fileprivate func handleHold(_ recognizer: PrimaryTouchHold) {
            actions.hold(PhotoGestureEvent(state: recognizer.state, location: recognizer.primaryLocation,
                                           translation: .zero, velocity: recognizer.primaryVelocity))
        }

        @objc func handlePan(_ recognizer: UIPanGestureRecognizer) {
            let translation = recognizer.translation(in: nil)
            actions.dismiss?(PhotoGestureEvent(state: recognizer.state, location: recognizer.location(in: nil),
                                               translation: CGSize(width: translation.x, height: translation.y),
                                               velocity: recognizer.velocity(in: nil)))
        }
    }
}

// Keep UIKit's long-press timing and track only the contact that started it.
private final class PrimaryTouchHold: UILongPressGestureRecognizer {
    private weak var primaryTouch: UITouch?
    private var lastSampleTime: TimeInterval = 0
    private var lastMovementTime: TimeInterval = 0
    private(set) var primaryLocation: CGPoint = .zero
    private(set) var primaryVelocity: CGPoint = .zero

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard primaryTouch == nil, let touch = touches.first else { return }
        primaryTouch = touch
        primaryLocation = touch.location(in: nil)
        primaryVelocity = .zero
        lastSampleTime = touch.timestamp
        lastMovementTime = touch.timestamp
        super.touchesBegan([touch], with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = primaryTouch, touches.contains(touch) else { return }
        for sample in event.coalescedTouches(for: touch) ?? [] { track(sample) }
        track(touch)
        super.touchesMoved([touch], with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = primaryTouch, touches.contains(touch) else { return }
        track(touch)
        super.touchesEnded([touch], with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = primaryTouch, touches.contains(touch) else { return }
        super.touchesCancelled([touch], with: event)
    }

    private func track(_ touch: UITouch) {
        let location = touch.location(in: nil)
        let time = touch.timestamp
        guard time >= lastSampleTime else { return }
        let elapsed = time - lastSampleTime
        if location != primaryLocation, elapsed > 0 {
            if elapsed <= 0.08 {
                let weight = primaryVelocity == .zero ? 1 : min(1, elapsed / 0.025)
                let x = (location.x - primaryLocation.x) / elapsed
                let y = (location.y - primaryLocation.y) / elapsed
                primaryVelocity = CGPoint(x: primaryVelocity.x + (x - primaryVelocity.x) * weight,
                                          y: primaryVelocity.y + (y - primaryVelocity.y) * weight)
            } else {
                primaryVelocity = .zero
            }
            lastMovementTime = time
        } else if time - lastMovementTime > 0.08 {
            primaryVelocity = .zero
        }
        primaryLocation = location
        lastSampleTime = time
    }

    override func reset() {
        super.reset()
        primaryTouch = nil
    }
}
