import Combine
import CoreHaptics
import QuartzCore
import UIKit
import os

private struct PortalHapticCadence {
    private static let buzzIntensity: Float = 0.50
    private var sampledAt: TimeInterval?
    private var clickPhase = 0.55
    private var buzzBlend: Float = 0

    mutating func sample(pull: Float, insideDropZone: Bool, gain: Float, fileProximity: Float?, at time: TimeInterval)
        -> (clickIntensity: Float?, buzz: Float) {
        // A suspended frame should never replay missed clicks.
        let elapsed = min(0.05, max(0, time - (sampledAt ?? time)))
        sampledAt = time
        if insideDropZone {
            clickPhase = 0.35
            buzzBlend = min(1, buzzBlend + Float(elapsed / 0.12))
        } else {
            buzzBlend = max(0, buzzBlend - Float(elapsed / 0.09))
        }

        if insideDropZone || buzzBlend > 0 {
            let eased = buzzBlend * buzzBlend * (3 - 2 * buzzBlend)
            return (nil, Self.buzzIntensity * eased * gain)
        }

        let threshold = PortalAppearance.approach(at: Float(PortalAppearance.dropZoneStart))
        let approach = min(1, PortalAppearance.approach(at: pull) / threshold)
        guard let proximity = fileProximity ?? (approach > 0 ? approach * (2 - approach) : nil) else { return (nil, 0) }
        let interval = 0.70 - 0.64 * Double(proximity)
        clickPhase += elapsed / interval
        guard clickPhase >= 1 else { return (nil, 0) }
        clickPhase -= 1
        let intensity = fileProximity == nil ? 0.14 + 0.51 * proximity : 0.25 + 0.25 * proximity
        return (intensity, 0)
    }
}

@MainActor
final class PortalHaptics: ObservableObject {
    private let supportsHaptics = CHHapticEngine.capabilitiesForHardware().supportsHaptics
    private lazy var liftImpact = UIImpactFeedbackGenerator(style: .heavy)
    private var engine: CHHapticEngine?
    private var engineReady = false
    private var preparingEngine = false
    private var engineGeneration = 0
    private var buzzPlayer: CHHapticAdvancedPatternPlayer?
    private var clickPlayers: [Int: CHHapticPatternPlayer] = [:]
    private var engineInvalidated = OSAllocatedUnfairLock(initialState: false)
    private var retryAfter: TimeInterval = 0
    private var lastIntensity: Float = 0
    private var buzzStartsAt = CHHapticTimeImmediate
    private var trackingOrigin: TimeInterval?
    private var wasInsideDropZone = false
    private var cadence = PortalHapticCadence()

    private lazy var buzzPattern = try? CHHapticPattern(events: [
        CHHapticEvent(eventType: .hapticContinuous, parameters: [
            CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
            CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.22)
        ], relativeTime: 0, duration: 1.2)
    ], parameters: [])

    private lazy var dropClickPattern = try? CHHapticPattern(events: [
        CHHapticEvent(eventType: .hapticTransient, parameters: [
            CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
            CHHapticEventParameter(parameterID: .hapticSharpness, value: 1)
        ], relativeTime: 0)
    ], parameters: [])

    func prepare() {
        guard supportsHaptics else { return }
        liftImpact.prepare()
        _ = runningEngine()
    }

    func playLiftImpact() {
        guard supportsHaptics else { return }
        liftImpact.impactOccurred()
    }

    func update(pull: Float, gain: Float, insideDropZone: Bool, tracking portal: TimeInterval?,
                fileProximity: Float? = nil, at time: TimeInterval) {
        guard supportsHaptics else { return }
        guard let portal, gain > 0 else {
            stop()
            return
        }
        if trackingOrigin != portal {
            stop()
            trackingOrigin = portal
        }
        guard let engine = runningEngine() else { return }
        let crossedDropZone = wasInsideDropZone != insideDropZone
        wasInsideDropZone = insideDropZone
        let output = cadence.sample(pull: pull, insideDropZone: insideDropZone, gain: gain,
                                    fileProximity: fileProximity, at: time)
        let intensity = (output.buzz * 100).rounded() / 100
        do {
            if crossedDropZone, let dropClickPattern {
                try engine.makePlayer(with: dropClickPattern).start(atTime: CHHapticTimeImmediate)
            }
            if intensity > 0 {
                try playBuzz(intensity, on: engine)
            } else {
                try stopBuzz()
                if !crossedDropZone, let clickIntensity = output.clickIntensity {
                    try playClick(clickIntensity, on: engine)
                }
            }
        } catch {
            recoverFromFailure()
        }
    }

    private func playClick(_ intensity: Float, on engine: CHHapticEngine) throws {
        let level = Int((intensity * 100).rounded())
        if clickPlayers[level] == nil {
            let event = CHHapticEvent(eventType: .hapticTransient, parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: Float(level) / 100),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.58)
            ], relativeTime: 0)
            let pattern = try CHHapticPattern(events: [event], parameters: [])
            clickPlayers[level] = try engine.makePlayer(with: pattern)
        }
        try clickPlayers[level]?.start(atTime: CHHapticTimeImmediate)
    }

    private func playBuzz(_ intensity: Float, on engine: CHHapticEngine) throws {
        guard intensity != lastIntensity else { return }
        if buzzPlayer == nil, let buzzPattern {
            let player = try engine.makeAdvancedPlayer(with: buzzPattern)
            player.loopEnabled = true
            player.loopEnd = buzzPattern.duration
            buzzPlayer = player
        }
        guard let buzzPlayer else { return }
        if lastIntensity == 0 {
            buzzStartsAt = engine.currentTime + 0.012
            buzzPlayer.isMuted = false
            try buzzPlayer.start(atTime: buzzStartsAt)
        }
        let control = CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: intensity, relativeTime: 0)
        let time = engine.currentTime < buzzStartsAt ? buzzStartsAt : CHHapticTimeImmediate
        try buzzPlayer.sendParameters([control], atTime: time)
        lastIntensity = intensity
    }

    func stop() {
        trackingOrigin = nil
        wasInsideDropZone = false
        cadence = PortalHapticCadence()
        do { try stopBuzz() } catch { recoverFromFailure() }
    }

    private func stopBuzz() throws {
        guard let buzzPlayer, lastIntensity > 0 else { return }
        buzzPlayer.isMuted = true
        try buzzPlayer.stop(atTime: CHHapticTimeImmediate)
        lastIntensity = 0
    }

    private func runningEngine() -> CHHapticEngine? {
        if engineInvalidated.withLock({ $0 }) { discardEngine() }
        guard CACurrentMediaTime() >= retryAfter else { return nil }
        if let engine { return engineReady ? engine : nil }
        guard !preparingEngine else { return nil }
        preparingEngine = true
        let generation = engineGeneration
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) { Result { try CHHapticEngine() } }.value
            guard let self, self.engineGeneration == generation else { return }
            self.preparingEngine = false
            switch result {
            case .success(let engine): self.start(engine, generation: generation)
            case .failure: self.recoverFromFailure()
            }
        }
        return nil
    }

    private func start(_ engine: CHHapticEngine, generation: Int) {
        engine.playsHapticsOnly = true
        engine.isAutoShutdownEnabled = true
        let invalidated = engineInvalidated
        engine.stoppedHandler = { _ in invalidated.withLock { $0 = true } }
        engine.resetHandler = { invalidated.withLock { $0 = true } }
        self.engine = engine
        engine.start { [weak self] error in
            DispatchQueue.main.async {
                guard let self, self.engineGeneration == generation else { return }
                if error == nil {
                    self.engineReady = true
                } else {
                    self.recoverFromFailure()
                }
            }
        }
    }

    private func discardEngine() {
        buzzPlayer = nil
        clickPlayers.removeAll()
        engine = nil
        engineReady = false
        preparingEngine = false
        engineGeneration += 1
        lastIntensity = 0
        buzzStartsAt = CHHapticTimeImmediate
        cadence = PortalHapticCadence()
        engineInvalidated = OSAllocatedUnfairLock(initialState: false)
    }

    private func recoverFromFailure() {
        engine?.stop(completionHandler: nil)
        discardEngine()
        retryAfter = CACurrentMediaTime() + 0.25
    }
}
