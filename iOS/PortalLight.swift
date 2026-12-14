import MetalKit
import OSLog
import SwiftUI

struct PortalLight: UIViewRepresentable {
    struct PromptText: Equatable {
        let title: String
        let size: CGSize
        let bleed: CGFloat
        let dynamicType: DynamicTypeSize
        let scale: CGFloat
    }

    struct BurnPrompt {
        let frame: BurnPromptFrame
        let text: PromptText
    }

    let frame: EffectFrame
    let pass: EffectRenderer.Pass
    var burnPrompt: BurnPrompt? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(pass: pass)
    }

    func makeUIView(context: Context) -> LightView {
        let view = LightView(frame: .zero, device: nil)
        view.colorPixelFormat = .rgba16Float
        view.clearColor = MTLClearColorMake(0, 0, 0, 0)
        view.isOpaque = false
        view.isPaused = true
        view.isUserInteractionEnabled = false
        if let layer = view.layer as? CAMetalLayer {
            layer.isOpaque = false
            layer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
        }
        context.coordinator.prepare(view)
        return view
    }

    func updateUIView(_ view: LightView, context: Context) {
        context.coordinator.render(frame, burnPrompt: burnPrompt, in: view)
    }

    @MainActor
    final class Coordinator {
        private let pass: EffectRenderer.Pass
        private var renderer: EffectRenderer?
        private var pendingFrame = EffectFrame()
        private var pendingBurnPrompt: BurnPrompt?
        private var renderedPromptText: PromptText?
        private var promptTexture: MTLTexture?

        init(pass: EffectRenderer.Pass) {
            self.pass = pass
        }

        func prepare(_ view: LightView) {
            let pass = pass
            Task { [weak self, weak view] in
                let prepared = await Task.detached(priority: .utility) { () -> (MTLDevice, EffectRenderer)? in
                    guard let device = MTLCreateSystemDefaultDevice() else { return nil }
                    do {
                        let library = try device.makeDefaultLibrary(bundle: .main)
                        return (device, try EffectRenderer(device: device, library: library,
                                                           pixelFormat: .rgba16Float, pass: pass))
                    } catch {
                        Logger(subsystem: "local.portal-edge.ios", category: "Metal")
                            .error("Could not load the edge light: \(error.localizedDescription, privacy: .public)")
                        return nil
                    }
                }.value
                guard let self, let view, let (device, renderer) = prepared else { return }
                view.device = device
                view.delegate = renderer
                self.renderer = renderer
                self.render(self.pendingFrame, burnPrompt: self.pendingBurnPrompt, in: view)
            }
        }

        func render(_ frame: EffectFrame, burnPrompt: BurnPrompt?, in view: LightView) {
            pendingFrame = frame
            pendingBurnPrompt = burnPrompt
            if let renderer {
                let wasVisible = isVisible(renderer.frame) || renderer.prompt != nil
                if let burnPrompt, burnPrompt.text != renderedPromptText, let device = view.device,
                   let texture = makePromptTexture(burnPrompt.text, on: device) {
                    promptTexture = texture
                    renderedPromptText = burnPrompt.text
                }
                renderer.prompt = if let burnPrompt, let promptTexture, burnPrompt.text == renderedPromptText {
                    (burnPrompt.frame, promptTexture)
                } else { nil }
                renderer.frame = frame
                let visible = isVisible(frame) || renderer.prompt != nil
                if wasVisible || visible {
                    renderer.frame.lightHeadroom = view.lightHeadroom(for: pass)
                    view.draw()
                }
            }
        }

        private func makePromptTexture(_ text: PromptText, on device: MTLDevice) -> MTLTexture? {
            guard text.size.width > 24, text.size.height > 12 else { return nil }
            let label = Text(verbatim: text.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .frame(width: text.size.width - 24, height: text.size.height - 12)
                .frame(width: text.size.width + 2 * text.bleed, height: text.size.height + 2 * text.bleed)
                .environment(\.dynamicTypeSize, text.dynamicType)
            let imageRenderer = ImageRenderer(content: label)
            imageRenderer.scale = text.scale
            guard let image = imageRenderer.cgImage else { return nil }
            // The image renderer can return an extended-range bitmap. Upload a standard alpha mask.
            let width = image.width, height = image.height
            let rowBytes = width * 4
            guard let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                         bytesPerRow: rowBytes, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let pixels = bitmap.data else { return nil }
            bitmap.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
                                                                      width: width, height: height, mipmapped: false)
            descriptor.storageMode = .shared
            guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: pixels, bytesPerRow: rowBytes)
            return texture
        }

        private func isVisible(_ frame: EffectFrame) -> Bool {
            if pass == .embers { return frame.burnBurst.w > 1 }
            // Clipboard sparks can still be drawn after the aperture reaches zero intensity.
            return frame.geometry.w > 0 || frame.hasClipboardSparks
        }
    }

    final class LightView: MTKView {
        private weak var exposureScreen: UIScreen?
        private var requestedHeadroom: CGFloat = 1

        func lightHeadroom(for pass: EffectRenderer.Pass) -> Float {
            guard let screen = window?.screen, let layer = layer as? CAMetalLayer else { return 1 }
            if exposureScreen !== screen {
                exposureScreen = screen
                let maximum = max(1, screen.potentialEDRHeadroom)
                requestedHeadroom = pass == .embers ? min(1.65, maximum) : maximum
                if requestedHeadroom > 1 {
                    if #available(iOS 18, *) { layer.toneMapMode = .ifSupported }
                    // Keep EDR configured across the drag. The shader controls each layer's intensity.
                    if #available(iOS 26, *) {
                        layer.preferredDynamicRange = .high
                        layer.contentsHeadroom = requestedHeadroom
                    } else {
                        layer.wantsExtendedDynamicRangeContent = true
                    }
                }
            }
            return Float(requestedHeadroom)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { exposureScreen = nil }
        }
    }
}
