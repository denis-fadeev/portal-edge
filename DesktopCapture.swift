import CoreGraphics
import Foundation
import MetalKit
import OSLog
import ScreenCaptureKit

struct DesktopFrame: @unchecked Sendable {
    // Retain the capture surface and the Core Video texture until Metal finishes using them.
    let buffer: CVPixelBuffer
    let backing: CVMetalTexture
    let texture: MTLTexture
}

private final class DesktopFrames: NSObject, SCStreamOutput, SCStreamDelegate {
    private let cache: CVMetalTextureCache
    private let lock = NSLock()
    private var frame: DesktopFrame?
    private var failed = false

    init(cache: CVMetalTextureCache) {
        self.cache = cache
    }

    var latest: DesktopFrame? { lock.withLock { frame } }
    var didFail: Bool { lock.withLock { failed } }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus) else { return }
        if status == .blank || status == .suspended || status == .stopped {
            lock.withLock { frame = nil }
        }
        guard status == .complete, let buffer = sample.imageBuffer else { return }

        var backing: CVMetalTexture?
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let result = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, buffer, nil, .bgra8Unorm, width, height, 0, &backing
        )
        guard result == kCVReturnSuccess, let backing, let texture = CVMetalTextureGetTexture(backing) else { return }
        lock.withLock {
            if !failed { frame = DesktopFrame(buffer: buffer, backing: backing, texture: texture) }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.withLock {
            frame = nil
            failed = true
        }
        Logger.portalCapture.info("Display stream stopped: \(error.localizedDescription, privacy: .public)")
    }
}

@MainActor
final class DesktopCapture {
    struct Target: Equatable {
        let displayID: CGDirectDisplayID
        let overlayWindow: CGWindowID
        let width: Int
        let height: Int
    }

    private struct Session {
        let target: Target
        let stream: SCStream
        let frames: DesktopFrames
    }

    private let cache: CVMetalTextureCache
    private let outputQueue = DispatchQueue(label: "local.portal-edge.desktop-frames", qos: .userInteractive)
    private var session: Session?
    private var requested: Target?
    private var configuring = false
    private var retryAt: TimeInterval = 0

    init(device: MTLDevice) throws {
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess,
              let cache else { throw CocoaError(.featureUnsupported) }
        self.cache = cache
    }

    var frame: DesktopFrame? {
        guard let session, session.target == requested else { return nil }
        return session.frames.latest
    }

    func update(_ target: Target?, at now: TimeInterval) {
        if requested != target { retryAt = 0 }
        requested = target
        guard !configuring else { return }
        if let session, session.target == target, !session.frames.didFail { return }
        guard session != nil || (target != nil && now >= retryAt) else { return }
        configuring = true

        Task {
            defer { configuring = false }
            if let previous = session {
                session = nil
                try? await previous.stream.stopCapture()
            }
            guard let target = requested else { return }
            do {
                session = try await start(target)
            } catch {
                retryAt = CACurrentMediaTime() + 2
                Logger.portalCapture.error("Could not capture the display: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func start(_ target: Target) async throws -> Session? {
        let content = try await Task.detached(priority: .userInitiated) {
            try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        }.value
        guard requested == target else { return nil }
        guard let display = content.displays.first(where: { $0.displayID == target.displayID }) else {
            throw CaptureError.displayUnavailable
        }

        let ownApp = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let dockLayer = Int(CGWindowLevelForKey(.dockWindow))
        let dockWindows = content.windows.filter {
            $0.owningApplication?.bundleIdentifier == "com.apple.dock" && $0.windowLayer == dockLayer
        }
        let filter: SCContentFilter
        if !ownApp.isEmpty {
            filter = SCContentFilter(display: display, excludingApplications: ownApp, exceptingWindows: dockWindows)
        } else if let overlay = content.windows.first(where: { $0.windowID == target.overlayWindow }) {
            filter = SCContentFilter(display: display, excludingWindows: [overlay] + dockWindows)
        } else {
            throw CaptureError.overlayUnavailable
        }
        if #available(macOS 14.2, *) {
            filter.includeMenuBar = false
        }

        let configuration = SCStreamConfiguration()
        configuration.width = target.width
        configuration.height = target.height
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        configuration.queueDepth = 3
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.showsCursor = false
        configuration.capturesAudio = false

        let frames = DesktopFrames(cache: cache)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: frames)
        try stream.addStreamOutput(frames, type: .screen, sampleHandlerQueue: outputQueue)
        try await stream.startCapture()
        guard requested == target else {
            try? await stream.stopCapture()
            return nil
        }
        Logger.portalCapture.info("Display stream started at \(target.width) × \(target.height)")
        return Session(target: target, stream: stream, frames: frames)
    }

    private enum CaptureError: LocalizedError {
        case displayUnavailable, overlayUnavailable

        var errorDescription: String? {
            switch self {
            case .displayUnavailable: "The main display is unavailable."
            case .overlayUnavailable: "The Portal overlay could not be excluded from capture."
            }
        }
    }
}

final class DesktopRippleRenderer: Sendable {
    struct Frame {
        let desktop: DesktopFrame?
        let uniforms: SIMD4<Float> // Display size in points, pull, strength.
        let contentBounds: SIMD4<Float> // Top-left and bottom-right in capture coordinates.
        let pulse: SIMD2<Float> // Ordinary pulse phase, transfer breath.
        let onPresented: (@Sendable () -> Void)?
    }

    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState

    init(device: MTLDevice, library: MTLLibrary) throws {
        guard let queue = device.makeCommandQueue() else { throw CocoaError(.featureUnsupported) }
        self.queue = queue
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "edgeVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "desktopRippleFragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    }

    func draw(_ frame: Frame, into drawable: any CAMetalDrawable) {
        guard let command = queue.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: drawable.transparentRenderPass()) else { return }
        if let desktop = frame.desktop {
            var uniforms = frame.uniforms
            var bounds = frame.contentBounds
            var pulse = frame.pulse
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentTexture(desktop.texture, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
            encoder.setFragmentBytes(&bounds, length: MemoryLayout<SIMD4<Float>>.size, index: 1)
            encoder.setFragmentBytes(&pulse, length: MemoryLayout<SIMD2<Float>>.size, index: 2)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            command.addCompletedHandler { _ in withExtendedLifetime(desktop) {} }
        }
        encoder.endEncoding()
        if let onPresented = frame.onPresented {
            drawable.addPresentedHandler { drawable in
                if drawable.presentedTime > 0 { onPresented() }
            }
        }
        command.present(drawable)
        command.commit()
    }
}

private extension Logger {
    static let portalCapture = Logger(subsystem: "local.portal-edge.preview", category: "DesktopCapture")
}
