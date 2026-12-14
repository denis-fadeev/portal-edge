import QuartzCore
import SwiftUI

struct PortalShareView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var particleMotion = ShareParticleMotion()
    @State private var previewLeaving = false
    @ObservedObject var session: PortalShareSession
    private let theme = PortalTheme.sharedPreference

    var body: some View {
        NavigationStack {
            GeometryReader { viewport in
                ScrollView {
                    VStack(spacing: 0) {
                        previewStage
                            .frame(height: max(dynamicTypeSize.isAccessibilitySize ? 380 : 230, viewport.size.height))
                        if dynamicTypeSize.isAccessibilitySize {
                            statusFooter
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !dynamicTypeSize.isAccessibilitySize {
                    statusFooter
                }
            }
            .background {
                ZStack {
                    Color(uiColor: .systemBackground)
                    ShareParticles(motion: particleMotion, confirmed: isConfirmed, reduceMotion: reduceMotion)
                }
                .ignoresSafeArea()
            }
            .navigationTitle("Portal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    switch session.phase {
                    case .confirmed, .leaving:
                        EmptyView()
                    case .failed, .transferFailed:
                        Button("Close", action: session.cancel)
                    default:
                        Button("Cancel", action: session.cancel)
                    }
                }
            }
            .onChange(of: session.phase) { _, phase in
                let transferring = phase == .sending || isConfirmed
                let transferStart = transferring ? session.sendingStartedAt : nil
                particleMotion.setTransferring(transferring, at: transferStart ?? CACurrentMediaTime())
                if phase == .leaving {
                    withAnimation(.easeIn(duration: reduceMotion ? 0.16 : 0.36), completionCriteria: .logicallyComplete) {
                        previewLeaving = true
                    } completion: {
                        session.completeExit()
                    }
                }
            }
        }
        .preferredColorScheme(theme.colorScheme)
        .sensoryFeedback(.success, trigger: isConfirmed) { _, confirmed in confirmed }
    }

    private var previewStage: some View {
        GeometryReader { geometry in
            Group {
                if case let .failed(message) = session.phase {
                    Text(message)
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.primary)
                } else if let file = session.files.first {
                    floatingPreview(file, stage: geometry.size)
                        .transition(.asymmetric(
                            insertion: reduceMotion ? .opacity : .offset(x: geometry.size.width),
                            removal: .opacity
                        ))
                } else {
                    ProgressView()
                        .accessibilityLabel("Loading shared items")
                }
            }
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(reduceMotion ? .easeInOut(duration: 0.16) : .easeOut(duration: 0.42),
                       value: session.files.count)
        }
        .clipped()
    }

    private var isConfirmed: Bool { session.phase == .confirmed || session.phase == .leaving }

    private func floatingPreview(_ file: PortalSharePayload.File, stage: CGSize) -> some View {
        let thumbnail = session.previewImage.map { UIImage(cgImage: $0) }
        return TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { _ in
            let time = reduceMotion ? 0 : CACurrentMediaTime()
            PortalSharePreview(file: file, thumbnail: thumbnail, count: session.files.count, stage: stage)
                .rotationEffect(.degrees(reduceMotion ? 0 : -8 + 2.4 * sin(time * 1.4)))
                .offset(y: 4 * sin(time * 1.7))
        }
        .offset(x: previewLeaving && !reduceMotion ? -stage.width : 0)
        .opacity(previewLeaving && reduceMotion ? 0 : 1)
    }

    @ViewBuilder private var statusFooter: some View {
        if case .failed = session.phase {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: 8) {
                recipient
                if session.phase == .transferFailed {
                    Text(transferFailureMessage).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .systemBackground))
            .overlay(alignment: .top) { Divider() }
        }
    }

    private var recipient: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 22, weight: .medium))
                .frame(width: 36, height: 44)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                switch session.route {
                case .unpaired:
                    Text("No paired Mac").font(.headline)
                    Text("Pair a Mac in the Portal app first.").font(.footnote).foregroundStyle(.secondary)
                case .looking:
                    Text("Paired Mac").font(.headline)
                    Text("Looking on the local network…").font(.footnote).foregroundStyle(.secondary)
                case let .unavailable(message):
                    Text("Mac unavailable").font(.headline)
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                case let .ready(name):
                    Text(name).font(.headline)
                    if session.phase == .sending {
                        ProgressView(value: session.sentPercent.map(Double.init), total: 100)
                            .progressViewStyle(.linear)
                            .tint(.teal)
                            .frame(maxWidth: 128, minHeight: 18, alignment: .leading)
                            .accessibilityLabel(session.files.count > 1
                                ? String(localized: "Sending item \(min(session.sentCount + 1, session.files.count)) of \(session.files.count)")
                                : String(localized: "Sending to Mac"))
                    } else {
                        Text(deliveryStatus).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if case .unavailable = session.route {
                Button("Retry", action: session.retry)
                    .buttonStyle(.bordered)
            } else if session.route == .looking {
                ProgressView().controlSize(.regular)
                    .accessibilityLabel("Looking for Mac")
            } else if isConfirmed {
                Image(systemName: "checkmark")
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(.green, in: .circle)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 52)
        .accessibilityElement(children: .contain)
    }

    private var deliveryStatus: String {
        if isConfirmed { return String(localized: "Received on Mac") }
        if session.phase == .transferFailed { return String(localized: "Transfer not confirmed") }
        return String(localized: "Paired Mac")
    }

    private var transferFailureMessage: String {
        if session.sentCount > 0 {
            return String(localized: "The Mac confirmed \(session.sentCount) of \(session.files.count) items. Check your Mac before sharing again.")
        }
        return String(localized: "Check your Mac before sharing these items again.")
    }
}

private struct PortalSharePreview: View {
    let file: PortalSharePayload.File
    let thumbnail: UIImage?
    let count: Int
    let stage: CGSize

    var body: some View {
        VStack(spacing: 12) {
            switch file.kind {
            case .image, .document:
                mediaPreview
                    .accessibilityHidden(true)
            case let .text(excerpt):
                VStack(spacing: 10) {
                    Image(systemName: "text.alignleft")
                        .font(.system(size: 38, weight: .medium))
                        .accessibilityHidden(true)
                    Text(excerpt)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(4)
                        .multilineTextAlignment(.center)
                }
            case .link:
                Image(systemName: "link")
                    .font(.system(size: 38, weight: .medium))
                    .accessibilityHidden(true)
            }
            VStack(spacing: 3) {
                Text(file.title)
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if count > 1 {
                    Text("\(count) shared items")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .foregroundStyle(.primary)
        .frame(maxWidth: min(stage.width * 0.78, 300))
        .accessibilityElement(children: .combine)
    }

    private var mediaPreview: some View {
        let side = max(1, min(stage.width * 0.48, stage.height * 0.60, 184))
        let size = PortalFileThumbnailView.fittedSize(of: thumbnail, side: side)
        return Group {
            if let thumbnail, case .image = file.kind {
                PhotoCard(image: thumbnail, size: size, cornerRadius: PhotoCard.dragCornerRadius(in: size))
            } else {
                PortalFileThumbnailView(image: thumbnail, symbol: symbol)
                    .frame(width: size.width, height: size.height)
            }
        }
        .shadow(color: .black.opacity(thumbnail == nil ? 0 : PortalFilePreview.shadowOpacity),
                radius: PortalFilePreview.shadowRadius, y: 7)
    }

    private var symbol: String {
        if case .image = file.kind { return "photo" }
        return "doc"
    }
}

private struct ShareParticles: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    let motion: ShareParticleMotion
    let confirmed: Bool
    let reduceMotion: Bool

    private struct Particle {
        let phase: Double
        let y: Double
        let speedFactor: Double
        let radius: Double
        let intensity: Double
        let wavePhase: Double
        let waveHeight: Double
    }

    private static let particles: [Particle] = (0..<44).map { index in
        let y = index.isMultiple(of: 3)
            ? Double.random(in: 0.016...0.96)
            : 0.54 + Double.random(in: -0.22...0.22) + Double.random(in: -0.13...0.13)
        return Particle(phase: .random(in: 0..<1), y: y, speedFactor: .random(in: 0.58...1.42),
                        radius: .random(in: 0.55...1.25), intensity: .random(in: 0.02...0.14),
                        wavePhase: .random(in: 0..<(2 * .pi)), waveHeight: .random(in: 4...11))
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { _ in
            let sample = reduceMotion ? ShareParticleMotion.Sample() : motion.sample(at: CACurrentMediaTime())
            Canvas { context, size in
                let color = confirmed ? Color(uiColor: .systemGreen) : .primary
                let baseOpacity = contrast == .increased ? 0.44 : colorScheme == .dark ? 0.32 : 0.20
                let visibleCount = colorScheme == .dark ? Self.particles.count : 34
                let padding = 12.0
                let span = size.width + padding * 2
                let wavelength = max(1, size.width)
                let stretch = 1 + sample.intensity * 2.1
                let edgeOpacity = 1 - sample.intensity * 0.74
                for particle in Self.particles.prefix(visibleCount) {
                    let phase = particle.phase - sample.distance * particle.speedFactor * size.width / span
                    let x = (phase - floor(phase)) * span - padding
                    let angle = 2 * .pi * x / wavelength + particle.wavePhase
                    let y = particle.y * size.height + particle.waveHeight * sin(angle)
                    let radius = particle.radius
                    let center = max(0, 1 - abs(x - size.width / 2) / (wavelength * 0.5))
                    let opacity = baseOpacity + particle.intensity + 0.06 * center
                    let dot = CGRect(x: x - radius, y: y - radius, width: radius * (1 + stretch), height: radius * 2)
                    let edge = color.opacity(opacity * edgeOpacity)
                    let gradient = Gradient(stops: [
                        .init(color: edge, location: 0),
                        .init(color: color.opacity(opacity), location: 1 / (1 + stretch)),
                        .init(color: edge, location: 1)
                    ])
                    context.fill(Path(ellipseIn: dot), with: .linearGradient(gradient,
                                 startPoint: CGPoint(x: dot.minX, y: y), endPoint: CGPoint(x: dot.maxX, y: y)))
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct ShareParticleMotion {
    struct Sample {
        var distance = 0.0
        var speed = ShareParticleMotion.idleSpeed

        var intensity: Double {
            (speed - ShareParticleMotion.idleSpeed) / (ShareParticleMotion.transferSpeed - ShareParticleMotion.idleSpeed)
        }
    }

    private static let idleSpeed = 0.042
    private static let transferSpeed = 0.42
    private static let rampDuration: TimeInterval = 0.50
    private var anchor = CACurrentMediaTime()
    private var distance = 0.0
    private var initialSpeed = Self.idleSpeed
    private var targetSpeed = Self.idleSpeed

    mutating func setTransferring(_ transferring: Bool, at time: TimeInterval) {
        let speed = transferring ? Self.transferSpeed : Self.idleSpeed
        guard speed != targetSpeed else { return }
        let transition = max(anchor, time)
        let current = sample(at: transition)
        anchor = transition
        distance = current.distance
        initialSpeed = current.speed
        targetSpeed = speed
    }

    func sample(at time: TimeInterval) -> Sample {
        let elapsed = max(0, time - anchor)
        let ramp = min(elapsed, Self.rampDuration)
        let progress = ramp / Self.rampDuration
        let delta = targetSpeed - initialSpeed
        let speed = initialSpeed + delta * progress * progress * (3 - 2 * progress)
        // Integrate the ease-in-out speed so the position stays continuous through the ramp.
        let easedDistance = delta * Self.rampDuration * progress * progress * progress * (1 - 0.5 * progress)
        let traveled = distance + initialSpeed * ramp + easedDistance + targetSpeed * (elapsed - ramp)
        return Sample(distance: traveled, speed: speed)
    }
}
