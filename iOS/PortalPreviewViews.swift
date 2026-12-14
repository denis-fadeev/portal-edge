import CoreImage
import SwiftUI

let portalLiftedTileOpacity = 0.32

extension View {
    func portalDragShadow(_ opacity: Double) -> some View {
        compositingGroup()
            .shadow(color: .black.opacity(PortalFilePreview.shadowOpacity * opacity),
                    radius: PortalFilePreview.shadowRadius, y: 7)
    }

    @ViewBuilder
    func portalCancellationCard(action: (() -> Void)?) -> some View {
        if let action {
            modifier(PortalCancellationCard(cancel: action))
        } else {
            self
        }
    }
}

struct PortalCancellationPull: DynamicProperty {
    struct Sample: Equatable {
        let location: CGPoint
        let translation: CGSize
    }

    @GestureState(resetTransaction: Transaction(animation: .easeOut(duration: 0.18)))
    var sample: Sample?

    var offset: CGFloat { sample?.translation.width ?? 0 }

    func portalDrag(_ release: @escaping (Sample) -> Void) -> some Gesture<DragGesture.Value> {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .updating($sample) { value, sample, _ in
                sample = Sample(location: value.location, translation: value.translation)
            }
            .onEnded { value in
                release(Sample(location: value.location, translation: value.translation))
            }
    }

    func swipe(_ cancel: @escaping () -> Void) -> some Gesture<DragGesture.Value> {
        DragGesture(minimumDistance: 10, coordinateSpace: .global)
            .updating($sample) { value, sample, _ in
                let movement = value.translation
                if sample != nil || movement.width > abs(movement.height) {
                    sample = Sample(location: value.location,
                                    translation: CGSize(width: max(0, movement.width), height: movement.height))
                }
            }
            .onEnded { value in
                let movement = value.translation
                if movement.width >= 48 && movement.width > abs(movement.height) {
                    cancel()
                }
            }
    }
}

private struct PortalCancellationCard: ViewModifier {
    private var pull = PortalCancellationPull()
    let cancel: () -> Void

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .gesture(pull.swipe(cancel))
            .offset(x: pull.offset)
            .accessibilityElement(children: .combine)
            .accessibilityAction(named: Text("Cancel transfer"), cancel)
    }
}

struct PhotoLiftShadow: ViewModifier {
    let opacity: Double
    let preservesHDR: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if preservesHDR {
            // Keep the HDR image out of the offscreen group used for the stack shadow.
            content
        } else {
            content.portalDragShadow(opacity)
        }
    }
}

private struct PortalPreviewImage: View {
    let image: UIImage
    let held: Bool
    var boostsSDR = true
    var restingDynamicRange: Image.DynamicRange? = nil
    @State private var boosted: (source: ObjectIdentifier, image: UIImage)?

    nonisolated private static let context = CIContext(options: [.cacheIntermediates: false])

    var body: some View {
        let source = ObjectIdentifier(image)
        let display = held && boosted?.source == source ? boosted?.image ?? image : image
        Image(uiImage: display)
            .allowedDynamicRange(held ? .high : restingDynamicRange)
            .resizable()
            .task(id: held && boostsSDR ? source : nil) {
                guard held, boostsSDR else {
                    boosted = nil
                    return
                }
                // Keep the original HDR range when the thumbnail already has it.
                guard #available(iOS 26, *), !image.isHighDynamicRange, let bitmap = image.cgImage else { return }
                let result = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                    let preview = CIImage(cgImage: bitmap).applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 0.5])
                    guard let colorSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) else { return nil }
                    return Self.context.createCGImage(preview, from: preview.extent, format: .RGBAh, colorSpace: colorSpace,
                                                      deferred: false, calculateHDRStats: true)
                }.value
                guard !Task.isCancelled, let result else { return }
                boosted = (source, UIImage(cgImage: result, scale: image.scale, orientation: image.imageOrientation))
            }
    }
}

struct PhotoCard: View {
    let image: UIImage?
    let size: CGSize
    let cornerRadius: CGFloat
    var cropped = false
    var quickCorners = false
    var clearBackground = false
    var held = false
    var boostsSDR = true

    static func dragSize(of imageSize: CGSize, in stage: CGSize) -> CGSize {
        let aspect = max(0.01, imageSize.width / max(1, imageSize.height))
        let width = max(1, min(stage.width * 0.51, stage.height * 0.39 * aspect, min(stage.width, stage.height) * 0.7))
        return CGSize(width: width, height: width / aspect)
    }

    static func dragCornerRadius(in size: CGSize) -> CGFloat {
        min(26, min(size.width, size.height) * 0.24)
    }

    var body: some View {
        Rectangle()
            .fill(clearBackground ? Color.clear : Color(uiColor: .tertiarySystemFill))
            .overlay {
                if let image {
                    PortalPreviewImage(image: image, held: held, boostsSDR: boostsSDR)
                        .aspectRatio(contentMode: cropped ? .fill : .fit)
                        .frame(width: size.width, height: size.height,
                               alignment: cropped && image.size.height > image.size.width ? .top : .center)
                }
            }
            .frame(width: size.width, height: size.height)
            .animation(quickCorners ? .easeOut(duration: 0.12) : nil) { card in
                card.clipShape(.rect(cornerRadius: cornerRadius))
            }
    }
}

struct PortalFileThumbnailView: View {
    @Environment(\.displayScale) private var displayScale
    let image: UIImage?
    let symbol: String
    var held = false
    var restingDynamicRange: Image.DynamicRange? = nil

    static let cornerRadius: CGFloat = 4

    static func dragSize(of image: UIImage?, in stage: CGSize) -> CGSize {
        fittedSize(of: image, side: max(1, min(stage.width * 0.45, 164)))
    }

    static func fittedSize(of image: UIImage?, side: CGFloat) -> CGSize {
        guard let size = image?.size, size.width > 0, size.height > 0 else {
            return CGSize(width: side * 0.63, height: side * 0.8)
        }
        let scale = side / max(size.width, size.height)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    var body: some View {
        Group {
            if let image {
                let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                PortalPreviewImage(image: image, held: held, restingDynamicRange: restingDynamicRange)
                    .scaledToFit()
                    .clipShape(shape)
                    .overlay {
                        shape.strokeBorder(.white.opacity(0.18), lineWidth: 1 / displayScale)
                            .mask { Image(uiImage: image).resizable().scaledToFit() }
                    }
            } else {
                Image(systemName: symbol)
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityHidden(true)
    }
}
