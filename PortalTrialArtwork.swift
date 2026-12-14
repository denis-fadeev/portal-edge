import CoreText
import SwiftUI

struct TrialPortalHint: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var travel = 0.0

    let origin: CGPoint
    let length: CGFloat
    let rightward: Bool
    let lines: [String]
    let exiting: Bool
    var curvesDown = false
    var usesPink = false
    var dropsThenTurns = false
    var slidesUnderCube = false
    var dragMotion: DragMotion? = nil

    enum DragMotion {
        case towardPortal(displacement: CGFloat)
        case intoCube(CGFloat)
        case alongPullArc(CGFloat)
    }

    var body: some View {
        GeometryReader { geometry in
            TrialPortalCue(travel: displayedTravel(in: geometry.size.width), origin: origin, length: length,
                           rightward: rightward, lines: lines, curvesDown: curvesDown, usesPink: usesPink,
                           dropsThenTurns: dropsThenTurns, slidesUnderCube: slidesUnderCube)
                .opacity(curvesDown && exiting ? 0 : 1)
                .animation(reduceMotion ? nil : departureAnimation, value: exiting)
                .task(id: exiting) {
                    if exiting {
                        let end = exitTravel(in: geometry.size.width)
                        withAnimation(reduceMotion || travel == 0 ? nil : departureAnimation) { travel = end }
                    } else {
                        if travel > 1, !reduceMotion {
                            withTransaction(Transaction(animation: nil)) { travel = 0 }
                            do { try await Task.sleep(for: .milliseconds(240)) } catch { return }
                        }
                        withAnimation(reduceMotion ? nil : expansionAnimation) { travel = 1 }
                    }
                }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func displayedTravel(in width: CGFloat) -> Double {
        let concealed = slidesUnderCube ? TrialPortalCue.concealedTravel : 0
        let revealed = travel < 1 ? concealed + (1 - concealed) * travel : travel
        switch dragMotion {
        case .towardPortal(let displacement)?:
            let distance = pow(displacement, 1.4)
            let advance = TrialPortalCue.travelOffset(forPathDistance: distance, length: length,
                                                      rightward: rightward, dropsThenTurns: dropsThenTurns)
            return min(revealed + advance, max(revealed, exitTravel(in: width)))
        case .intoCube(let progress)?:
            return revealed + (concealed - revealed) * progress
        case .alongPullArc(let progress)?:
            let advance = (TrialPortalCue.pullArcTravelLimit - 1) * pow(progress, 1.65)
            return min(TrialPortalCue.pullArcTravelLimit, revealed + advance)
        case nil:
            return revealed
        }
    }

    private func exitTravel(in width: CGFloat) -> Double {
        if curvesDown { return TrialPortalCue.pullArcTravelLimit }
        return TrialPortalCue.exitTravel(from: origin, in: width, length: length, rightward: rightward,
                                         dropsThenTurns: dropsThenTurns)
    }

    private var expansionAnimation: Animation {
        .spring(response: 0.62, dampingFraction: 0.70)
    }

    private var departureAnimation: Animation {
        rightward ? .easeInOut(duration: 0.42) : .easeIn(duration: 0.20)
    }
}

struct TrialPortalCue: View, Animatable {
    var travel: Double
    var origin: CGPoint
    let length: CGFloat
    let rightward: Bool
    let lines: [String]
    var curvesDown = false
    var usesPink = false
    var dropsThenTurns = false
    var slidesUnderCube = false

    static let concealedTravel: CGFloat = -0.5
    private static let pullArcSweep: CGFloat = 1.02
    // At a quarter turn the receiving cue points down, before the guide starts turning back toward the cube.
    static let pullArcTravelLimit = (.pi / 2) / pullArcSweep

    static var pink: Color {
        // Front ring of the BT.2100 PQ cube, converted to extended linear sRGB.
        if #available(iOS 26, macOS 26, *) {
            return Color(.sRGBLinear, red: 11.68, green: 1.72, blue: 5.57).headroom(11.68)
        }
        return Color(.sRGBLinear, red: 1, green: 0.147, blue: 0.477)
    }

    static var brightWhite: Color {
        if #available(iOS 26, macOS 26, *) {
            return Color(.sRGBLinear, red: 4.5, green: 4.5, blue: 4.5).headroom(4.5)
        }
        return .white
    }

    static func origin(nearCubeAt center: CGPoint, size: CGSize, rightward: Bool, angle: Double = 0,
                       below: Bool = false) -> CGPoint {
        // The cube artwork has a fixed perspective, so each edge has its own anchor.
        let anchor = if below { CGPoint(x: 0.73, y: 0.79) }
            else if rightward { CGPoint(x: 0.79, y: 0.125) } else { CGPoint(x: 0.27, y: 0.18) }
        let offset = CGPoint(x: (anchor.x - 0.5) * size.width, y: (anchor.y - 0.5) * size.height)
            .applying(CGAffineTransform(rotationAngle: angle * .pi / 180))
        return CGPoint(x: center.x + offset.x + (rightward ? 17 : -17),
                       y: center.y + offset.y + (below ? 12 : -12))
    }

    static func exitTravel(from origin: CGPoint, in width: CGFloat, length: CGFloat, rightward: Bool,
                           dropsThenTurns: Bool) -> Double {
        let distance = rightward ? width - origin.x : origin.x
        #if os(iOS)
        let route = CueRoute(origin: origin, direction: rightward ? 1 : -1, length: length,
                             curvesDown: false, dropsThenTurns: dropsThenTurns)
        let labelOverhang = abs(sin(route.tangent(at: length))) * (labelSpacing.clearance + labelLineHeight)
        let tailDistance = route.distance(forHorizontalTravel: max(0, distance) + 16 + labelOverhang)
        return 1 + tailDistance / length
        #else
        return 1 + (max(0, distance) + 16) / length
        #endif
    }

    static func travelOffset(forPathDistance distance: CGFloat, length: CGFloat,
                             rightward: Bool, dropsThenTurns: Bool) -> Double {
        #if os(iOS)
        let route = CueRoute(origin: .zero, direction: rightward ? 1 : -1, length: length,
                             curvesDown: false, dropsThenTurns: dropsThenTurns)
        // Convert points along the guide into the renderer's length units after applying the drag curve.
        return distance / (length * route.advanceRate)
        #else
        return distance / length
        #endif
    }

    static func origin(forPullFromPortalAt center: CGPoint, size: CGSize, angle: Double) -> CGPoint {
        // The middle of the front panel's left edge in the cube artwork.
        let offset = CGPoint(x: -0.31 * size.width, y: 0.04 * size.height)
            .applying(CGAffineTransform(rotationAngle: angle * .pi / 180))
        return CGPoint(x: center.x + offset.x - 10, y: center.y + offset.y)
    }

    var animatableData: AnimatablePair<Double, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(travel, AnimatablePair(origin.x, origin.y)) }
        set {
            travel = newValue.first
            origin = CGPoint(x: newValue.second.first, y: newValue.second.second)
        }
    }

    private var direction: CGFloat { rightward ? 1 : -1 }
    private var end: CGFloat { length * travel }
    #if !os(iOS)
    private var bend: CGFloat { max(0, 1 - max(0, travel - 1) * 1.6) }
    #endif

    private var color: Color { rightward && !usesPink ? Self.brightWhite : Self.pink }

    private static let labelSpacing: (tail: CGFloat, tip: CGFloat, clearance: CGFloat) = {
        #if os(iOS)
        return (9, 20, 16)
        #else
        return (7, 7, 12)
        #endif
    }()

    private var labelLength: CGFloat { length - Self.labelSpacing.tail - Self.labelSpacing.tip }

    var body: some View {
        if #available(iOS 17, macOS 14, *) {
            artwork.allowedDynamicRange(.high)
        } else {
            artwork
        }
    }

    private var artwork: some View {
        Canvas(colorMode: .extendedLinear) { suppliedContext, size in
            var context = suppliedContext
            // Stop the hidden arc inside the cube, before it can wrap around its far edge.
            let concealed = slidesUnderCube ? Self.concealedTravel * length : 0
            let start = max(concealed, end - length)
            guard end > start + 0.5 else { return }

            #if os(iOS)
            // Move the whole guide with the cube. Trim only in the guide's own coordinates.
            context.translateBy(x: origin.x, y: origin.y)
            let route = CueRoute(origin: .zero, direction: direction, length: length,
                                 curvesDown: curvesDown, dropsThenTurns: dropsThenTurns)
            let guideEnd = curvesDown ? Self.pullArcTravelLimit * length : 2 * (size.width + length)
            var arrow = route.path(from: start, through: end, guideEnd: guideEnd)
            let tip = route.point(at: end)
            let theta = route.tangent(at: end)
            #else
            let edge = rightward ? size.width - origin.x : origin.x
            guard start < edge + 12 else { return }
            var arrow = Path()
            arrow.move(to: point(at: start))
            for step in 1...18 {
                arrow.addLine(to: point(at: start + (end - start) * CGFloat(step) / 18))
            }
            let tip = point(at: end)
            let theta = tangent(at: end)
            #endif
            let wingLength = min(10.5, (end - start) * 0.6)
            let base = CGPoint(x: tip.x - direction * wingLength * cos(theta), y: tip.y - direction * wingLength * sin(theta))
            let spread = wingLength * 0.49
            arrow.move(to: CGPoint(x: base.x - sin(theta) * spread, y: base.y + cos(theta) * spread))
            arrow.addLine(to: tip)
            arrow.addLine(to: CGPoint(x: base.x + sin(theta) * spread, y: base.y - cos(theta) * spread))
            let labels = lines.map { Self.labels[$0] ?? Self.shape($0) }
            #if os(iOS)
            let longestLabel = labels.map(\.width).max() ?? 0
            let strokeWidth = Self.labelStemWidth * labelScale(for: longestLabel) * 1.10
            #else
            let strokeWidth: CGFloat = 3
            #endif
            context.stroke(arrow, with: .color(color),
                           style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round))

            for (index, label) in labels.enumerated() {
                let clearance = Self.labelSpacing.clearance + Self.labelLineHeight * CGFloat(labels.count - index - 1)
                let labelCenter = end - Self.labelSpacing.tip - labelLength / 2
                #if os(iOS)
                draw(label, advanceRate: route.curvedLabelRate(clearance: clearance), in: context) { offset in
                    let distance = route.labelDistance(from: labelCenter, offset: offset, clearance: clearance)
                    guard distance >= concealed else { return nil }
                    return route.labelPose(at: distance, clearance: clearance)
                }
                #else
                draw(label, advanceRate: 1, in: context) { offset in
                    let distance = labelCenter + offset
                    guard distance >= 0 else { return nil }
                    return labelPose(at: distance, clearance: clearance)
                }
                #endif
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    #if os(iOS)
    private struct CueRoute {
        let direction: CGFloat
        let length: CGFloat
        let initialHeading: CGFloat
        let terminalHeading: CGFloat
        let headingRate: CGFloat
        let signedRadius: CGFloat
        let center: CGPoint
        let tangentStart: CGFloat?

        init(origin: CGPoint, direction: CGFloat, length: CGFloat, curvesDown: Bool, dropsThenTurns: Bool) {
            self.direction = direction
            self.length = length
            let turn: CGFloat = dropsThenTurns ? 1.10 : curvesDown ? TrialPortalCue.pullArcSweep : 0.71
            initialHeading = dropsThenTurns ? turn : curvesDown ? 0 : -turn
            let sweep = dropsThenTurns ? -turn : turn
            terminalHeading = initialHeading + sweep
            headingRate = sweep / length
            tangentStart = curvesDown ? nil : length
            signedRadius = length / (sin(terminalHeading) - sin(initialHeading))
            center = CGPoint(x: origin.x - direction * signedRadius * sin(initialHeading),
                             y: origin.y + signedRadius * cos(initialHeading))
        }

        var advanceRate: CGFloat { abs(signedRadius * headingRate) }

        private func heading(at distance: CGFloat) -> CGFloat {
            let arcDistance = tangentStart.map { min($0, distance) } ?? distance
            return initialHeading + headingRate * arcDistance
        }

        func point(at distance: CGFloat) -> CGPoint {
            let angle = heading(at: distance)
            let straightAdvance = tangentStart.map { max(0, distance - $0) * advanceRate } ?? 0
            return CGPoint(x: center.x + direction * (signedRadius * sin(angle) + straightAdvance * cos(angle)),
                           y: center.y - signedRadius * cos(angle) + straightAdvance * sin(angle))
        }

        func tangent(at distance: CGFloat) -> CGFloat {
            direction * heading(at: distance)
        }

        func path(from start: CGFloat, through end: CGFloat, guideEnd: CGFloat) -> Path {
            let routeStart = -length
            let routeEnd = max(guideEnd, end)
            let arcEnd = tangentStart ?? routeEnd
            var route = Path()
            let arcOrigin = point(at: routeStart)
            route.move(to: arcOrigin)
            let polarAngle = atan2(arcOrigin.y - center.y, arcOrigin.x - center.x)
            route.addRelativeArc(center: center, radius: abs(signedRadius), startAngle: .radians(polarAngle),
                                 delta: .radians(direction * headingRate * (arcEnd - routeStart)))
            if routeEnd > arcEnd { route.addLine(to: point(at: routeEnd)) }

            // The arrow is a moving window on this route. Every section has the same distance scale.
            let span = routeEnd - routeStart
            return route.trimmedPath(from: (start - routeStart) / span, to: (end - routeStart) / span)
        }

        func distance(forHorizontalTravel horizontal: CGFloat) -> CGFloat {
            if horizontal <= length {
                let projection = sin(initialHeading) + horizontal / signedRadius
                return (asin(min(1, max(-1, projection))) - initialHeading) / headingRate
            }
            return length + (horizontal - length) / (advanceRate * cos(terminalHeading))
        }

        func curvedLabelRate(clearance: CGFloat) -> CGFloat {
            abs((signedRadius + clearance) * headingRate)
        }

        func labelDistance(from distance: CGFloat, offset: CGFloat, clearance: CGFloat) -> CGFloat {
            let curvedRate = curvedLabelRate(clearance: clearance)
            guard let tangentStart else { return distance + offset / curvedRate }
            let join = tangentStart * curvedRate
            let curvedDistance = min(tangentStart, distance)
            let advance = curvedDistance * curvedRate + (distance - curvedDistance) * advanceRate + offset
            return advance <= join ? advance / curvedRate : tangentStart + (advance - join) / advanceRate
        }

        func labelPose(at distance: CGFloat, clearance: CGFloat) -> (center: CGPoint, angle: CGFloat) {
            let center = point(at: distance)
            let angle = tangent(at: distance)
            return (CGPoint(x: center.x + sin(angle) * clearance, y: center.y - cos(angle) * clearance), angle)
        }
    }
    #else
    private func point(at distance: CGFloat) -> CGPoint {
        let progress = distance / length
        if dropsThenTurns {
            let curve = (1 - exp(-4 * progress)) * length * bend
            return CGPoint(x: origin.x + direction * (distance - 0.12 * curve),
                           y: origin.y + 0.27 * curve)
        }
        let verticalOffset: CGFloat = if curvesDown {
            // Begin horizontally, then turn down as the point travels away from the portal.
            0.25 * length * bend * progress * progress
        } else {
            -0.19 * length * bend * (1 - exp(-2 * progress))
        }
        return CGPoint(x: origin.x + direction * distance,
                       y: origin.y + verticalOffset)
    }

    // Always return the tangent in reading order, including on the left-pointing cue.
    private func tangent(at distance: CGFloat) -> CGFloat {
        let progress = distance / length
        if dropsThenTurns {
            let curvature = bend * exp(-4 * progress)
            return atan2(direction * 1.08 * curvature, 1 - 0.48 * curvature)
        }
        let slope = curvesDown ? 0.5 * bend * progress : -0.38 * bend * exp(-2 * progress)
        return atan2(direction * slope, 1)
    }

    private func labelPose(at distance: CGFloat, clearance: CGFloat) -> (center: CGPoint, angle: CGFloat) {
        if dropsThenTurns {
            // Keep the glyphs spaced horizontally while the arrow turns below their baseline.
            let curve = exp(-1.7 * distance / length)
            let verticalOffset = (0.14 + 0.135 * (1 - curve)) * length * bend
            let center = CGPoint(x: origin.x + direction * distance, y: origin.y + verticalOffset - clearance)
            return (center, atan2(direction * 0.2295 * bend * curve, 1))
        }
        let center = point(at: distance)
        let angle = tangent(at: distance)
        return (CGPoint(x: center.x + sin(angle) * clearance, y: center.y - cos(angle) * clearance), angle)
    }

    #endif

    private struct Glyph {
        let center: CGFloat
        let outline: Path
    }

    private struct Label {
        let width: CGFloat
        let glyphs: [Glyph]
    }

    private static let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, 15, nil)
        ?? CTFontCreateWithName("HelveticaNeue-Medium" as CFString, 15, nil)

    #if os(iOS)
    static let labelSizeScale: CGFloat = 1.07
    static let labelLineHeightRatio: CGFloat = 0.90
    private static let labelLineHeight = CTFontGetSize(font) * labelSizeScale * labelLineHeightRatio

    private static let labelStemWidth: CGFloat = {
        // The lowercase l is a straight stem in the system font used for the labels.
        var character: UniChar = 0x006C
        var glyph: CGGlyph = 0
        guard CTFontGetGlyphsForCharacters(font, &character, &glyph, 1),
              let outline = CTFontCreatePathForGlyph(font, glyph, nil) else { return 2 }
        return outline.boundingBoxOfPath.width
    }()
    #else
    private static let labelSizeScale: CGFloat = 1
    private static let labelLineHeight: CGFloat = 16
    #endif

    private static let labels = [
        String(localized: "Hold and drag"), String(localized: "me to portal"),
        String(localized: "Hold and drag me"), String(localized: "to open Mac Portal"),
        String(localized: "to open iPhone Portal"),
        String(localized: "Drag me back to portal"), String(localized: "Drag me to iPhone"),
        String(localized: "Pull me to open"), String(localized: "Pull me from another iPhone")
    ].reduce(into: [String: Label]()) { cache, copy in
        cache[copy] = shape(copy)
    }

    private static func shape(_ copy: String) -> Label {
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let attributes: [NSAttributedString.Key: Any] = [fontKey: font]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: copy, attributes: attributes))
        let baseline = (CTFontGetAscent(font) - CTFontGetDescent(font)) / 2
        var shaped: [Glyph] = []

        for run in (CTLineGetGlyphRuns(line) as? [CTRun]) ?? [] {
            let count = CTRunGetGlyphCount(run)
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            var advances = [CGSize](repeating: .zero, count: count)
            let fullRun = CFRange(location: 0, length: 0)
            CTRunGetGlyphs(run, fullRun, &glyphs)
            CTRunGetPositions(run, fullRun, &positions)
            CTRunGetAdvances(run, fullRun, &advances)
            let attributes = CTRunGetAttributes(run) as NSDictionary
            let runFont = (attributes[kCTFontAttributeName] ?? font) as! CTFont

            for index in glyphs.indices {
                let halfAdvance = advances[index].width / 2
                var flip = CGAffineTransform(translationX: -halfAdvance,
                                             y: baseline - positions[index].y).scaledBy(x: 1, y: -1)
                guard let glyph = CTFontCreatePathForGlyph(runFont, glyphs[index], &flip) else { continue }
                shaped.append(Glyph(center: positions[index].x + halfAdvance, outline: Path(glyph)))
            }
        }
        return Label(width: CTLineGetTypographicBounds(line, nil, nil, nil), glyphs: shaped)
    }

    private func labelScale(for width: CGFloat) -> CGFloat {
        width > 0 ? min(1, labelLength / width) : 1
    }

    private func draw(_ label: Label, advanceRate: CGFloat, in context: GraphicsContext,
                      poseForOffset: (CGFloat) -> (center: CGPoint, angle: CGFloat)?) {
        guard label.width > 0, advanceRate > 0 else { return }
        let heightScale = labelScale(for: label.width) * Self.labelSizeScale
        let widthScale = min(heightScale, min(labelLength, labelLength * advanceRate) / label.width)
        for glyph in label.glyphs {
            let offset = direction * (glyph.center - label.width / 2) * widthScale
            guard let pose = poseForOffset(offset) else { continue }
            var context = context
            context.translateBy(x: pose.center.x, y: pose.center.y)
            context.rotate(by: .radians(pose.angle))
            context.scaleBy(x: widthScale, y: heightScale)
            context.fill(glyph.outline, with: .color(color))
        }
    }
}
