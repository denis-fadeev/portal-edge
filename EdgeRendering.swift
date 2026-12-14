import MetalKit

enum PortalDirection: Float {
    case entrance = 0
    case exit = 1
}

struct EffectFrame: Equatable {
    static let fileEmberDuration: Float = 7.7
    var geometry: SIMD4<Float> = .zero // Width, height, center from the top, intensity.
    var motion: SIMD4<Float> = .zero   // Elapsed time, opening, motion enabled, mirrored.
    var approach: Float = 0
    var pulsePhase: Float = 0
    var pulsePull: Float = 0
    var exitAmount: Float = PortalDirection.entrance.rawValue
    var gradient: SIMD4<Float> = .zero // Arrival progress, retreat, elapsed time, transfer breath.
    var confirmation = PortalConfirmation.Sample()
    var bottom: Float = 0
    var lightHeadroom: Float = 0 // Zero keeps the existing sRGB output path.
    var headerLightFraction: Float = 0
    var lightAboveHeader: Float = 0
    var burnBreathPhase: Float = 0
    var burnBurst: SIMD4<Float> = .zero // Drop x, drop y or ember footer inset, elapsed time, burn mode.
    var burnShape = SIMD3<Float>(1, 1, 0) // Height, brightness, cooling.

    var hasClipboardSparks: Bool { bottom > 0.5 && burnBurst.w == 1 && burnBurst.z < 0.90 }
}

struct BurnPromptFrame {
    var pose: SIMD4<Float>
    var geometry: SIMD4<Float>
    var viewport: SIMD2<Float>
}

struct PortalConfirmation {
    struct Sample: Equatable {
        var tint: Float = 0
        var expansion: Float = 0
        var streamTime: Float = -1
        var visibility: Float = 1

        func intensity(from baseline: Float) -> Float {
            (baseline + (1 - baseline) * tint) * visibility
        }
    }

    private static let swellDuration: TimeInterval = 0.20
    private static let minimumSendingDuration: TimeInterval = 0.20
    let startedAt: TimeInterval
    var holdUntil: TimeInterval? = nil
    var closeDuration: TimeInterval = 0.40
    var isGreenReceipt = false
    private var closesAt: TimeInterval { max(startedAt + Self.swellDuration, holdUntil ?? startedAt) }
    var endsAt: TimeInterval { closesAt + closeDuration }

    static func afterSending(since startedAt: TimeInterval, acknowledgedAt: TimeInterval) -> Self {
        Self(startedAt: max(acknowledgedAt, startedAt + minimumSendingDuration))
    }

    static func greenReceipt(startedAt: TimeInterval, holdUntil: TimeInterval? = nil) -> Self {
        Self(startedAt: startedAt, holdUntil: holdUntil, closeDuration: 1.4, isGreenReceipt: true)
    }

    static func sample(at time: TimeInterval, transferringSince transferStart: TimeInterval?,
                       confirmation: Self?, animate: Bool) -> Sample {
        let stream = (transferStart ?? confirmation?.startedAt).map { Float(max(0, time - $0)) } ?? -1
        guard let confirmation else { return Sample(streamTime: stream) }
        let elapsed = time - confirmation.startedAt
        let swell = ease(elapsed / Self.swellDuration)
        let closeProgress = (time - confirmation.closesAt) / confirmation.closeDuration
        let closing = ease(closeProgress)
        // At the crest, the green receipt reaches 32% farther into the screen.
        let peakExpansion: Float = confirmation.isGreenReceipt ? 1.27 : 0.72
        let contraction: Float = confirmation.isGreenReceipt ? peakExpansion + 0.58 : 1.30
        let expansion: Float = animate ? peakExpansion * swell - contraction * closing : 0
        return Sample(tint: swell, expansion: expansion, streamTime: stream, visibility: 1 - closing)
    }

    private static func ease(_ progress: TimeInterval) -> Float {
        let t = Float(min(1, max(0, progress)))
        return t * t * (3 - 2 * t)
    }
}

enum PortalAppearance {
    static let approachStart: Float = 0.06
    static let dropZoneStart = 0.75

    static func approach(at pull: Float) -> Float {
        max(0, (pull - approachStart) / (1 - approachStart))
    }

    static func isInDropZone(at pull: Double) -> Bool {
        pull >= dropZoneStart
    }

    static func intensity(at approach: Float) -> Float {
        pow(1 - pow(1 - approach, 2.4), 1.1)
    }
}

struct PortalGradient {
    private var startedAt: TimeInterval?
    private var peakPull = 0.0
    private var retreat: PortalPull
    private(set) var isInDropZone = false

    init(at time: TimeInterval) {
        retreat = PortalPull(at: time)
    }

    mutating func update(pull: Double, at time: TimeInterval) {
        let inside = PortalAppearance.isInDropZone(at: pull)
        if inside, !isInDropZone {
            if startedAt == nil || peakPull - retreat.value(at: time) <= Double(PortalAppearance.approachStart) {
                startedAt = time
                peakPull = pull
                retreat = PortalPull(at: time)
            }
        }
        isInDropZone = inside
        guard startedAt != nil else { return }
        peakPull = max(peakPull, pull)
        retreat.retarget(to: peakPull - pull, at: time)
    }

    func frame(at time: TimeInterval, steady: Bool = false) -> SIMD4<Float> {
        // Start with the blue-white rim already settled, without a prism arrival or retreat.
        if steady { return SIMD4(1, 0, 1.02, 0) }
        guard let startedAt else { return .zero }
        let elapsed = Float(max(0, time - startedAt))
        return SIMD4(min(1, elapsed / 0.66), Float(retreat.value(at: time)), elapsed, 0)
    }
}

enum PortalPulse {
    static let period: TimeInterval = 6.3
    static let previewHold = period + 1.15
    private static let transferPeriod: Float = 0.90

    static func phase(at time: TimeInterval) -> Float {
        return Float(time.truncatingRemainder(dividingBy: period) * (2 * Double.pi / period))
    }

    static func transferBreath(for receipt: PortalConfirmation.Sample, animate: Bool) -> Float {
        guard animate, receipt.streamTime >= 0 else { return 0 }
        let attack = min(1, receipt.streamTime / 0.12)
        let gain = attack * attack * (3 - 2 * attack)
        let phase = receipt.streamTime.truncatingRemainder(dividingBy: transferPeriod) * (2 * .pi / transferPeriod)
        let wave = sin(phase) * gain
        // Continue from the current phase, then pull the green confirmation toward its own crest.
        return (wave + (1 - wave) * receipt.tint) * receipt.visibility
    }
}

struct PortalPull {
    private var sampledAt: TimeInterval
    private var position = 0.0
    private var velocity = 0.0
    private var target: Double

    init(at time: TimeInterval, target: Double = 0) {
        sampledAt = time
        self.target = target
    }

    mutating func retarget(to target: Double, at time: TimeInterval) {
        guard self.target != target else { return }
        (position, velocity) = sample(at: time)
        sampledAt = time
        self.target = target
    }

    func value(at time: TimeInterval) -> Double {
        min(1, max(0, sample(at: time).position))
    }

    private func sample(at time: TimeInterval) -> (position: Double, velocity: Double) {
        // Critical damping preserves position and velocity between input events.
        let response = 7.4
        let elapsed = max(0, time - sampledAt)
        let displacement = position - target
        let drift = velocity + response * displacement
        let decay = exp(-response * elapsed)
        return (
            target + (displacement + drift * elapsed) * decay,
            (velocity - response * drift * elapsed) * decay
        )
    }
}

enum PortalParticleFlight {
    static let transferLifetime: ClosedRange<Float> = 0.18...0.26
    static let nearPhoneField: ClosedRange<Float> = -0.08...0.14
    static let farPhoneField: ClosedRange<Float> = 0.14...0.79
    static let aperture: ClosedRange<Float> = 0.956...1.016
}

private struct ParticleGlyph {
    var geometry: SIMD4<Float> // Center in points, half-width, half-height.
    var optics: SIMD4<Float>   // Direction, opacity, softness or packed tint, particle kind.
}

private struct ParticleField {
    private let streakCount = 23
    private let reflectionCount = 8
    private let edgeStreakCount = 4
    private let transferStreakCount = 72
    private let extraPhoneStreakCount = 12
    private let clipboardSparkCount = 76
    private let fileSparkCount = 112

    func glyphs(for frame: EffectFrame) -> [ParticleGlyph] {
        let time = frame.motion.z > 0 ? frame.motion.x : 1.7
        let bottom = frame.bottom > 0.5
        // The outgoing stream uses the same point-scale as the iPhone side portal.
        let width = bottom ? frame.geometry.y : frame.geometry.x
        let originX = bottom ? frame.geometry.x - width : 0
        let height = frame.geometry.y
        let opening = frame.motion.y
        let intensity = frame.geometry.w
        let fireHeight = frame.burnShape.x
        let phone = frame.motion.w > 0.5
        let outgoing = bottom || frame.exitAmount == PortalDirection.exit.rawValue
        let centralCount = streakCount + reflectionCount
        let regularCount = centralCount + edgeStreakCount
        let streamTime = frame.confirmation.streamTime
        let streaming = frame.motion.z > 0 && streamTime >= 0
        let streamGain = ramp(0, 0.055, streamTime)
        let activeLaneCount = regularCount + (streaming ? transferStreakCount : 0)
        let extraStreakCount = phone ? extraPhoneStreakCount : 0
        let laneCount = bottom && frame.motion.z == 0 ? 0 : activeLaneCount + extraStreakCount
        var glyphs: [ParticleGlyph] = []
        let burstCount = frame.hasClipboardSparks ? clipboardSparkCount : 0
        glyphs.reserveCapacity(laneCount + burstCount)

        for slot in 0 ..< laneCount {
            let extraIndex = slot - activeLaneCount
            let extraStreak = extraIndex >= 0
            // Reserve the same IDs for the extra streaks whether or not a transfer is playing.
            let lane = extraStreak ? regularCount + transferStreakCount + extraIndex : slot
            let reflection = (streakCount..<centralCount).contains(lane)
            if bottom && reflection { continue }
            if phone && reflection && (lane - streakCount).isMultiple(of: 4) { continue }
            let transferStreak = slot >= regularCount && !extraStreak
            let edgeIndex = lane - centralCount
            let edgeStreak = edgeIndex >= 0 && !transferStreak && !extraStreak
            let threshold = mix(edgeStreak ? 0.48 : 0.03, 0.85, random(lane * 113 + 903))
            let presence = ramp(threshold, threshold + 0.11, intensity)
            guard presence > 0 else { continue }

            let start: Float
            if transferStreak {
                start = random(lane * 181 + 29) * 0.12 - 0.065
            } else if edgeStreak {
                start = 0.92 + Float(edgeIndex) * 0.67
            } else if extraStreak {
                start = 0.24 + (Float(extraIndex) + 0.5) / Float(extraStreakCount) * 0.73
            } else {
                let index = reflection ? lane - streakCount : lane
                let count = reflection ? reflectionCount : streakCount
                start = (reflection ? 0.36 : 0.24) + Float(index) / Float(count) * 0.73
            }
            let repeatRandom = random(lane * 179 + 41)
            let repeatTime = transferStreak ? mix(0.26, 0.36, repeatRandom)
                : mix(edgeStreak ? 2.80 : 1.12, edgeStreak ? 4.80 : 1.54, repeatRandom)
            let clock = transferStreak ? streamTime : time
            let sinceStart = clock - start
            guard sinceStart > 0 else { continue }
            let interval = phone && reflection ? repeatTime * 1.14 : repeatTime
            let generation = Int(sinceStart / interval)
            let age = sinceStart - Float(generation) * interval
            let seed = lane * 43_979 + generation * 293
            let geometric = frame.bottom <= 0.5 && frame.motion.z > 0 && !reflection && !edgeStreak && !transferStreak && !extraStreak
                && random(seed + 61) < (phone ? 0.045 : 0.023)
            let lifeRandom = random(seed + 4)
            let transferLifetime = PortalParticleFlight.transferLifetime
            let life = transferStreak ? mix(transferLifetime.lowerBound, transferLifetime.upperBound, lifeRandom)
                : geometric ? mix(0.95, 1.22, lifeRandom)
                : mix(reflection ? 0.75 : 0.58, reflection ? 1.17 : 1.02, lifeRandom)
            guard age < life else { continue }

            let distance = random(seed + 6)
            let fieldX: Float
            if geometric {
                // Keep shapes on screen long enough to read, including the phone's near-edge lanes.
                fieldX = mix(0.34, 0.72, distance)
            } else if bottom {
                fieldX = mix(-0.54, 0.28, distance)
            } else if phone && !edgeStreak {
                let field = lane.isMultiple(of: 4) ? PortalParticleFlight.nearPhoneField : PortalParticleFlight.farPhoneField
                fieldX = mix(field.lowerBound, field.upperBound, distance)
            } else {
                fieldX = mix(0.52, 0.79, distance)
            }
            let fieldY: Float
            if edgeStreak {
                let side: Float = edgeIndex.isMultiple(of: 2) ? -1 : 1
                fieldY = side * mix(0.40, 0.475, random(seed + 14)) * height
            } else if phone {
                // Two uniform draws favor mid-screen while still reaching both ends.
                fieldY = (random(seed + 14) + random(seed + 22) - 1) * 0.49 * height
            } else {
                fieldY = mix(-0.36, 0.36, random(seed + 14)) * height
            }
            let aperture = PortalParticleFlight.aperture
            let apertureX = mix(aperture.lowerBound, aperture.upperBound, random(seed + 9))
            let convergence = mix(edgeStreak ? 0.82 : (reflection ? 0.70 : 0.46),
                                  edgeStreak ? 0.92 : 0.79, random(seed + 12))
            let apertureY = fieldY * convergence
            let bend: Float = edgeStreak ? 0.018 : (reflection ? 0.016 : 0.070)
            let bow = mix(-bend, bend, random(seed + 47)) * height
            let progress = age / life
            let pathProgress = outgoing ? 1 - progress : progress
            let travel = pathProgress * mix(0.35, 1, pathProgress)
            let x = mix(fieldX, apertureX, travel) * width
            let y = frame.geometry.z + mix(fieldY, apertureY, travel) + bow * sin(.pi * travel)
            let dx = (apertureX - fieldX) * width
            let dy = apertureY - fieldY + bow * .pi * cos(.pi * travel)
            let scaledDX = dx * fireHeight
            let speed = (0.35 + 1.30 * pathProgress) * hypot(scaledDX, dy) / life
            let sharpness = random(seed + 31)
            let fadeIn = ramp(0.015, outgoing ? 0.14 : 0.23, progress)
            let fadeOut = 1 - ramp(0.73, 1, progress)
            let nearAperture = 1 - ramp(0.89, 0.985, x / width)
            let opacity = fadeIn * fadeOut * (outgoing ? 1 : nearAperture) * presence * intensity
                * (transferStreak ? streamGain : ramp(0.23, 0.88, opening)) * frame.burnShape.y
            let strength = reflection ? mix(0.10, 0.26, sharpness) : mix(0.58, 1, sharpness)
            let radius = phone ? mix(8.5, 23.0, random(seed + 32)) : mix(10.0, 21.0, random(seed + 32))
            let dimensions = streakSize(speed: speed, sharpness: sharpness)
            let angle = outgoing ? atan2(-dy, -scaledDX) : atan2(dy, scaledDX)
            let kind: Float = bottom ? fireKind(at: progress, cooling: frame.burnShape.z)
                : (geometric ? 2 + floor(random(seed + 62) * 10) : (reflection ? 1 : 0))
            let hasHighlightTint = phone && (reflection || kind == 2 || kind == 8)
            let softnessOrTint: Float
            if hasHighlightTint {
                let startTint = floor(random(seed + 73) * 256)
                let endTint = floor(random(seed + 97) * 256)
                softnessOrTint = startTint * 256 + endTint
            } else {
                softnessOrTint = sharpness
            }
            let rotation = reflection ? (phone ? random(seed + 137) * 2 * .pi : 0) : angle
            let position = bottom ? frame.geometry.x - (frame.geometry.x - originX - x) * fireHeight : x
            glyphs.append(ParticleGlyph(
                geometry: SIMD4(position, y, geometric ? 20 : (reflection ? radius : dimensions.x),
                                geometric ? 20 : (reflection ? radius : dimensions.y)),
                optics: SIMD4(rotation, opacity * (geometric ? 1 : strength), softnessOrTint, kind)
            ))
        }
        for index in 0..<burstCount {
            if let spark = clipboardSpark(index, in: frame) { glyphs.append(spark) }
        }
        return glyphs
    }

    func fileSparks(for frame: EffectFrame, pixelSize: Float) -> [ParticleGlyph] {
        let time = frame.burnBurst.z
        guard frame.bottom > 0.5, frame.burnBurst.w > 1, time > 0, time < EffectFrame.fileEmberDuration else { return [] }

        let screenHeight = frame.geometry.x
        let screenWidth = frame.geometry.y
        let footerClearance = frame.burnBurst.y
        let lowestEnd = max(0, screenHeight - footerClearance - 26)
        let headerY = screenHeight * max(0.09, frame.headerLightFraction)
        let halfSourceWidth = screenWidth * 0.43
        let sourceCenter = mix(screenWidth * 0.5, frame.burnBurst.x, 0.12)

        return (0..<fileSparkCount).compactMap { index in
            let seed = index * 1789 + 619
            // Jitter each slot so the burst thins out naturally without clumping on a frame.
            let slot = (Float(index) + random(seed)) / Float(fileSparkCount)
            let launch = slot * mix(0.87, 1, slot) * 0.49
            let age = time - launch
            guard age > 0 else { return nil }

            let depth = mix(3, min(36, screenHeight * 0.06), random(seed + 17))
            let originX = screenHeight - depth
            let originY = sourceCenter + (2 * random(seed + 29) - 1) * halfSourceWidth
            // Keep short flights above the footer and spread most trajectories across the body of the screen.
            let heightBand = random(seed + 7)
            let withinBand = random(seed + 59)
            let upperEnd = mix(-screenHeight * 0.08, headerY + screenHeight * 0.115, withinBand)
            let lowerEnd = lowestEnd - screenHeight * 0.12 * withinBand
            let end = if heightBand < 0.32 {
                lowerEnd
            } else if heightBand < 0.85 {
                mix(min(lowerEnd, headerY + screenHeight * 0.12), lowerEnd, withinBand)
            } else {
                min(lowestEnd, upperEnd)
            }
            let rise = max(1, originX - end)
            let life = mix(0.65, 7.1, min(1, rise / (screenHeight * 1.08)))
            guard age < life else { return nil }
            let rightward = random(seed + 67) < 0.65 ? originY < screenWidth * 0.5 : random(seed + 11) < 0.5
            let nearEdge = mix(0.025, 0.24, random(seed + 73))
            let target = random(seed + 71) < 0.76 ? (rightward ? 1 - nearEdge : nearEdge)
                : mix(0.20, 0.80, random(seed + 11))
            let heading = min(0.68, max(-0.68, (screenWidth * target - originY) / rise))
            let progress = age / life
            // Drag slows the launch, while the steady lift keeps the vertical velocity above zero.
            let drag = mix(2.6, 4.6, random(seed + 19))
            let lift = mix(0.06, 0.19, random(seed + 13))
            let impulse = exp(-drag * age)
            let launchShare = (1 - lift) / (1 - exp(-drag * life))
            let travel = launchShare * (1 - impulse) + lift * progress
            let ascent = rise * (launchShare * drag * impulse + lift / life)
            // A small crosswind bends the rising path without outrunning its vertical motion.
            let phase = 2 * .pi * random(seed + 37) + travel * (4 + 7 * travel)
            let sway = mix(0.004, 0.0085, random(seed + 47))
            let sideways = rise * travel * (heading * (0.78 + 0.22 * travel) + sway * sin(phase))
            let sidewaysSlope = heading * (0.78 + 0.44 * travel)
                + sway * (sin(phase) + travel * (4 + 14 * travel) * cos(phase))

            let pin = ramp(0.55, 0.77, progress)
            let extinction = 1 - ramp(0.88, 1, progress)
            let riseFromBottom = depth + rise * travel
            let clearsFooter = ramp(footerClearance, footerClearance + 12, riseFromBottom)
            let glow = clearsFooter * ramp(0, 0.024, age) * mix(1, 0.72, ramp(0.32, 0.64, progress)) * extinction
            let sharpness = random(seed + 31)
            let speed = ascent * hypot(1, heading)
            let streak = streakSize(speed: speed, sharpness: sharpness)
            let radius = mix(min(1.8, streak.y * 0.58), pixelSize * 0.75, pin)
            let tail = ramp(100, 310, speed) * (1 - pin)
            let dimensions = SIMD2(mix(radius, streak.x, tail), mix(radius, streak.y, tail))
            let position = SIMD2(originX - rise * travel, originY + sideways)
            // Pin tiny embers to pixel centers so they remain visible as they creep upward.
            let pixelCenter = SIMD2(floor(position.x / pixelSize) + 0.5,
                                    floor(position.y / pixelSize) + 0.5) * pixelSize
            let center = position + (pixelCenter - position) * ramp(0.88, 1, pin)
            return ParticleGlyph(
                geometry: SIMD4(center.x, center.y, dimensions.x, dimensions.y),
                optics: SIMD4(atan2(sidewaysSlope, -1), glow * mix(0.45, 1, random(seed + 23)), sharpness, -3 - progress)
            )
        }
    }

    private func clipboardSpark(_ index: Int, in frame: EffectFrame) -> ParticleGlyph? {
        let seed = index * 1789 + 619
        let start = pow(random(seed), 2) * 0.14
        let life = mix(0.46, 0.76, random(seed + 5))
        let progress = (frame.burnBurst.z - start) / life
        guard progress > 0, progress < 1 else { return nil }

        let distance = mix(130, min(600, frame.geometry.x * 0.72), random(seed + 7))
        let lateral = (random(seed + 11) + random(seed + 37) - 1) * frame.geometry.y * 0.68
        let drag = 1 - progress
        let travel = 1 - drag * drag * drag
        let originX = min(frame.geometry.x - 5, frame.burnBurst.y)
        let originY = frame.burnBurst.x + mix(-12, 12, random(seed + 17))
        let speed = 3 * drag * drag * hypot(distance, lateral) / life
        let sharpness = random(seed + 31)
        let opacity = ramp(0, 0.055, progress) * (1 - ramp(0.47, 1, progress)) * mix(0.62, 1, random(seed + 13))
        let length = mix(6, 11, sharpness) + min(36, speed * mix(0.010, 0.019, sharpness))
        let thickness = mix(3.6, 1.55, sharpness) + min(1.6, speed * 0.0008)
        return ParticleGlyph(
            geometry: SIMD4(originX - distance * travel, originY + lateral * travel, length * 1.23, thickness * 1.62),
            optics: SIMD4(atan2(lateral, -distance), opacity, sharpness, fireKind(at: progress))
        )
    }

    private func fireKind(at progress: Float, cooling: Float = 0) -> Float {
        -1 - mix(ramp(0.08, 0.75, progress), 1, cooling)
    }

    private func streakSize(speed: Float, sharpness: Float) -> SIMD2<Float> {
        let length = mix(4, 9, sharpness) + min(30, speed * mix(0.009, 0.020, sharpness))
        let thickness = mix(3.6, 1.55, sharpness) + min(1.6, speed * 0.0008)
        return SIMD2(length * 1.23, thickness * 1.62)
    }

    private func random(_ seed: Int) -> Float {
        var value = UInt32(truncatingIfNeeded: seed)
        value = (value ^ (value >> 16)) &* 0x7feb352d
        value = (value ^ (value >> 15)) &* 0x846ca68b
        return Float((value ^ (value >> 16)) & 0x00ff_ffff) / 16_777_216
    }

    private func ramp(_ start: Float, _ end: Float, _ value: Float) -> Float {
        let t = min(1, max(0, (value - start) / (end - start)))
        return t * t * (3 - 2 * t)
    }

    private func mix(_ start: Float, _ end: Float, _ t: Float) -> Float {
        start + (end - start) * t
    }
}

final class EffectRenderer: NSObject, MTKViewDelegate {
    enum Pass { case combined, bottom, embers, recovery }

    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState?
    private let particlePipeline: MTLRenderPipelineState?
    private let promptPipeline: MTLRenderPipelineState?
    private let particles = ParticleField()
    private let pass: Pass
    #if !os(macOS)
    var frame = EffectFrame()
    var prompt: (frame: BurnPromptFrame, text: MTLTexture)?
    #endif

    init(device: MTLDevice, library: MTLLibrary, pixelFormat: MTLPixelFormat = .bgra8Unorm,
         pass: Pass = .combined) throws {
        self.pass = pass
        let descriptor = MTLRenderPipelineDescriptor()
        let color = descriptor.colorAttachments[0]!
        color.pixelFormat = pixelFormat
        if pass == .embers {
            pipeline = nil
        } else {
            descriptor.vertexFunction = library.makeFunction(name: "edgeVertex")
            descriptor.fragmentFunction = library.makeFunction(name: pass == .recovery ? "recoveryPlumeFragment" : "edgeFragment")
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        }

        color.isBlendingEnabled = true
        color.sourceRGBBlendFactor = .one
        color.sourceAlphaBlendFactor = .one
        color.destinationRGBBlendFactor = .oneMinusSourceAlpha
        color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        if pass == .recovery {
            particlePipeline = nil
        } else {
            descriptor.vertexFunction = library.makeFunction(name: "particleVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "particleFragment")
            particlePipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        }
        if pass == .bottom {
            descriptor.vertexFunction = library.makeFunction(name: "burnPromptVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "burnPromptFragment")
            promptPipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        } else {
            promptPipeline = nil
        }
        guard let commandQueue = device.makeCommandQueue() else {
            throw CocoaError(.featureUnsupported)
        }
        queue = commandQueue
        super.init()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        #if !os(macOS)
        guard let descriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable else { return }
        draw(frame, into: drawable, using: descriptor, prompt: prompt)
        #endif
    }

    private func draw(_ frame: EffectFrame, into drawable: any CAMetalDrawable, using descriptor: MTLRenderPassDescriptor,
                      prompt: (frame: BurnPromptFrame, text: MTLTexture)? = nil) {
        guard let command = queue.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: descriptor) else { return }

        var uniforms = frame
        let width = drawable.texture.width
        let height = drawable.texture.height
        let headerRows = Int((frame.headerLightFraction * Float(height)).rounded())
        uniforms.headerLightFraction = Float(headerRows) / Float(height)
        let drawsAboveHeader = frame.lightAboveHeader > 0.5
        if drawsAboveHeader && headerRows > 0 {
            encoder.setScissorRect(MTLScissorRect(x: 0, y: 0, width: width, height: headerRows))
        }

        func drawParticles(_ glyphs: [ParticleGlyph]) {
            guard let particlePipeline, !glyphs.isEmpty, drawsAboveHeader || headerRows < height else { return }
            if pass != .embers && !drawsAboveHeader && headerRows > 0 {
                encoder.setScissorRect(MTLScissorRect(x: 0, y: headerRows, width: width, height: height - headerRows))
            }
            var display = SIMD3(frame.geometry.x, frame.geometry.y, frame.motion.w)
            var tint = SIMD3(frame.confirmation.tint, frame.bottom, frame.motion.z > 0 ? frame.motion.x : 1.7)
            encoder.setRenderPipelineState(particlePipeline)
            encoder.setVertexBytes(&display, length: MemoryLayout<SIMD3<Float>>.stride, index: 1)
            encoder.setVertexBytes(&tint, length: MemoryLayout<SIMD3<Float>>.stride, index: 2)
            encoder.setFragmentBytes(&uniforms.lightHeadroom, length: MemoryLayout<Float>.stride, index: 0)
            // Metal limits inline vertex data to 4 KiB per draw.
            let stride = MemoryLayout<ParticleGlyph>.stride
            let batchSize = 4096 / stride
            glyphs.withUnsafeBytes { buffer in
                guard let start = buffer.baseAddress else { return }
                for index in Swift.stride(from: 0, to: glyphs.count, by: batchSize) {
                    let count = min(batchSize, glyphs.count - index)
                    encoder.setVertexBytes(start.advanced(by: index * stride), length: count * stride, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)
                }
            }
        }

        if pass == .embers, frame.geometry.x > 0 {
            let visibleFraction = max(0, min(1, 1 - frame.burnBurst.y / frame.geometry.x))
            let visibleRows = Int((visibleFraction * Float(height)).rounded(.down))
            if visibleRows > 0 {
                encoder.setScissorRect(MTLScissorRect(x: 0, y: 0, width: width, height: visibleRows))
                drawParticles(particles.fileSparks(for: frame, pixelSize: frame.geometry.x / Float(height)))
            }
        }
        if let pipeline {
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<EffectFrame>.stride, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        if pass == .combined || pass == .bottom { drawParticles(particles.glyphs(for: frame)) }

        if let prompt, let promptPipeline {
            var promptFrame = prompt.frame
            promptFrame.geometry.w = uniforms.lightHeadroom
            encoder.setScissorRect(MTLScissorRect(x: 0, y: 0, width: width, height: height))
            encoder.setRenderPipelineState(promptPipeline)
            encoder.setVertexBytes(&promptFrame, length: MemoryLayout<BurnPromptFrame>.stride, index: 0)
            encoder.setFragmentBytes(&promptFrame, length: MemoryLayout<BurnPromptFrame>.stride, index: 0)
            encoder.setFragmentTexture(prompt.text, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        }
        encoder.endEncoding()
        command.present(drawable)
        command.commit()
    }

    #if os(macOS)
    func draw(_ frame: EffectFrame, into drawable: any CAMetalDrawable) {
        draw(frame, into: drawable, using: drawable.transparentRenderPass())
    }
    #endif
}

#if os(macOS)
// On macOS the renderer only holds immutable Metal resources.
extension EffectRenderer: @unchecked Sendable {}

extension CAMetalDrawable {
    func transparentRenderPass() -> MTLRenderPassDescriptor {
        let descriptor = MTLRenderPassDescriptor()
        let color = descriptor.colorAttachments[0]!
        color.texture = texture
        color.loadAction = .clear
        color.storeAction = .store
        color.clearColor = MTLClearColorMake(0, 0, 0, 0)
        return descriptor
    }
}
#endif
