import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import QuickLookThumbnailing
#if os(macOS)
import AVFoundation
#elseif os(iOS)
import UIKit
#endif

struct PortalFilePreview: Equatable {
    struct Item: Codable, Equatable, Identifiable {
        let id: UUID
        let name: String
        let isPhoto: Bool
        var image: Data? = nil
    }

    static func targetsPhotos(_ items: [Item], photosOnly: Bool?) -> Bool {
        // Older Macs mark videos as Files. A full stack can omit items, so its explicit
        // batch-wide destination must win even when every visible item looks like media.
        if let photosOnly, photosOnly || items.count == maxStackItems { return photosOnly }
        let files = items.filter { !$0.isPhoto }
        if files.isEmpty { return photosOnly ?? true }
        return files.allSatisfy { isVideo(photosMediaType(named: $0.name)) }
    }

    static func photosMediaType(named filename: String) -> UTType? {
        let ext = (filename as NSString).pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext),
              type.conforms(to: .image) || isVideo(type) else { return nil }
        return type
    }

    static func isVideo(_ type: UTType?) -> Bool {
        guard let type else { return false }
        return type.conforms(to: .movie) || type.conforms(to: .video)
    }

    static func imageType(at url: URL, named filename: String) -> UTType? {
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let identifier = CGImageSourceGetType(source), let type = UTType(identifier as String), type.conforms(to: .image) {
            return type
        }
        let ext = (filename as NSString).pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext), type.conforms(to: .image) else { return nil }
        return type
    }

    static let maxStackItems = 24
    static let heldAngle: CGFloat = -8
    static let shadowRadius: CGFloat = 40
    static let shadowOpacity = 0.36

    struct Pose: Codable, Equatable {
        // Both screens use a top-left origin. A negative fraction keeps the card outside the seam.
        let y: CGFloat
        let fraction: CGFloat
        let width: CGFloat
        let aspect: CGFloat
        let angle: CGFloat

        init(y: CGFloat, fraction: CGFloat, width: CGFloat, aspect: CGFloat, angle: CGFloat = 0) {
            self.y = min(1, max(0, y))
            self.fraction = min(4, max(-8, fraction))
            self.width = min(1024, max(1, width))
            self.aspect = min(8, max(0.25, aspect))
            self.angle = min(15, max(-15, angle))
        }

        init(center: CGPoint, in bounds: CGRect, width: CGFloat, aspect: CGFloat, edge: Edge, angle: CGFloat) {
            let distance = edge == .left ? center.x - bounds.minX : bounds.maxX - center.x
            self.init(y: (center.y - bounds.minY) / max(1, bounds.height),
                      fraction: 0.5 - distance / max(1, width), width: width, aspect: aspect, angle: angle)
        }

        var isValid: Bool {
            (0...1).contains(y) && (-8...4).contains(fraction) && (1...1024).contains(width)
                && (0.25...8).contains(aspect) && (-15...15).contains(angle)
        }
    }

    enum Edge { case left, right }

    struct Layout {
        let rect: CGRect
        let angle: CGFloat

        func entering(at edge: Edge, in size: CGSize, elapsed: TimeInterval) -> CGRect {
            let t = min(1, max(0, elapsed / 0.10))
            guard t < 1 else { return rect }
            let radians = angle * .pi / 180
            let halfExtent = (abs(cos(radians)) * rect.width + abs(sin(radians)) * rect.height) / 2
            let outside = edge == .left ? -halfExtent : size.width + halfExtent
            let distance = edge == .left ? min(0, outside - rect.midX) : max(0, outside - rect.midX)
            return rect.offsetBy(dx: distance * (1 - t) * (1 - t), dy: 0)
        }
    }

    struct Motion: Equatable {
        let from: Pose
        let startedAt: TimeInterval
        let duration: TimeInterval
    }

    let id: UUID
    var pose: Pose
    var image: Data?
    var releasedAt: TimeInterval?
    var motion: Motion? = nil
    var items: [Item] = []

    func layoutForStackItem(_ index: Int, in base: Layout) -> Layout {
        Self.stackLayout(for: index, in: base)
    }

    static func stackLayout(for index: Int, in base: Layout) -> Layout {
        let depth = CGFloat(min(index, maxStackItems - 1))
        let spread = min(1, depth / 4)
        let scale = 1 - spread * 0.09
        let side: CGFloat = index.isMultiple(of: 2) ? -1 : 1
        let width = base.rect.width * scale
        let height = base.rect.height * scale
        let x = base.rect.midX + side * base.rect.width * spread * 0.14
        let y = base.rect.midY + base.rect.width * (spread * 0.10 + depth * 0.006)
        return Layout(rect: CGRect(x: x - width / 2, y: y - height / 2, width: width, height: height),
                      angle: base.angle + side * spread * 9)
    }

    mutating func receivePose(_ target: Pose, releasedAt: TimeInterval?, at time: TimeInterval) {
        if target != pose {
            let interval = motion.map { time - $0.startedAt } ?? 1.0 / 30
            let duration = min(0.14, max(0.075, interval * 1.35))
            motion = Motion(from: pose(at: time), startedAt: time, duration: duration)
            pose = target
        }
        self.releasedAt = releasedAt
    }

    private func pose(at time: TimeInterval) -> Pose {
        guard let motion else { return pose }
        let t = CGFloat(min(1, max(0, (time - motion.startedAt) / motion.duration)))
        let fraction = 1 - (1 - t) * (1 - t)
        func mix(_ previous: CGFloat, _ next: CGFloat) -> CGFloat { previous + (next - previous) * fraction }
        return Pose(y: mix(motion.from.y, pose.y), fraction: mix(motion.from.fraction, pose.fraction),
                    width: mix(motion.from.width, pose.width), aspect: mix(motion.from.aspect, pose.aspect),
                    angle: mix(motion.from.angle, pose.angle))
    }

    func layout(in size: CGSize, at edge: Edge, receiving: Bool, time: TimeInterval, animate: Bool,
                previewSize: CGSize? = nil, dragAngle: CGFloat? = nil, holdReleasePose: Bool = false) -> Layout {
        let pose = pose(at: time)
        let width = previewSize?.width ?? min(pose.width, min(size.width, size.height) * 0.7)
        let height = previewSize?.height ?? width / pose.aspect
        let elapsed = holdReleasePose ? 0 : max(0, time - (releasedAt ?? time))
        let progress = min(1, elapsed / 0.14)
        let fraction = pose.fraction + (0.5 - pose.fraction) * progress
        let visible = receiving ? fraction : 1 - fraction
        let offset = (visible - 0.5) * width
        let motion = animate ? min(1, elapsed / 0.23) : 0
        let sway = CGFloat(sin(elapsed * 4.5)) * motion
        let x = (edge == .left ? offset : size.width - offset) + width * 0.055 * sway
        let y = size.height * pose.y + width * 0.035 * CGFloat(sin(elapsed * 3.7)) * motion
        let angle = (dragAngle ?? pose.angle) * (1 - progress) + 5 * sway
        return Layout(rect: CGRect(x: x - width / 2, y: y - height / 2, width: width, height: height),
                      angle: animate ? angle : 0)
    }

    static let pixelLimit = 640
    static let legacyPixelLimit = 320
    static let imageLimit = 96 * 1024

    static func thumbnail(at url: URL, pixelLimit: Int, byteLimit: Int = Self.imageLimit, preserveAlpha: Bool = false) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: pixelLimit
              ] as CFDictionary) else { return nil }
        return preserveAlpha ? artwork(of: image, pixelLimit: pixelLimit, byteLimit: byteLimit)
            : jpeg(of: image, pixelLimit: pixelLimit, byteLimit: byteLimit)
    }

    static func pdfThumbnail(_ document: CGPDFDocument?, pixelLimit: Int) -> CGImage? {
        guard let page = document?.page(at: 1) else { return nil }
        let crop = page.getBoxRect(.cropBox)
        let rotated = page.rotationAngle % 180 != 0
        let width = rotated ? crop.height : crop.width
        let height = rotated ? crop.width : crop.height
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        let scale = CGFloat(pixelLimit) / max(width, height)
        let outputWidth = max(1, Int((width * scale).rounded()))
        let outputHeight = max(1, Int((height * scale).rounded()))
        guard let context = CGContext(data: nil, width: outputWidth, height: outputHeight, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: CGFloat(outputWidth), height: CGFloat(outputHeight))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(rect)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: rect, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        return context.makeImage()
    }

    static func jpeg(of image: CGImage, pixelLimit: Int = Self.pixelLimit, byteLimit: Int = Self.imageLimit) -> Data? {
        let scale = min(1, CGFloat(pixelLimit) / CGFloat(max(image.width, image.height)))
        let width = max(1, Int(CGFloat(image.width) * scale))
        let height = max(1, Int(CGFloat(image.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(gray: 0.12, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let thumbnail = context.makeImage() else { return nil }
        // Bound the preview message even when a high-resolution thumbnail is noisy.
        for quality in [0.76, 0.54, 0.34, 0.18] {
            let data = NSMutableData()
            guard let encoder = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(encoder, thumbnail, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            if CGImageDestinationFinalize(encoder), data.length <= byteLimit { return data as Data }
        }
        return nil
    }

    static func hasAlpha(_ image: CGImage) -> Bool {
        [.first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly].contains(image.alphaInfo)
    }

    static func artwork(of image: CGImage, pixelLimit: Int, byteLimit: Int = Self.imageLimit) -> Data? {
        guard hasAlpha(image) else { return jpeg(of: image, pixelLimit: pixelLimit, byteLimit: byteLimit) }
        var side = min(pixelLimit, max(image.width, image.height))
        while side > 0 {
            let scale = CGFloat(side) / CGFloat(max(image.width, image.height))
            let width = max(1, Int(CGFloat(image.width) * scale))
            let height = max(1, Int(CGFloat(image.height) * scale))
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            let data = NSMutableData()
            guard let bitmap = context.makeImage(),
                  let encoder = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(encoder, bitmap, nil)
            if CGImageDestinationFinalize(encoder), data.length <= byteLimit { return data as Data }
            side /= 2
        }
        return nil
    }

    static func decode(_ data: Data?, pixelLimit: Int = Self.pixelLimit, byteLimit: Int = Self.imageLimit) -> CGImage? {
        guard let data, data.count <= byteLimit, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...pixelLimit).contains(width), (1...pixelLimit).contains(height) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}

#if os(macOS)
extension PortalFilePreview {
    static func moviePoster(at url: URL, pixelLimit: Int) async -> Data? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: pixelLimit, height: pixelLimit)
        // A short way into the clip avoids many opening fades. Tiny clips can use their first frame.
        if let duration = try? await asset.load(.duration).seconds, duration.isFinite, duration > 0 {
            let time = CMTime(seconds: min(1, duration * 0.1), preferredTimescale: 600)
            if let frame = try? await generator.image(at: time).image {
                return jpeg(of: frame, pixelLimit: pixelLimit)
            }
        }
        guard !Task.isCancelled else { return nil }
        if let frame = try? await generator.image(at: .zero).image {
            return jpeg(of: frame, pixelLimit: pixelLimit)
        }
        guard !Task.isCancelled else { return nil }
        let request = QLThumbnailGenerator.Request(fileAt: url, size: generator.maximumSize,
                                                   scale: 1, representationTypes: .thumbnail)
        guard let thumbnail = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request),
              thumbnail.type == .thumbnail else { return nil }
        return jpeg(of: thumbnail.cgImage, pixelLimit: pixelLimit)
    }
}
#elseif os(iOS)
extension PortalFilePreview {
    @MainActor
    static func documentIcon(named name: String, contentType: UTType? = nil) -> UIImage? {
        let ext = (name as NSString).pathExtension
        let type = contentType ?? UTType(filenameExtension: ext) ?? .data
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("File").appendingPathExtension(ext)
        let document = UIDocumentInteractionController(url: url)
        document.uti = type.identifier
        return document.icons.last
    }

    @MainActor
    static func systemDocumentIcon(at url: URL, contentType: UTType, scale: CGFloat) async -> UIImage? {
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 176, height: 176),
                                                   scale: scale, representationTypes: .icon)
        request.contentType = contentType
        request.iconMode = true
        let icon = await withCheckedContinuation { continuation in
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, _ in
                continuation.resume(returning: representation?.uiImage)
            }
        }
        let kind: DocumentArtwork = url.pathExtension.lowercased() == "torrent" ? .torrentIcon : .systemIcon
        if let icon, let bitmap = icon.cgImage, isUsableDocumentArtwork(bitmap, as: kind) { return icon }
        let document = UIDocumentInteractionController(url: url)
        document.uti = contentType.identifier
        return document.icons.last
    }

    enum DocumentArtwork { case systemIcon, torrentIcon, torrentContent }

    static func isUsableDocumentArtwork(_ source: CGImage, as kind: DocumentArtwork) -> Bool {
        let side = 24
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        return pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                          bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                              | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(source, in: CGRect(x: 0, y: 0, width: side, height: side))
            let samples = stride(from: 0, to: bytes.count, by: 4)
            let visible = samples.count { bytes[$0 + 3] >= 24 }
            let coverage = Double(visible) / Double(side * side)
            guard coverage > 0.02 else { return false }
            if kind == .systemIcon { return coverage < 0.8 }

            // A torrent provider may return a translucent rectangle even as a content thumbnail.
            let solid = samples.filter { bytes[$0 + 3] >= 224 }
            guard solid.count > side * side / 50 else { return false }
            if coverage < 0.8 { return true }
            guard kind == .torrentContent, let first = solid.first else { return false }
            // Full-bleed content is valid. Reject the flat, neutral full-canvas placeholder.
            return solid.contains { offset in
                let red = Int(bytes[offset]), green = Int(bytes[offset + 1]), blue = Int(bytes[offset + 2])
                return max(red, green, blue) - min(red, green, blue) > 16 ||
                    abs(red - Int(bytes[first])) > 16 ||
                    abs(green - Int(bytes[first + 1])) > 16 ||
                    abs(blue - Int(bytes[first + 2])) > 16
            }
        }
    }
}
#endif
