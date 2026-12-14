import CoreGraphics
#if os(macOS)
import AppKit
#else
import UIKit
#endif

enum PortalStatusGlyph {
    private static let source: CGImage? = {
        #if os(macOS)
        NSImage(named: "PortalGlyph")?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #else
        UIImage(named: "PortalGlyph")?.cgImage
        #endif
    }()

    enum Mode {
        case closed, idle, searching, ready

        init(_ status: PortalLink.Status, searchesWhenOffline: Bool) {
            switch status {
            case .unpaired: self = .closed
            case .pairing: self = .searching
            case .disconnected: self = searchesWhenOffline ? .searching : .idle
            case .connected: self = .ready
            }
        }
    }

    enum Frame: Equatable {
        case closed, idle, orbit(CGFloat), arriving(phase: CGFloat, progress: CGFloat), ready
        case connections(mac: Bool, phone: Bool)
    }

    private static let turnOvershoot: CGFloat = 0.064

    struct Motion {
        private static let playbackRate = 1.5
        private static let orbitPeriod: TimeInterval = 1.48 / playbackRate
        private static let brakingDuration: TimeInterval = 0.14 / playbackRate
        private static let bounceDuration: TimeInterval = 0.45 / playbackRate

        private struct Landing {
            let start: TimeInterval
            let phase: CGFloat
            let dock: CGFloat
            let cruise: TimeInterval
            let brake: TimeInterval

            var travel: TimeInterval { cruise + brake }
            var end: TimeInterval { start + travel + Motion.bounceDuration }
        }

        private var mode: Mode = .closed
        private var orbitStart: TimeInterval = 0
        private var orbitPhase: CGFloat = 0
        private var landing: Landing?

        var animationEnd: TimeInterval? { landing?.end }

        mutating func update(_ next: Mode, at now: TimeInterval, reduceMotion: Bool) {
            guard next != mode else { return }
            let previous = frame(at: now, reduceMotion: reduceMotion)
            landing = nil

            if next == .searching {
                orbitStart = now
                switch previous {
                case .orbit(let phase): orbitPhase = phase
                case .arriving(let phase, let progress):
                    orbitPhase = phase + PortalStatusGlyph.turnOvershoot * (1 - PortalStatusGlyph.eased(progress))
                default: orbitPhase = 0
                }
            } else if next == .ready, !reduceMotion, case .orbit(let phase) = previous {
                let dock = ceil(phase * 2) / 2
                let overshoot = dock + PortalStatusGlyph.turnOvershoot
                let travelAtFullSpeed = Double(overshoot - phase) * Self.orbitPeriod
                let brake = min(Self.brakingDuration, travelAtFullSpeed * 2)
                landing = Landing(start: now, phase: phase, dock: dock,
                                  cruise: travelAtFullSpeed - brake / 2, brake: brake)
            }
            mode = next
        }

        func isAnimating(at now: TimeInterval) -> Bool {
            mode == .searching || (animationEnd ?? 0) > now
        }

        func frame(at now: TimeInterval, reduceMotion: Bool = false) -> Frame {
            switch mode {
            case .closed: return .closed
            case .idle: return .idle
            case .searching:
                let phase = orbitPhase + CGFloat(max(0, now - orbitStart) / Self.orbitPeriod)
                return .orbit(reduceMotion ? 0 : phase.truncatingRemainder(dividingBy: 1))
            case .ready:
                guard !reduceMotion, let landing, now < landing.end else { return .ready }
                let elapsed = max(0, now - landing.start)
                if elapsed < landing.cruise {
                    return .orbit(landing.phase + CGFloat(elapsed / Self.orbitPeriod))
                }
                if elapsed < landing.travel {
                    let t = (elapsed - landing.cruise) / landing.brake
                    let distance = (landing.cruise + landing.brake * (t - t * t / 2)) / Self.orbitPeriod
                    return .orbit(landing.phase + CGFloat(distance))
                }
                let progress = CGFloat((elapsed - landing.travel) / Self.bounceDuration)
                return .arriving(phase: landing.dock, progress: progress)
            }
        }
    }

    private struct Arc {
        var halfHeight: CGFloat
        var tipX: CGFloat
        var outerControlX: CGFloat
        var innerControlX: CGFloat

        static let inner = Arc(halfHeight: 8.9, tipX: 6.9, outerControlX: 3.8, innerControlX: 5.55)
        static let outer = Arc(halfHeight: 5.9, tipX: 4, outerControlX: 1.15, innerControlX: 2.6)

        static func revealed(by progress: CGFloat) -> Arc {
            Arc(halfHeight: inner.halfHeight + (outer.halfHeight - inner.halfHeight) * progress,
                tipX: inner.tipX + (outer.tipX - inner.tipX) * progress,
                outerControlX: inner.outerControlX + (outer.outerControlX - inner.outerControlX) * progress,
                innerControlX: inner.innerControlX + (outer.innerControlX - inner.innerControlX) * progress)
        }

        func point(at t: CGFloat, outerEdge: Bool, spread: CGFloat) -> CGPoint {
            let controlX = outerEdge ? outerControlX : innerControlX
            return CGPoint(x: tipX + 3 * t * (1 - t) * (controlX - tipX) - 15.15 - spread,
                           y: (2 * t - 1) * halfHeight)
        }
    }

    private static let tilt = CGAffineTransform(rotationAngle: .pi / 12).concatenating(
        CGAffineTransform(translationX: 14, y: 14)
    )
    private static let opposite = CGAffineTransform(scaleX: -1, y: -1).concatenating(tilt)
    private static let parkedInner = parkedPath(for: .inner)
    private static let parkedOuter = parkedPath(for: .outer)
    private static let track = OrbitTrack()
    private static let artworkScale: CGFloat = 25.0 / 45.0
    private static let artworkX: CGFloat = 14 - 31.85 * artworkScale

    private struct OrbitTrack {
        private static let clearance: CGFloat = 1.40

        private struct Sample {
            let point: CGPoint
            let normal: CGPoint
            let distance: CGFloat
        }

        private let samples: [Sample]
        private let length: CGFloat
        private let leftDock: CGFloat

        init() {
            // The status Portal.svg silhouette in its original units. Bridge the slit
            // at the upper-left shoulder so the orbit follows the outside of the swirl.
            let top = CGPoint(x: 35.5, y: 0)
            let segments: [(CGPoint, CGPoint, CGPoint)] = [
                (.init(x: 41.2, y: 0), .init(x: 44.6, y: 4.6), .init(x: 45.9, y: 13.8)),
                (.init(x: 45.9, y: 14.4), .init(x: 46, y: 15.5), .init(x: 46.1, y: 17.1)),
                (.init(x: 46.1, y: 25.9), .init(x: 43.1, y: 33.8), .init(x: 37.1, y: 40.8)),
                (.init(x: 34.3, y: 43.6), .init(x: 31.5, y: 45), .init(x: 28.7, y: 45)),
                (.init(x: 24.4, y: 45), .init(x: 21.1, y: 41.8), .init(x: 18.7, y: 35.3)),
                (.init(x: 18, y: 33.1), .init(x: 17.6, y: 30.6), .init(x: 17.6, y: 27.8)),
                (.init(x: 17.6, y: 19.9), .init(x: 19.9, y: 11.4), .init(x: 25.2, y: 4.4)),
                (.init(x: 27, y: 2.02), .init(x: 31.3, y: 0), top)
            ]

            var result: [Sample] = []
            var start = top
            var distance: CGFloat = 0
            for (control1, control2, end) in segments {
                for index in 1...36 {
                    let t = CGFloat(index) / 36
                    let u = 1 - t
                    let weights = (u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t)
                    let x = weights.0 * start.x + weights.1 * control1.x + weights.2 * control2.x + weights.3 * end.x
                    let y = weights.0 * start.y + weights.1 * control1.y + weights.2 * control2.y + weights.3 * end.y
                    let dx = u * u * (control1.x - start.x) + 2 * u * t * (control2.x - control1.x) + t * t * (end.x - control2.x)
                    let dy = u * u * (control1.y - start.y) + 2 * u * t * (control2.y - control1.y) + t * t * (end.y - control2.y)
                    let tangentLength = hypot(dx, dy)
                    let normal = CGPoint(x: dy / tangentLength, y: -dx / tangentLength)
                    let point = CGPoint(x: artworkX + x * artworkScale + Self.clearance * normal.x,
                                        y: 1.5 + y * artworkScale + Self.clearance * normal.y)
                    if let previous = result.last {
                        distance += hypot(point.x - previous.point.x, point.y - previous.point.y)
                    }
                    result.append(Sample(point: point, normal: normal, distance: distance))
                }
                start = end
            }

            let first = result[0]
            let last = result[result.count - 1]
            length = distance + hypot(first.point.x - last.point.x, first.point.y - last.point.y)
            result.append(Sample(point: first.point, normal: first.normal, distance: length))
            samples = result
            let dock = Arc.inner.point(at: 0.5, outerEdge: false, spread: 0).applying(tilt)
            leftDock = result.min { lhs, rhs in
                hypot(lhs.point.x - dock.x, lhs.point.y - dock.y) < hypot(rhs.point.x - dock.x, rhs.point.y - dock.y)
            }!.distance
        }

        func arc(phase: CGFloat) -> (CGFloat, Bool) -> CGPoint {
            let center = sample(at: leftDock + phase * length)
            let cap = pow(abs(center.normal.y), 3)
            return { t, outerEdge in
                let along = 2 * t - 1
                let sample = sample(at: center.distance + along * (8.7 + 2.1 * cap))
                // The track already marks the inner edge. Taper entirely outward so
                // changing thickness never eats into the gap around the portal.
                let width = outerEdge ? 4.12 * t * (1 - t) : 0
                return CGPoint(x: sample.point.x + width * sample.normal.x,
                               y: sample.point.y + width * sample.normal.y)
            }
        }

        private func sample(at target: CGFloat) -> Sample {
            let target = target.truncatingRemainder(dividingBy: length)
            let distance = target < 0 ? target + length : target
            var low = 0
            var high = samples.count - 1
            while high - low > 1 {
                let middle = (low + high) / 2
                if samples[middle].distance <= distance {
                    low = middle
                } else {
                    high = middle
                }
            }

            let a = samples[low]
            let b = samples[high]
            let f = (distance - a.distance) / (b.distance - a.distance)
            return Sample(point: CGPoint(x: a.point.x + (b.point.x - a.point.x) * f,
                                         y: a.point.y + (b.point.y - a.point.y) * f),
                          normal: CGPoint(x: a.normal.x + (b.normal.x - a.normal.x) * f,
                                          y: a.normal.y + (b.normal.y - a.normal.y) * f),
                          distance: distance)
        }
    }

    private static func arcPath(point: (CGFloat, Bool) -> CGPoint) -> CGPath {
        let path = CGMutablePath()
        let steps = 28
        path.move(to: point(0, true))
        for index in 1...steps { path.addLine(to: point(CGFloat(index) / CGFloat(steps), true)) }
        for index in (0..<steps).reversed() { path.addLine(to: point(CGFloat(index) / CGFloat(steps), false)) }
        path.closeSubpath()
        return path
    }

    private static func rotationAroundCenter(_ angle: CGFloat) -> CGAffineTransform {
        CGAffineTransform(translationX: 14, y: 14)
            .rotated(by: angle)
            .translatedBy(x: -14, y: -14)
    }

    private static func parkedPath(for arc: Arc, spread: CGFloat = 0, rotation: CGFloat = 0) -> CGPath {
        let side = arcPath { arc.point(at: $0, outerEdge: $1, spread: spread) }
        let pair = CGMutablePath()
        let turn = rotationAroundCenter(rotation)
        pair.addPath(side, transform: tilt.concatenating(turn))
        pair.addPath(side, transform: opposite.concatenating(turn))
        return pair
    }

    private static func orbitPath(phase: CGFloat, alignment: CGFloat = 0, spread: CGFloat = 0,
                                  rotation: CGFloat = 0) -> CGPath {
        let pair = CGMutablePath()
        let turn = rotationAroundCenter(rotation)
        for offset: CGFloat in [0, 0.5] {
            let position = (phase + offset).truncatingRemainder(dividingBy: 1)
            let parkedSide = ((0.25..<0.75).contains(position) ? opposite : tilt).concatenating(turn)
            let movingPoint = track.arc(phase: position)
            pair.addPath(arcPath { t, outerEdge in
                let moving = movingPoint(t, outerEdge)
                guard alignment > 0 else { return moving }
                let parked = Arc.inner.point(at: 1 - t, outerEdge: outerEdge, spread: spread).applying(parkedSide)
                return CGPoint(x: moving.x + (parked.x - moving.x) * alignment,
                               y: moving.y + (parked.y - moving.y) * alignment)
            })
        }
        return pair
    }

    private static func eased(_ fraction: CGFloat) -> CGFloat {
        let t = min(1, max(0, fraction))
        return t * t * (3 - 2 * t)
    }

    private static func bounce(_ progress: CGFloat, peak: CGFloat) -> CGFloat {
        if progress < peak { return eased(progress / peak) }
        return 1 - eased((progress - peak) / (1 - peak))
    }

    static func draw(_ frame: Frame, in context: CGContext, size: CGSize, verticalPadding: CGFloat = 0) {
        let scale = min(size.width, size.height - 2 * verticalPadding) / 28
        context.saveGState()
        context.translateBy(x: (size.width - 28 * scale) / 2, y: (size.height - 28 * scale) / 2)
        context.scaleBy(x: scale, y: scale)
        context.setStrokeColor(gray: 0, alpha: 1)
        context.setLineCap(.round)
        context.beginTransparencyLayer(auxiliaryInfo: nil)

        if let source {
            // Fit the artwork inside its 65-unit viewBox, leaving the original outline intact.
            let size = 65 * artworkScale
            let y = 1.5 - 10 * artworkScale
            context.saveGState()
            context.translateBy(x: artworkX, y: y + size)
            context.scaleBy(x: 1, y: -1)
            context.draw(source, in: CGRect(x: 0, y: 0, width: size, height: size))
            context.restoreGState()
        }

        switch frame {
        case .closed:
            let slash = [CGPoint(x: 4.8, y: 4.6), CGPoint(x: 23.2, y: 23.4)]
            context.setBlendMode(.clear)
            context.setLineWidth(4.6)
            context.strokeLineSegments(between: slash)
            context.setBlendMode(.normal)
            context.setLineWidth(1.7)
            context.strokeLineSegments(between: slash)
        case .orbit(let phase):
            context.setFillColor(gray: 0, alpha: 1)
            context.addPath(orbitPath(phase: phase))
            context.fillPath()
        case .arriving(let phase, let progress):
            let alignment = eased(progress / 0.20)
            let remainingTurn = turnOvershoot * (1 - eased(progress))
            let rotation = remainingTurn * 2 * .pi
            let innerSpread = 1.9 * bounce(progress, peak: 0.39)
            let outerReveal = eased((progress - 0.20) / 0.33)
            context.setFillColor(gray: 0, alpha: 1)
            if outerReveal > 0 {
                let outward = max(0, (progress - 0.20) / 0.80)
                let spread = innerSpread * (1 - outerReveal) + 2.85 * bounce(outward, peak: 0.46)
                context.addPath(parkedPath(for: .revealed(by: outerReveal), spread: spread, rotation: rotation))
            }
            if alignment == 1 {
                context.addPath(parkedPath(for: .inner, spread: innerSpread, rotation: rotation))
            } else {
                context.addPath(orbitPath(phase: phase + remainingTurn, alignment: alignment,
                                          spread: innerSpread, rotation: rotation))
            }
            context.fillPath()
        case .ready:
            context.setFillColor(gray: 0, alpha: 1)
            context.addPath(parkedOuter)
            context.addPath(parkedInner)
            context.fillPath()
        case .connections(let mac, let phone):
            context.setFillColor(gray: 0, alpha: 1)
            for (transform, connected) in [(tilt, mac), (opposite, phone)] where connected {
                for arc in [Arc.inner, Arc.outer] {
                    context.addPath(arcPath {
                        arc.point(at: $0, outerEdge: $1, spread: 0).applying(transform)
                    })
                }
            }
            context.fillPath()
        case .idle:
            break
        }
        context.endTransparencyLayer()
        context.restoreGState()
    }
}
