import AppKit
import Combine
import CoreImage.CIFilterBuiltins
import MetalKit
import OSLog
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

private enum EdgeHover {
    static let cutoff: CGFloat = 200
    private static let fullStrength: CGFloat = 12
    private static let cornerClearance: CGFloat = 20
    private static let minimumDropPull = 0.18
    static let dropWidth = cutoff - (cutoff - fullStrength) * CGFloat(PortalAppearance.approachStart)

    static func pull(at distance: CGFloat?) -> Double {
        guard let distance, distance >= 0 else { return 0 }
        return 1 - min(1, max(0, Double((distance - fullStrength) / (cutoff - fullStrength))))
    }

    static func verticalPull(at distance: CGFloat) -> Double {
        let t = min(1, max(0, Double((distance - cornerClearance) / (cutoff - cornerClearance))))
        return t * t * (3 - 2 * t)
    }

    static func dropPull(at point: CGPoint, on screen: CGRect) -> Double {
        let verticalDistance = min(point.y - screen.minY, screen.maxY - point.y)
        return max(minimumDropPull, pull(at: screen.maxX - point.x) * verticalPull(at: verticalDistance))
    }
}

private final class EffectPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class TransferStackDragView: NSView {
    var grab: (CGPoint, TimeInterval) -> Void = { _, _ in }
    var move: (CGPoint, TimeInterval) -> Void = { _, _ in }
    var release: (CGPoint, TimeInterval) -> Void = { _, _ in }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { grab(screenPoint(for: event), event.timestamp) }
    override func mouseDragged(with event: NSEvent) { move(screenPoint(for: event), event.timestamp) }
    override func mouseUp(with event: NSEvent) { release(screenPoint(for: event), event.timestamp) }

    private func screenPoint(for event: NSEvent) -> CGPoint {
        window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
    }
}

private final class TransferFailurePanel: NSPanel {
    init(message: String, detail: String) {
        super.init(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        title = "Portal"
        level = .floating
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false

        let heading = NSTextField(wrappingLabelWithString: message)
        heading.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        let explanation = NSTextField(wrappingLabelWithString: detail)
        let closeButton = NSButton(title: "Close", target: self, action: #selector(performClose(_:)))
        closeButton.keyEquivalent = "\r"

        let labels = NSStackView(views: [heading, explanation])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 6
        for label in [heading, explanation] {
            label.preferredMaxLayoutWidth = 360
            label.widthAnchor.constraint(equalToConstant: 360).isActive = true
        }
        let content = NSStackView(views: [labels, closeButton])
        content.orientation = .vertical
        content.alignment = .trailing
        content.spacing = 16
        let size = content.fittingSize
        let container = NSView()
        container.addSubview(content)
        content.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
            content.topAnchor.constraint(equalTo: container.topAnchor, constant: 18),
            content.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -18)
        ])
        contentView = container
        setContentSize(NSSize(width: size.width + 40, height: size.height + 36))
        center()
    }

    required init?(coder: NSCoder) { nil }
}

private final class PortalMetalView: NSView {
    private let metalLayer = CAMetalLayer()
    private let renderQueue = DispatchQueue(label: "local.portal-edge.render", qos: .userInteractive)
    private var drawing = false

    var drawableSize: CGSize {
        get { metalLayer.drawableSize }
        set { metalLayer.drawableSize = newValue }
    }

    init(device: MTLDevice) {
        super.init(frame: .zero)
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.isOpaque = false
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        autoresizingMask = [.width, .height]
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    override func makeBackingLayer() -> CALayer { metalLayer }

    func submit(_ draw: @escaping @Sendable (any CAMetalDrawable) -> Void) {
        guard !drawing else { return }
        drawing = true
        let layer = metalLayer
        // A busy drawable pool can block here. Never wait for it on AppKit's event thread.
        renderQueue.async { [weak self] in
            autoreleasepool {
                if let drawable = layer.nextDrawable() { draw(drawable) }
            }
            DispatchQueue.main.async { [weak self] in self?.drawing = false }
        }
    }
}

private enum DroppedFiles {
    case urls([URL])
    case promises([NSFilePromiseReceiver])

    var canTransfer: Bool {
        switch self {
        case let .urls(urls):
            return !urls.contains { url in
                url.hasDirectoryPath || (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            }
        case let .promises(promises):
            return !promises.contains { promise in
                promise.fileTypes.contains { UTType($0)?.conforms(to: .directory) == true }
            }
        }
    }
}

private final class FileDropView: NSView {
    private static let log = Logger(subsystem: "local.portal-edge.preview", category: "DragAndDrop")
    nonisolated private static let legacyFiles = NSPasteboard.PasteboardType("NSFilenamesPboardType")
    static let acceptedTypes = [.fileURL, legacyFiles]
        + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }

    var canDrop: () -> Bool = { false }
    var requestSetup: () -> Bool = { false }
    var canPreview: () -> Bool = { false }
    var drop: (DroppedFiles, CGPoint?, Int) -> Bool = { _, _, _ in false }
    private(set) var previewSource: (sequence: Int, pasteboard: NSPasteboard)?
    private(set) var isTargeted = false
    private(set) var didFinishDrop = false
    private(set) var preparedDrop: (sequence: Int, startedAt: CFTimeInterval)?
    var isPreparingDrop: Bool { preparedDrop != nil }
    private var finishedSequence: Int?
    private(set) var activeSequence: Int?
    private var dragEligibility: (sequence: Int, changeCount: Int, acceptsFiles: Bool)?
    // Native callbacks can arrive after the visual handoff timed out and reset the view.
    private(set) var lastMouseUp: (sequence: Int, point: CGPoint, inside: Bool)?

    func recordMouseUp(at point: CGPoint, inside: Bool) {
        guard let sequence = activeSequence else { return }
        lastMouseUp = (sequence, point, inside)
        if !inside { preparedDrop = nil }
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        Self.log.notice("Entered drop view, drag \(sender.draggingSequenceNumber), source operation \(sender.draggingSourceOperationMask.rawValue)")
        return draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let sequence = sender.draggingSequenceNumber
        guard sequence != finishedSequence else { return [] }
        if let release = lastMouseUp, release.sequence == sequence, !release.inside { return [] }
        if activeSequence != sequence { preparedDrop = nil }
        activeSequence = sequence
        let sourceOperation = canDrop() ? operation(for: sender) : []
        let supportedOperation = !sourceOperation.isEmpty && acceptsDraggedFiles(sender) ? sourceOperation : []
        isTargeted = !supportedOperation.isEmpty
        if isTargeted, canPreview(), previewSource?.sequence != sequence {
            previewSource = (sequence, sender.draggingPasteboard)
        }
        return supportedOperation
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        if let sender {
            guard sender.draggingSequenceNumber == activeSequence else { return }
            Self.log.notice("Exited drop view, drag \(sender.draggingSequenceNumber)")
        }
        isTargeted = false
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        let sequence = sender.draggingSequenceNumber
        if sequence == activeSequence { isTargeted = false }
        guard sequence == activeSequence || sequence == finishedSequence else { return }
        Self.log.notice("AppKit ended drag \(sequence)")
    }

    override func wantsPeriodicDraggingUpdates() -> Bool { false }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let sequence = sender.draggingSequenceNumber
        let canAccept = !draggingUpdated(sender).isEmpty
        let accepted = canAccept && !requestSetup()
        preparedDrop = accepted ? (sequence, CACurrentMediaTime()) : nil
        didFinishDrop = !accepted
        if accepted { sender.animatesToDestination = false }
        let position = window?.convertPoint(toScreen: sender.draggingLocation)
        Self.log.notice("Prepared drag \(sequence), accepted \(accepted), position \(String(describing: position), privacy: .public)")
        return accepted
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let sequence = sender.draggingSequenceNumber
        guard preparedDrop?.sequence == sequence else { return false }
        preparedDrop = nil
        isTargeted = false
        didFinishDrop = true
        finishedSequence = sequence
        guard let payload = payload(from: sender.draggingPasteboard) else {
            Self.log.error("Drag \(sequence) was released without a supported file payload")
            return false
        }
        let position = window?.convertPoint(toScreen: sender.draggingLocation)
        let accepted = drop(payload, position, sequence)
        Self.log.notice("Performed drag \(sequence), accepted \(accepted), position \(String(describing: position), privacy: .public)")
        return accepted
    }

    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) {
        guard let sequence = sender?.draggingSequenceNumber ?? finishedSequence, sequence == finishedSequence else { return }
        Self.log.notice("AppKit concluded drag \(sequence)")
    }

    func reset() {
        isTargeted = false
        didFinishDrop = false
        preparedDrop = nil
        activeSequence = nil
        previewSource = nil
        dragEligibility = nil
    }

    nonisolated static func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !urls.isEmpty { return urls }
        let paths = pasteboard.propertyList(forType: legacyFiles) as? [String] ?? []
        if !paths.isEmpty { return paths.map { URL(fileURLWithPath: $0) } }
        if let url = pasteboard.string(forType: .fileURL).flatMap(URL.init(string:)), url.isFileURL { return [url] }
        return []
    }

    private func operation(for sender: any NSDraggingInfo) -> NSDragOperation {
        let source = sender.draggingSourceOperationMask
        if source.contains(.copy) { return .copy }
        return source.contains(.generic) ? .generic : []
    }

    private func payload(from pasteboard: NSPasteboard) -> DroppedFiles? {
        guard let files = draggedFiles(from: pasteboard), files.canTransfer else { return nil }
        return files
    }

    private func acceptsDraggedFiles(_ sender: any NSDraggingInfo) -> Bool {
        let pasteboard = sender.draggingPasteboard
        let sequence = sender.draggingSequenceNumber
        let changeCount = pasteboard.changeCount
        if let cached = dragEligibility, cached.sequence == sequence, cached.changeCount == changeCount {
            return cached.acceptsFiles
        }
        // Some sources provide their file data lazily. Recheck when it becomes available.
        guard let files = draggedFiles(from: pasteboard) else { return true }
        let acceptsFiles = files.canTransfer
        dragEligibility = (sequence, changeCount, acceptsFiles)
        return acceptsFiles
    }

    private func draggedFiles(from pasteboard: NSPasteboard) -> DroppedFiles? {
        let urls = Self.fileURLs(from: pasteboard)
        if !urls.isEmpty { return .urls(urls) }
        let promises = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] ?? []
        return promises.isEmpty ? nil : .promises(promises)
    }
}

@MainActor
private final class FilePromiseDelivery {
    private let queue = OperationQueue()
    private var receipt: CheckedContinuation<[URL], Error>?
    private var timeout: Task<Void, Never>?
    private var remaining = 0
    private var files: [URL] = []

    func receive(_ promises: [NSFilePromiseReceiver], in folder: URL) async throws -> [URL] {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { receipt in
                self.receipt = receipt
                for promise in promises {
                    promise.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: queue) { [weak self] url, error in
                        Task { @MainActor in self?.received(url, error: error) }
                    }
                    remaining += max(1, promise.fileNames.count)
                }
                timeout = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(30)) } catch { return }
                    self?.finish(.failure(FileTransferError.readFailed))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.queue.cancelAllOperations()
                self?.finish(.failure(CancellationError()))
            }
        }
    }

    private func received(_ url: URL, error: Error?) {
        guard receipt != nil else { return }
        if let error { finish(.failure(error)); return }
        files.append(url)
        remaining -= 1
        if remaining == 0 { finish(.success(files)) }
    }

    private func finish(_ result: Result<[URL], Error>) {
        timeout?.cancel()
        timeout = nil
        let receipt = receipt
        self.receipt = nil
        receipt?.resume(with: result)
    }
}

private final class PortalStatusSurface: NSView {
    // Opening focuses the surface, while Tab navigation stays on the controls.
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.initialFirstResponder = self
    }

    override func keyDown(with event: NSEvent) {
        interpretKeyEvents([event])
    }

    override func insertTab(_ sender: Any?) {
        window?.selectNextKeyView(self)
    }

    override func insertBacktab(_ sender: Any?) {
        window?.selectPreviousKeyView(self)
    }
}

@MainActor
private final class PortalStatusContent: NSViewController {
    private let heading = NSTextField(wrappingLabelWithString: "")
    private let instructions = NSTextField(labelWithString: "Follow instructions on your iPhone")
    private let issueLabel = NSTextField(wrappingLabelWithString: "")
    private let transferLabel = NSTextField(wrappingLabelWithString: "")
    private let queueLabel = NSTextField(wrappingLabelWithString: "")
    private let clipboardLabel = NSTextField(wrappingLabelWithString: "")
    private let stopButton: NSButton
    private let retryButton: NSButton
    private let cancelButton: NSButton
    private let forgetButton: NSButton
    private let notificationsButton: NSButton
    private let quitButton = NSButton(title: "Quit Portal", target: NSApp, action: #selector(NSApplication.terminate(_:)))
    private let stack = NSStackView()
    private let details = NSStackView()
    var dismiss: (() -> Void)?

    init(target: AnyObject, stop: Selector, retry: Selector, cancel: Selector, forget: Selector, notifications: Selector) {
        stopButton = NSButton(title: "Stop Transfer", target: target, action: stop)
        retryButton = NSButton(title: "Retry Transfer…", target: target, action: retry)
        cancelButton = NSButton(title: "Cancel Queued Transfers", target: target, action: cancel)
        forgetButton = NSButton(title: "Forget iPhone", target: target, action: forget)
        notificationsButton = NSButton(title: "Set Up iPhone Notifications…", target: target, action: notifications)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let content = PortalStatusSurface()
        let width: CGFloat = 280
        let inset: CGFloat = 16
        heading.font = .systemFont(ofSize: 22, weight: .semibold)
        heading.textColor = .labelColor
        heading.alignment = .center
        instructions.alignment = .center
        for button in [notificationsButton, forgetButton, quitButton] {
            if #available(macOS 26.0, *) {
                button.bezelStyle = .glass
                button.borderShape = .capsule
            } else {
                button.bezelStyle = .push
            }
        }
        quitButton.keyEquivalent = "q"
        quitButton.keyEquivalentModifierMask = .command

        for label in [instructions, issueLabel, transferLabel, queueLabel, clipboardLabel] {
            label.textColor = .secondaryLabelColor
            label.preferredMaxLayoutWidth = width - 2 * inset
        }
        heading.preferredMaxLayoutWidth = width - 2 * inset

        let headline = NSStackView(views: [heading, instructions])
        headline.orientation = .vertical
        headline.alignment = .centerX
        headline.spacing = 4

        details.orientation = .vertical
        details.alignment = .leading
        details.spacing = 8
        for item in [issueLabel, transferLabel, stopButton, queueLabel, retryButton, cancelButton, clipboardLabel] {
            details.addArrangedSubview(item)
        }

        let actions = NSStackView(views: [forgetButton, quitButton])
        actions.alignment = .centerY
        actions.spacing = 8

        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 16
        stack.edgeInsets = NSEdgeInsets(top: inset, left: inset, bottom: 24, right: inset)
        for group in [headline, details, notificationsButton, actions] {
            stack.addArrangedSubview(group)
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.widthAnchor.constraint(equalToConstant: width),
            details.widthAnchor.constraint(equalToConstant: width - 2 * inset),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])
        view = content
    }

    func update(heading title: String, showsInstructions: Bool, isPaired: Bool, issue: String?, transfer: String?, queue: String?,
                clipboard: String?, canStop: Bool, canRetry: Bool, canCancel: Bool) -> NSSize {
        _ = view
        heading.stringValue = title
        instructions.isHidden = !showsInstructions
        forgetButton.isHidden = !isPaired
        notificationsButton.isHidden = !isPaired
        stopButton.isHidden = !canStop
        retryButton.isHidden = !canRetry
        cancelButton.isHidden = !canCancel
        for (label, text) in [(issueLabel, issue), (transferLabel, transfer), (queueLabel, queue),
                              (clipboardLabel, clipboard)] {
            label.stringValue = text ?? ""
            label.isHidden = text == nil
        }
        details.isHidden = details.arrangedSubviews.allSatisfy(\.isHidden)
        return stack.fittingSize
    }

    override func cancelOperation(_ sender: Any?) {
        dismiss?()
    }
}

@MainActor
private final class EdgePortal: NSObject, NSApplicationDelegate {
    private struct Preview {
        let startedAt: CFTimeInterval
        let direction: PortalDirection
    }

    private struct DropRelease {
        let time: CFTimeInterval
        var pointer: CGPoint
        var fromEvent: Bool
        let wasTargeted: Bool
        let sequence: Int?
        var loggedMovement = false
    }

    private struct DragPreviewFile {
        let url: URL?
        var item: PortalFilePreview.Item

        init(url: URL, isPhoto: Bool) {
            self.url = url
            item = PortalFilePreview.Item(id: UUID(), name: url.lastPathComponent, isPhoto: isPhoto)
        }

        init(promisedType: UTType) {
            url = nil
            // AppKit supplies actual names only after accepting the promises.
            let name = promisedType.preferredFilenameExtension.map { "File." + $0 } ?? "File"
            item = PortalFilePreview.Item(id: UUID(), name: name,
                                          isPhoto: promisedType.conforms(to: .image) || PortalFilePreview.isVideo(promisedType))
        }
    }

    nonisolated private static func inspectDragFiles(_ source: @escaping @Sendable () -> [DragPreviewFile]?) async -> [DragPreviewFile]? {
        let inspection = Task.detached(priority: .userInitiated, operation: source)
        return await withTaskCancellationHandler {
            await inspection.value
        } onCancel: {
            inspection.cancel()
        }
    }

    nonisolated private static func hoverFiles(on board: NSPasteboard) -> [DragPreviewFile]? {
        let urls = FileDropView.fileURLs(from: board)
        if !urls.isEmpty { return classifyDragFiles(urls) }
        let promises = board.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] ?? []
        guard !promises.isEmpty else { return nil }
        var files: [DragPreviewFile] = []
        for promise in promises {
            // A Files/Photos route lasts for the whole drag. An untyped promise could still
            // materialize as a photo, so wait for a specific type before selecting either tab.
            guard !promise.fileTypes.isEmpty else { return nil }
            for identifier in promise.fileTypes {
                guard let type = UTType(identifier), type != .data, type != .item, type != .content,
                      type != .fileURL else { return nil }
                if type.conforms(to: .directory) { return [] }
                files.append(DragPreviewFile(promisedType: type))
            }
        }
        return files
    }

    nonisolated private static func classifyDragFiles(_ urls: [URL]) -> [DragPreviewFile] {
        var result: [DragPreviewFile] = []
        for url in urls {
            guard !Task.isCancelled, !url.hasDirectoryPath else { return [] }
            // Advertise named media and documents before a File Provider materializes any bytes.
            // For an untyped file preserve the content check used for extensionless local images.
            let ext = url.pathExtension.lowercased()
            let type = UTType(filenameExtension: ext)
            let googleDocument = ["gdoc", "gsheet", "gslides", "gdraw", "gform", "gmap", "gsite"].contains(ext)
            let untyped = !googleDocument && (type == nil || type?.isDynamic == true || type == .data)
            let isPhoto = PortalFilePreview.photosMediaType(named: url.lastPathComponent) != nil
                || (untyped && PortalFilePreview.imageType(at: url, named: url.lastPathComponent) != nil)
            result.append(DragPreviewFile(url: url, isPhoto: isPhoto))
        }
        return result
    }

    // Hover and drop may overlap. Keep the in-flight decode with this drag even if AppKit hides its panel.
    @MainActor private final class DragArtwork {
        private var jobs: [URL: Task<Data?, Never>] = [:]

        func image(for url: URL, pixelLimit: Int, priority: TaskPriority) async -> Data? {
            if let job = jobs[url] { return await job.value }
            let job = Task<Data?, Never>.detached(priority: priority) {
                let type = UTType(filenameExtension: url.pathExtension) ?? .data
                let bitmap: Data?
                if type.conforms(to: .movie) || type.conforms(to: .video) {
                    bitmap = await PortalFilePreview.moviePoster(at: url, pixelLimit: pixelLimit)
                } else {
                    bitmap = PortalFilePreview.thumbnail(at: url, pixelLimit: pixelLimit, preserveAlpha: true)
                }
                if let bitmap { return bitmap }
                guard !Task.isCancelled else { return nil }
                return await MainActor.run {
                    let icon = NSWorkspace.shared.icon(for: type)
                    var bounds = CGRect(x: 0, y: 0, width: 128, height: 128)
                    return icon.cgImage(forProposedRect: &bounds, context: nil, hints: nil).flatMap {
                        PortalFilePreview.artwork(of: $0, pixelLimit: 128)
                    }
                }
            }
            jobs[url] = job
            return await job.value
        }

        deinit { for job in jobs.values { job.cancel() } }
    }

    private final class PreviewCard {
        let layer = CALayer()
        let imageLayer = CALayer()
        var data: Data?
        var transparent = false
        var readyAt: TimeInterval

        init(at time: TimeInterval) {
            readyAt = time
            imageLayer.contentsGravity = .resizeAspectFill
            imageLayer.masksToBounds = true
            layer.addSublayer(imageLayer)
        }
    }

    private struct PreviewCardFrame {
        let id: UUID
        let data: Data?
        var layout: PortalFilePreview.Layout
        var fallbackSymbol: String? = nil
        var filename: String? = nil
        var arrivalScale: CGFloat? = nil
        var opacity: Double = 1
        var isOutgoing = false
    }

    private struct StackGrab {
        private struct Sample {
            let point: CGPoint
            let time: TimeInterval
        }

        let origin: CGPoint
        let layoutTime: TimeInterval
        private(set) var pointer: CGPoint
        var releasedAt: TimeInterval?
        private var samples: [Sample]

        init(pointer: CGPoint, layoutTime: TimeInterval, timestamp: TimeInterval) {
            origin = pointer
            self.pointer = pointer
            self.layoutTime = layoutTime
            samples = [Sample(point: pointer, time: timestamp)]
        }

        var offset: CGPoint { CGPoint(x: pointer.x - origin.x, y: origin.y - pointer.y) }

        mutating func move(to point: CGPoint, at time: TimeInterval) {
            guard point != pointer else { return }
            pointer = point
            samples.append(Sample(point: point, time: time))
            while samples.count > 2, samples[1].time < time - 0.10 { samples.removeFirst() }
        }

        func releaseVelocity(at time: TimeInterval) -> CGPoint {
            guard let last = samples.last else { return .zero }
            // Keep a short flick responsive even if it followed a longer, slower drag.
            let earliest = last.time - 0.10
            var near = last
            var distance = 200.0
            for far in samples.dropLast().reversed() {
                let interval = near.time - far.time
                guard interval > 0 else { continue }
                let dx = near.point.x - far.point.x
                let dy = near.point.y - far.point.y
                let length = hypot(dx, dy)
                let fraction = min(1, (near.time - earliest) / interval, distance / length)
                near = Sample(point: CGPoint(x: near.point.x - dx * fraction, y: near.point.y - dy * fraction),
                              time: near.time - interval * fraction)
                distance -= length
                if fraction < 1 || near.time <= earliest || distance <= 0 { break }
            }
            let duration = last.time - near.time
            guard duration > 0 else { return .zero }
            let freshness = min(1, max(0, (0.13 - (time - last.time)) / 0.08))
            return CGPoint(x: (last.point.x - near.point.x) / duration * freshness,
                           y: (near.point.y - last.point.y) / duration * freshness)
        }
    }

    private struct StackFlight {
        let cards: [PreviewCardFrame]
        let startedAt: TimeInterval
        let duration: TimeInterval
        let retracted: Bool
        let opensPortal: Bool
        private let travel: CGPoint
        private let reaches: [CGFloat]
        private let sides: [CGFloat]

        init(cards: [PreviewCardFrame], startedAt: TimeInterval, duration: TimeInterval,
             travel: CGPoint, retracted: Bool, opensPortal: Bool = false) {
            self.cards = cards
            self.startedAt = startedAt
            self.duration = duration
            self.retracted = retracted
            self.opensPortal = opensPortal
            self.travel = travel
            if retracted, cards.count > 1, travel != .zero {
                reaches = Self.spread(count: cards.count, from: 0, to: 1)
                sides = Self.spread(count: cards.count, from: -0.20, to: 0.20)
            } else {
                reaches = Array(repeating: 0.5, count: cards.count)
                sides = Array(repeating: 0, count: cards.count)
            }
        }

        func frames(at now: TimeInterval) -> [PreviewCardFrame] {
            let t = CGFloat(max(0, (now - startedAt) / duration))
            guard t < 1 else { return [] }
            let fadeStart: CGFloat = retracted ? 0.13 : 0.18
            return cards.enumerated().compactMap { index, original in
                var card = original
                let reach = reaches[index]
                let coast = 0.12 + 0.34 * reach
                let brake = 0.17 + 0.26 * reach
                let fadeEnd = retracted && travel != .zero ? coast + brake : 1
                guard t < fadeEnd else { return nil }
                let u = min(1, max(0, (t - coast) / brake))
                let speedLoss = 0.68 - 0.16 * reach
                // Integrate the smoothstep slowdown until the fade completes at nonzero velocity.
                let distance = retracted ? t - brake * speedLoss * u * u * u * (1 - 0.5 * u) : t * t
                let side = sides[index] * distance * distance
                card.layout = .init(rect: card.layout.rect.offsetBy(dx: travel.x * distance - travel.y * side,
                                                                    dy: travel.y * distance + travel.x * side),
                                    angle: card.layout.angle)
                let fade = min(1, max(0, (t - fadeStart) / (fadeEnd - fadeStart)))
                card.opacity *= 1 - fade * fade * (retracted ? 3 - 2 * fade : 1)
                return card
            }
        }

        private static func spread(count: Int, from lower: CGFloat, to upper: CGFloat) -> [CGFloat] {
            // Spread even two cards apart, with a fresh order and jitter on each throw.
            (0..<count).map { index in
                let sample = (CGFloat(index) + .random(in: -0.27...0.27)) / CGFloat(count - 1)
                return lower + (upper - lower) * min(1, max(0, sample))
            }.shuffled()
        }
    }

    private struct ClipboardArrival {
        static let maximumBend: CGFloat = 125
        let id: UUID
        let destination: CGPoint?

        func sample(from origin: PortalFilePreview.Layout, elapsed: TimeInterval)
            -> (layout: PortalFilePreview.Layout, scale: CGFloat, opacity: Double)? {
            let duration = destination == nil ? 0.20 : 0.56
            guard elapsed < duration else { return nil }
            let t = CGFloat(max(0, elapsed) / duration)
            guard let destination else { return (origin, 1, 1 - t * t * (3 - 2 * t)) }
            let travel = min(1, t / 0.83)
            let p = travel * travel * (3 - 2 * travel)
            let start = CGPoint(x: origin.rect.midX, y: origin.rect.midY)
            let dx = destination.x - start.x, dy = destination.y - start.y
            let bend = min(Self.maximumBend, hypot(dx, dy) * 0.19)
            let control = CGPoint(x: start.x + dx * 0.60 - bend, y: start.y + dy * 0.16)
            let x = 2 * (1 - p) * p * (control.x - start.x) + p * p * dx
            let y = 2 * (1 - p) * p * (control.y - start.y) + p * p * dy
            let layout = PortalFilePreview.Layout(rect: origin.rect.offsetBy(dx: x, dy: y), angle: origin.angle * (1 - p))
            // Arrive at readable menu-glyph size before fading into the actual icon.
            let finalScale = min(1, 17 / max(1, max(origin.rect.width, origin.rect.height)))
            let fade = min(1, max(0, (t - 0.83) / 0.17))
            return (layout, 1 - (1 - finalScale) * p, 1 - fade * fade * (3 - 2 * fade))
        }
    }

    private enum RipplePresentation: Equatable, Sendable {
        case hidden
        case priming(UUID)
        case ready
        case restoring(UUID)
        case clearing(UUID)
    }

    private static let ripplePreference = "desktopRippleEnabled"
    private static let rippleLog = Logger(subsystem: "local.portal-edge.preview", category: "RipplePresentation")
    private static let transferLog = Logger(subsystem: "local.portal-edge.preview", category: "FileTransfer")
    private static let dropHandoffTime: TimeInterval = 0.75
    private static let targetedDropHandoffTime: TimeInterval = 2
    private static let queuedPreviewDuration: TimeInterval = 30
    private var screenRect: CGRect = .zero
    private let trialDragView = TransferStackDragView()
    private var trialHitPanel: EffectPanel!
    private var trialHosting: NSHostingView<MacPortalTrialView>?
    private var trialPreviewHosting: NSHostingView<MacPortalTrialPreview>?
    private var incomingTrialStartedAt: TimeInterval?
    private var tutorial: MacPortalTrial?
    private var trialGrip: (pointer: CGPoint, center: CGPoint)?
    private var trialPull: Double {
        if tutorial?.returning == true { return 0.84 }
        guard let trialGrip, isOverDropArea(trialGrip.pointer) else { return PortalLink.trialIdlePull }
        return max(PortalLink.trialIdlePull, EdgeHover.dropPull(at: trialGrip.pointer, on: screenRect))
    }
    private var trialConfirmation: PortalConfirmation?
    private var captureSize: CGSize = .zero
    private var displayID: CGDirectDisplayID?
    private var panel: EffectPanel!
    private var dropPanel: EffectPanel!
    private var stackPanel: EffectPanel!
    private var dropArea: CGRect = .zero
    private let dropView = FileDropView()
    private var mouseDragMonitor: Any?
    private var pressOrigin: CGPoint?
    private var dropRelease: DropRelease?
    private var view: PortalMetalView!
    private var renderer: EffectRenderer!
    private var rippleView: PortalMetalView!
    private var rippleRenderer: DesktopRippleRenderer!
    private var rippleContentBounds = SIMD4<Float>(0, 0, 1, 1)
    private var capture: DesktopCapture!
    private var status: NSStatusItem!
    private var statusMotion = PortalStatusGlyph.Motion()
    private var displayedStatusFrame: PortalStatusGlyph.Frame?
    private var showsClipboardStatus = false
    private let statusPopover = NSPopover()
    private lazy var statusContent = PortalStatusContent(
        target: self, stop: #selector(stopActiveTransfer), retry: #selector(retryPendingTransfer),
        cancel: #selector(cancelPendingTransfers), forget: #selector(forgetPhone), notifications: #selector(showWebPushSetup)
    )
    private var statusIssue: String? { didSet { refreshStatusPopover() } }
    private var transferMessage: String? { didSet { refreshStatusPopover() } }
    private var queueMessage: String? { didSet { refreshStatusPopover() } }
    private var clipboardMessage: String? { didSet { refreshStatusPopover() } }
    private let pendingTransfers = PendingMacTransfers()
    private let webPush = PortalWebPush()
    private var pendingRetry: PendingMacTransfers.File?
    private var hasQueuedTransfers = false
    private var pendingQueueError: String?
    private var transferFailurePanel: TransferFailurePanel?
    private var clipboardFeedback: AnyCancellable?
    private var clipboardFeedbackReset: Task<Void, Never>?
    private var pairingEvents = Set<AnyCancellable>()
    private let link = PortalLink(role: .mac)
    private var linkStatus: AnyCancellable?
    private var fileReception: AnyCancellable?
    private var previewArrivals: AnyCancellable?
    private let filePreviewView = NSView()
    private var previewCards: [UUID: PreviewCard] = [:]
    private var clipboardArrival: ClipboardArrival?
    private var clipboardFlightPanel: (id: UUID, window: EffectPanel)?
    private lazy var genericFileIcon: CGImage? = {
        let icon = NSWorkspace.shared.icon(for: .data)
        var bounds = CGRect(x: 0, y: 0, width: 128, height: 128)
        return icon.cgImage(forProposedRect: &bounds, context: nil, hints: nil)
    }()
    private var dragPositionID: UUID?
    private var dragPreview: (sequence: Int, files: [DragPreviewFile], artwork: DragArtwork)?
    private var dragPreviewTask: Task<Void, Never>?
    private var arrivingPreviews: [PortalLink.PreviewArrival] = []
    private var queuedFilePreview: PortalFilePreview?
    private var queuedPreviewTask: Task<Void, Never>?
    private var queuedPreviewBatch: UUID?
    private var queuedPreviewStartedAt: TimeInterval? { queuedFilePreview?.releasedAt }
    private var outgoingPreview: PortalFilePreview?
    private var activeQueueBatch: UUID?
    private var cancelledQueueBatch: UUID?
    private var stackGrab: StackGrab?
    private var stackFlights: [StackFlight] = []
    private var sendingFiles: Task<Void, Never>?
    private var sendingStartedAt: CFTimeInterval?
    private var sentConfirmation: PortalConfirmation?
    private var transferStartedAt: CFTimeInterval?
    private var confirmation: PortalConfirmation?
    private var timer: Timer?
    private var localStartedAt: CFTimeInterval?
    private var glowPull = PortalPull(at: CACurrentMediaTime())
    private var ripplePull = PortalPull(at: CACurrentMediaTime())
    private var gradient = PortalGradient(at: CACurrentMediaTime())
    private var glowStartedAt: CFTimeInterval?
    private var incomingStartedAt: CFTimeInterval?
    private var glowDirection: PortalDirection = .entrance
    private var ripplePresentation: RipplePresentation = .hidden
    private var preview: Preview?
    private var screenAccess = CGPreflightScreenCaptureAccess()
    private var rippleEnabled = UserDefaults.standard.object(forKey: ripplePreference) as? Bool ?? true
    private var displayAsleep = false
    private var sessionInactive = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            try makeOverlay()
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = "Couldn’t start the Portal effect"
            alert.runModal()
            NSApp.terminate(nil)
            return
        }

        status = NSStatusBar.system.statusItem(withLength: 28)
        if let button = status.button {
            button.target = self
            button.action = #selector(toggleStatusPopover(_:))
            button.setAccessibilityLabel("Portal")
        }
        statusPopover.behavior = .transient
        statusPopover.contentViewController = statusContent
        statusContent.dismiss = { [weak self] in self?.statusPopover.performClose(nil) }
        link.$issue.removeDuplicates().sink { [weak self] issue in
            self?.statusIssue = issue
        }.store(in: &pairingEvents)
        linkStatus = link.$status.sink { [weak self] state in self?.updatePhoneStatus(state) }
        clipboardFeedback = link.$clipboardNotice.compactMap { $0 }.sink { [weak self] in
            self?.showClipboardFeedback(success: $0.success)
        }
        fileReception = link.fileReception.sink { [weak self] event in
            self?.updateFileReception(event, at: CACurrentMediaTime())
        }
        previewArrivals = link.previewArrivals.sink { [weak self] arrivals in
            self?.arrivingPreviews.append(contentsOf: arrivals)
        }
        link.$trialEdgePose.removeDuplicates().sink { [weak self] pose in
            self?.updateTrialPreview(pose)
        }.store(in: &pairingEvents)
        link.$macTrial.removeDuplicates().sink { [weak self] trial in
            self?.updateMacTrial(trial)
        }.store(in: &pairingEvents)
        link.pairingForgotten.sink { [weak self] peer in
            guard let self else { return }
            self.sendingFiles?.cancel()
            self.hideQueuedPreview()
            self.transferMessage = nil
            self.clearPendingQueueStatus()
            do { try self.webPush.remove(for: peer) }
            catch { Self.transferLog.error("Could not remove the forgotten phone’s web subscription") }
            Task {
                do { try await self.pendingTransfers.discard(for: peer) }
                catch { Self.transferLog.error("Could not remove the forgotten phone’s queue: \(error.localizedDescription, privacy: .private)") }
                await self.refreshPendingQueue()
            }
        }.store(in: &pairingEvents)
        link.setupRequested.sink { [weak self] in
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                guard let self, self.link.needsPairing, self.link.macTrial == nil else { return }
                self.showStatusPopover()
            }
        }.store(in: &pairingEvents)
        link.registerWebPush = { [weak self] data, peer in
            guard let self, self.link.pairedTransferQueueID == peer else { return false }
            do {
                try self.webPush.configure(data, peer: peer)
                return true
            } catch {
                Self.transferLog.error("Could not set up iPhone web notifications: \(error.localizedDescription, privacy: .private)")
                return false
            }
        }
        link.setActive(true)
        link.setMacCubeDiscoveryActive(true)

        NotificationCenter.default.addObserver(
            self, selector: #selector(updateScreen),
            name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            workspace.addObserver(self, selector: #selector(updateDesktopActivity(_:)), name: name, object: nil)
        }
        updateScreen()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            if let target = self.statusItemCenter() {
                Self.transferLog.notice("Clipboard menu-bar target at launch: x \(target.x), y \(target.y)")
            } else {
                Self.transferLog.notice("Clipboard menu-bar target unavailable at launch")
            }
        }

        let timer = Timer(timeInterval: 1.0 / 60.0, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        timer.tolerance = 0.002
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        mouseDragMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                let position = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
                if event.type == .leftMouseUp {
                    self.observeDropRelease(pointer: position, at: CACurrentMediaTime(), fromEvent: true)
                    return
                }
                if event.type == .leftMouseDown {
                    // Global monitors receive a copy after the source has received its mouse-down.
                    // Do not discard queued down/drag events based on the later physical button state.
                    if self.dropRelease != nil { self.disarmDropPanel() }
                    self.pressOrigin = position
                    if !self.isOverDropArea(position) { self.armDropPanel() }
                } else {
                    self.armDropPanel()
                }
            }
        }

        if CommandLine.arguments.contains("--preview-exit") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.previewExit() }
        } else if CommandLine.arguments.contains("--preview") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.previewEntrance() }
        }
        if CommandLine.arguments.contains("--enable-ripple") {
            requestRippleAccess()
        }
    }

    private func makeOverlay() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw CocoaError(.featureUnsupported) }
        guard let shaderURL = Bundle.main.url(forResource: "EdgeEffect", withExtension: "metal") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let source = try String(contentsOf: shaderURL, encoding: .utf8)
        let library = try device.makeLibrary(source: source, options: nil)
        renderer = try EffectRenderer(device: device, library: library)
        rippleRenderer = try DesktopRippleRenderer(device: device, library: library)
        capture = try DesktopCapture(device: device)

        panel = EffectPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        view = PortalMetalView(device: device)
        view.isHidden = true
        rippleView = PortalMetalView(device: device)
        rippleView.isHidden = true
        let container = NSView()
        container.addSubview(rippleView)
        container.addSubview(view)
        filePreviewView.wantsLayer = true
        filePreviewView.layer?.shadowColor = NSColor.black.cgColor
        filePreviewView.layer?.shadowOpacity = Float(PortalFilePreview.shadowOpacity)
        filePreviewView.layer?.shadowRadius = PortalFilePreview.shadowRadius
        filePreviewView.layer?.shadowOffset = CGSize(width: 0, height: -5)
        container.addSubview(filePreviewView)
        panel.contentView = container

        dropPanel = EffectPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        dropPanel.isOpaque = false
        // WindowServer skips entirely transparent pixels in hit testing.
        dropPanel.backgroundColor = NSColor.black.withAlphaComponent(0.001)
        dropPanel.ignoresMouseEvents = true
        dropPanel.hasShadow = false
        dropPanel.hidesOnDeactivate = false
        dropPanel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)
        dropPanel.collectionBehavior = panel.collectionBehavior
        dropPanel.contentView = dropView
        dropView.registerForDraggedTypes(FileDropView.acceptedTypes)

        trialHitPanel = EffectPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered, defer: false)
        trialHitPanel.isOpaque = false
        trialHitPanel.backgroundColor = NSColor.black.withAlphaComponent(0.001)
        trialHitPanel.hasShadow = false
        trialHitPanel.hidesOnDeactivate = false
        trialHitPanel.level = NSWindow.Level(rawValue: dropPanel.level.rawValue - 1)
        trialHitPanel.collectionBehavior = panel.collectionBehavior
        trialHitPanel.contentView = trialDragView
        trialDragView.grab = { [weak self] point, _ in self?.grabTrial(at: point) }
        trialDragView.move = { [weak self] point, _ in self?.moveTrial(to: point) }
        trialDragView.release = { [weak self] point, _ in self?.releaseTrial(at: point) }
        dropView.canDrop = { [weak self] in self?.canTargetDrop == true }
        dropView.requestSetup = { [weak self] in self?.link.requestSetupIfUnpaired() == true }
        dropView.canPreview = { [weak self] in self?.link.canPreviewFiles == true }
        dropView.drop = { [weak self] files, position, sequence in
            guard let self else { return false }
            if let release = self.dropView.lastMouseUp, release.sequence == sequence {
                guard release.inside else { return false }
                return self.sendFiles(files, at: release.point, dragSequence: sequence)
            }
            let release = self.dropRelease.flatMap { $0.sequence == sequence ? $0 : nil }
            let point = release.flatMap { self.isOverDropArea($0.pointer) ? $0.pointer : nil }
            // A delayed native perform can report a newer pointer location after the handoff timeout.
            // AppKit has already accepted the release when no matching mouse-up is available.
            return self.sendFiles(files, at: point ?? position, dragSequence: sequence)
        }

        stackPanel = EffectPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
        stackPanel.isOpaque = false
        stackPanel.backgroundColor = NSColor.black.withAlphaComponent(0.001)
        stackPanel.hasShadow = false
        stackPanel.hidesOnDeactivate = false
        stackPanel.level = NSWindow.Level(rawValue: dropPanel.level.rawValue - 1)
        stackPanel.collectionBehavior = panel.collectionBehavior
        let stackDrag = TransferStackDragView()
        stackDrag.grab = { [weak self] in self?.grabOutgoingStack(at: $0, timestamp: $1) }
        stackDrag.move = { [weak self] in self?.stackGrab?.move(to: $0, at: $1) }
        stackDrag.release = { [weak self] in self?.releaseOutgoingStack(at: $0, timestamp: $1) }
        stackPanel.contentView = stackDrag
    }

    @objc private func showWebPushSetup() {
        statusPopover.performClose(nil)
        let alert = NSAlert()
        alert.messageText = "Set Up iPhone Notifications"
        guard let page = PortalWebPush.setupPage else {
            alert.informativeText = "Web notifications are not configured in this build."
            alert.runModal()
            return
        }
        alert.informativeText = "Open \(page.absoluteString) on your iPhone and follow the steps."
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(page.absoluteString.utf8)
        if let code = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 6, y: 6)) {
            let frame = code.extent.insetBy(dx: -24, dy: -24)
            let background = CIImage(color: .white).cropped(to: frame)
            let image = code.composited(over: background)
            if let raster = CIContext().createCGImage(image, from: frame) {
                alert.informativeText = "Scan this code with your iPhone camera and follow the steps."
                let view = NSImageView(frame: NSRect(x: 0, y: 0, width: 198, height: 198))
                view.image = NSImage(cgImage: raster, size: NSSize(width: 198, height: 198))
                view.imageScaling = .scaleProportionallyUpOrDown
                view.setAccessibilityLabel("QR code for \(page.absoluteString)")
                alert.accessoryView = view
            }
        }
        alert.addButton(withTitle: "Done")
        let configured = link.pairedTransferQueueID.map { webPush.isConfigured(for: $0) } ?? false
        if configured {
            alert.addButton(withTitle: "Send Test")
            alert.addButton(withTitle: "Disconnect…")
        }
        switch alert.runModal() {
        case .alertSecondButtonReturn where configured:
            testWebPush()
        case .alertThirdButtonReturn where configured:
            let confirmation = NSAlert()
            confirmation.messageText = "Disconnect iPhone Notifications?"
            confirmation.informativeText = "You can set them up again from your iPhone."
            confirmation.addButton(withTitle: "Cancel")
            confirmation.addButton(withTitle: "Disconnect").hasDestructiveAction = true
            if confirmation.runModal() == .alertSecondButtonReturn { disableWebPush() }
        default:
            break
        }
    }

    private func testWebPush() {
        guard let peer = link.pairedTransferQueueID else { return }
        Task {
            do {
                try await webPush.send(to: peer)
                transferMessage = "Test notification sent"
            } catch {
                showTransferFailure("Couldn’t send a test notification", detail: error.localizedDescription)
            }
        }
    }

    private func disableWebPush() {
        guard let peer = link.pairedTransferQueueID else { return }
        do { try webPush.remove(for: peer) }
        catch { showTransferFailure("Couldn’t disconnect web notifications", detail: error.localizedDescription) }
    }

    @objc private func toggleStatusPopover(_ sender: NSStatusBarButton) {
        if statusPopover.isShown {
            statusPopover.performClose(sender)
        } else {
            showStatusPopover()
        }
    }

    private func showStatusPopover() {
        guard !statusPopover.isShown, let button = status.button else { return }
        screenAccess = CGPreflightScreenCaptureAccess()
        refreshStatusPopover()
        statusPopover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        statusPopover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if let window = statusContent.view.window {
            window.recalculateKeyViewLoop()
            window.makeFirstResponder(statusContent.view)
        }
        Task { await refreshPendingQueue() }
    }

    private func refreshStatusPopover(state: PortalLink.Status? = nil) {
        let state = state ?? link.status
        let heading: String
        switch state {
        case .unpaired: heading = "Open Portal on iPhone"
        case .pairing: heading = "Connecting…"
        case .disconnected: heading = "Portal Offline"
        case .connected: heading = "Portal Ready"
        }
        let isPaired = state == .connected || state == .disconnected
        let size = statusContent.update(
            heading: heading, showsInstructions: state == .unpaired, isPaired: isPaired, issue: statusIssue,
            transfer: isPaired ? transferMessage : nil, queue: isPaired ? queueMessage : nil,
            clipboard: isPaired ? clipboardMessage : nil, canStop: isPaired && canStopActiveTransfer,
            canRetry: isPaired && pendingRetry != nil && sendingFiles == nil && state == .connected,
            canCancel: isPaired && hasQueuedTransfers && sendingFiles == nil
        )
        statusPopover.contentSize = size
    }

    private var canStopActiveTransfer: Bool {
        sendingFiles?.isCancelled == false && (outgoingPreview != nil || (activeQueueBatch != nil && sendingStartedAt == nil))
    }

    @objc private func stopActiveTransfer() {
        guard canStopActiveTransfer else { return }
        retractOutgoingStack()
        cancelledQueueBatch = activeQueueBatch
        sendingFiles?.cancel()
        sendingStartedAt = nil
        link.setPortalPull(nil)
        transferMessage = "Transfer stopped"
    }

    private func updatePhoneStatus(_ state: PortalLink.Status) {
        if let tutorial, tutorial.returning {
            tutorial.waitingForPhone = state == .disconnected
        }
        let description: String
        switch state {
        case .unpaired: description = "Portal closed"
        case .pairing: description = "Opening portal…"
        case .disconnected: description = "Portal offline"
        case .connected: description = "Portal ready"
        }
        refreshStatusPopover(state: state)
        let now = CACurrentMediaTime()
        statusMotion.update(.init(state, searchesWhenOffline: false), at: now,
                            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        showsClipboardStatus = false
        updateStatusImage(at: now)
        status.button?.toolTip = "Portal · \(description)"
        status.button?.setAccessibilityLabel("Portal")
        status.button?.setAccessibilityValue(description)
        Task {
            if state == .connected { startPendingTransfers() }
            await refreshPendingQueue()
        }
    }

    private func updateStatusImage(at now: TimeInterval) {
        guard !showsClipboardStatus, let button = status.button else { return }
        let frame = statusMotion.frame(at: now, reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        guard frame != displayedStatusFrame else { return }
        displayedStatusFrame = frame

        let size = CGSize(width: 27, height: 24)
        let image = NSImage(size: size, flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            PortalStatusGlyph.draw(frame, in: context, size: size, verticalPadding: 1)
            return true
        }
        image.isTemplate = true
        button.image = image
    }

    private func showClipboardFeedback(success: Bool) {
        // Changing the button's image can temporarily invalidate the hosted view's geometry.
        if success, let drag = link.clipboardDrag, drag.direction == .toMac, drag.confirmationAt != nil,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            clipboardArrival = ClipboardArrival(id: drag.id, destination: statusItemCenter())
        }
        let message = success ? "Clipboard copied" : "Couldn’t copy clipboard"
        clipboardMessage = message
        if let button = status.button {
            showsClipboardStatus = true
            displayedStatusFrame = nil
            let image = NSImage(systemSymbolName: success ? "checkmark.circle" : "exclamationmark.circle",
                                accessibilityDescription: message)
            image?.isTemplate = true
            button.image = image
            button.setAccessibilityValue(message)
            NSAccessibility.post(element: button, notification: .announcementRequested,
                                 userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
        clipboardFeedbackReset?.cancel()
        clipboardFeedbackReset = Task {
            do { try await Task.sleep(for: .seconds(2.5)) } catch { return }
            clipboardMessage = nil
            updatePhoneStatus(link.status)
        }
    }

    private func statusItemCenter() -> CGPoint? {
        guard let status, status.isVisible, NSMenu.menuBarVisible(), let button = status.button else { return nil }
        // AppKit can host our status item in the system menu bar without an on-screen window
        // owned by Portal. Read our own presented accessibility elements in AppKit space.
        let extras = NSApp.accessibilityExtrasMenuBar() as? NSAccessibilityProtocol
        let items = extras?.accessibilityChildren()?.compactMap { $0 as? NSAccessibilityProtocol } ?? []
        var frames = items.filter { $0.accessibilityRole() == .menuBarItem }.map { $0.accessibilityFrame() }
        frames.append(button.accessibilityFrame())
        if let window = button.window {
            frames.append(window.convertToScreen(button.convert(button.bounds, to: nil)))
        }
        let bars = NSScreen.screens.map { screen in
            let height = max(NSStatusBar.system.thickness, screen.safeAreaInsets.top,
                             screen.frame.maxY - screen.visibleFrame.maxY)
            return CGRect(x: screen.frame.minX, y: screen.frame.maxY - height, width: screen.frame.width, height: height)
        }
        return Self.statusItemCenter(frames: frames, bars: bars, portalScreen: screenRect)
    }

    private static func statusItemCenter(frames: [CGRect], bars: [CGRect], portalScreen: CGRect) -> CGPoint? {
        let centers = frames.compactMap { frame -> CGPoint? in
            guard !frame.isEmpty else { return nil }
            let center = CGPoint(x: frame.midX, y: frame.midY)
            return bars.contains(where: { $0.contains(center) }) ? center : nil
        }
        guard let point = centers.first(where: { portalScreen.contains($0) }) ?? centers.first else { return nil }
        return CGPoint(x: point.x - portalScreen.minX, y: portalScreen.maxY - point.y)
    }

    @objc private func forgetPhone() {
        link.forget()
        if let issue = link.issue {
            statusPopover.performClose(nil)
            let alert = NSAlert()
            alert.messageText = issue
            alert.runModal()
        }
    }

    private func requestRippleAccess() {
        rippleEnabled = true
        UserDefaults.standard.set(true, forKey: Self.ripplePreference)
        if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
        screenAccess = CGPreflightScreenCaptureAccess()
    }

    @objc private func updateDesktopActivity(_ notification: Notification) {
        switch notification.name {
        case NSWorkspace.screensDidSleepNotification: displayAsleep = true
        case NSWorkspace.screensDidWakeNotification: displayAsleep = false
        case NSWorkspace.sessionDidResignActiveNotification: sessionInactive = true
        case NSWorkspace.sessionDidBecomeActiveNotification: sessionInactive = false
        default: break
        }
        link.setMacCubeDiscoveryActive(!displayAsleep && !sessionInactive)
        if displayAsleep || sessionInactive {
            statusPopover.performClose(nil)
            let now = CACurrentMediaTime()
            closeLocalPortal(at: now)
            capture.update(nil, at: now)
            hideRipple(at: now)
            panel.orderOut(nil)
            endClipboardFlight()
            stackGrab = nil
            stackPanel.orderOut(nil)
            resetTrialGrip()
            trialHitPanel.orderOut(nil)
            disarmDropPanel()
            dropPanel.orderOut(nil)
        } else {
            updateScreen()
        }
    }

    @objc private func updateScreen() {
        guard let screen = NSScreen.screens.first else {
            screenRect = .zero
            displayID = nil
            statusPopover.performClose(nil)
            let now = CACurrentMediaTime()
            closeLocalPortal(at: now)
            capture.update(nil, at: now)
            hideRipple(at: now)
            panel.orderOut(nil)
            endClipboardFlight()
            stackGrab = nil
            stackPanel.orderOut(nil)
            resetTrialGrip()
            trialHitPanel.orderOut(nil)
            disarmDropPanel()
            dropPanel.orderOut(nil)
            dropArea = .zero
            return
        }
        if screenRect != screen.frame {
            endClipboardFlight()
            clipboardArrival = nil
            stackGrab = nil
            stackFlights = []
            resetTrialGrip()
        }
        screenRect = screen.frame
        displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        panel.setFrame(screenRect, display: false)
        let width = min(EdgeHover.dropWidth, screenRect.width)
        dropArea = CGRect(x: screenRect.maxX - width, y: screenRect.minY, width: width, height: screenRect.height)
            .intersection(screen.visibleFrame)
        if dropArea.isEmpty {
            disarmDropPanel()
            dropPanel.orderOut(nil)
        } else {
            if dropPanel.frame != dropArea { dropPanel.setFrame(dropArea, display: false) }
            if !displayAsleep && !sessionInactive && !dropPanel.isVisible {
                dropPanel.orderFrontRegardless()
            }
        }
        let bounds = CGRect(origin: .zero, size: screenRect.size)
        view.frame = bounds
        filePreviewView.frame = bounds
        trialHosting?.frame = bounds
        trialPreviewHosting?.frame = bounds
        updateTrialHitPanel()
        // This pass contains blurred light and large particles, so it can render below Retina resolution.
        view.drawableSize = CGSize(width: screenRect.width * 0.55, height: screenRect.height * 0.55)
        updateRippleBounds(for: screen)
    }

    private func updateRippleBounds(for screen: NSScreen) {
        let bounds = screen.frame
        let desktop = screen.visibleFrame.intersection(bounds)
        let scale = screen.backingScaleFactor
        captureSize = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        let menuHeight = max(NSStatusBar.system.thickness, screen.safeAreaInsets.top)
        let left = max(0, ceil((desktop.minX - bounds.minX) * scale))
        let right = min(captureSize.width, floor((desktop.maxX - bounds.minX) * scale))
        let bottom = max(0, ceil((desktop.minY - bounds.minY) * scale))
        let top = min(captureSize.height - ceil(menuHeight * scale), floor((desktop.maxY - bounds.minY) * scale))
        guard left < right, bottom < top else {
            captureSize = .zero
            return
        }
        // Align the layer to whole capture pixels inside the work area.
        let frame = CGRect(x: left / scale, y: bottom / scale, width: (right - left) / scale, height: (top - bottom) / scale)
        if rippleView.frame != frame { rippleView.frame = frame }
        let pixels = CGSize(width: right - left, height: top - bottom)
        if rippleView.drawableSize != pixels { rippleView.drawableSize = pixels }
        rippleContentBounds = SIMD4(
            Float(left / captureSize.width), Float(1 - top / captureSize.height),
            Float(right / captureSize.width), Float(1 - bottom / captureSize.height)
        )
    }

    @objc private func previewEntrance() { beginPreview(.entrance) }
    @objc private func previewExit() { beginPreview(.exit) }

    private func beginPreview(_ direction: PortalDirection) {
        localStartedAt = nil
        let now = CACurrentMediaTime()
        preview = Preview(startedAt: now, direction: direction)
        guard !link.remotePortalOpen else { return }
        glowPull = PortalPull(at: now)
        ripplePull = glowPull
    }

    private func closeLocalPortal(at now: CFTimeInterval) {
        localStartedAt = nil
        preview = nil
        confirmation = nil
        transferStartedAt = nil
        glowStartedAt = nil
        glowPull = PortalPull(at: now)
        gradient = PortalGradient(at: now)
        view.isHidden = true
        link.setPortalPull(nil)
    }

    private func previewDistance(at time: CFTimeInterval) -> CGFloat? {
        guard let preview else { return nil }
        let elapsed = time - preview.startedAt
        let retreat = elapsed - PortalPulse.previewHold
        let partialRetreat = EdgeHover.cutoff * 0.725
        switch retreat {
        case ..<0: return 0
        case ..<0.60: return partialRetreat * retreat / 0.60
        case ..<1.20: return partialRetreat * (1.20 - retreat) / 0.60
        case ..<1.55: return 0
        case ..<2.20: return EdgeHover.cutoff * (retreat - 1.55) / 0.65
        default:
            if link.remotePortalOpen || (glowPull.value(at: time) <= 0.002 && ripplePresentation == .hidden) {
                self.preview = nil
            }
            return EdgeHover.cutoff
        }
    }

    private var canReceiveDrop: Bool {
        guard sendingFiles == nil else { return false }
        return link.status == .connected ? link.supportsMacFileTransfer : link.pairedTransferQueueID != nil
    }

    private var canTargetDrop: Bool { canReceiveDrop || link.needsPairing }

    private func isOverDropArea(_ pointer: CGPoint) -> Bool {
        guard !dropArea.isEmpty else { return false }
        return pointer.x >= dropArea.minX && pointer.x <= dropArea.maxX
            && pointer.y >= dropArea.minY && pointer.y < dropArea.maxY
    }

    private func updateTrialPreview(_ pose: PortalLink.TrialEdgePose?) {
        guard let pose else {
            trialPreviewHosting?.removeFromSuperview()
            trialPreviewHosting = nil
            return
        }
        let preview = MacPortalTrialPreview(pose: pose)
        if let trialPreviewHosting {
            trialPreviewHosting.rootView = preview
        } else {
            let host = NSHostingView(rootView: preview)
            host.frame = CGRect(origin: .zero, size: screenRect.size)
            panel.contentView?.addSubview(host)
            trialPreviewHosting = host
        }
    }

    private func updateMacTrial(_ state: PortalLink.MacTrial?) {
        guard let state else {
            guard let tutorial, !tutorial.dismissed else { return }
            trialConfirmation = tutorial.returning && !link.needsPairing && link.supportsTwoWayTrial
                ? .greenReceipt(startedAt: CACurrentMediaTime()) : nil
            trialGrip = nil
            tutorial.dismissed = true
            updateTrialHitPanel()
            Task { @MainActor [weak self, weak tutorial] in
                try? await Task.sleep(for: .milliseconds(245))
                guard let self, let tutorial, self.tutorial === tutorial else { return }
                self.trialHosting?.removeFromSuperview()
                self.trialHosting = nil
                self.tutorial = nil
            }
            return
        }
        if let tutorial, tutorial.id == state.id, !tutorial.dismissed {
            if let height = state.returnHeight, !tutorial.returning {
                tutorial.returnHeight = height
                tutorial.waitingForPhone = link.status == .disconnected
                tutorial.returning = true
                tutorial.dragging = false
            }
            updateTrialHitPanel()
            return
        }

        trialHosting?.removeFromSuperview()
        resetTrialGrip()
        if state.isPairing { statusPopover.performClose(nil) }
        trialConfirmation = nil
        preview = nil
        let tutorial = MacPortalTrial(state, effectStartedAt: incomingTrialStartedAt ?? CACurrentMediaTime())
        tutorial.waitingForPhone = tutorial.returning && link.status == .disconnected
        self.tutorial = tutorial
        let scene = MacPortalTrialView(trial: tutorial) { [weak self, weak tutorial] in
            guard let self, let tutorial, self.tutorial === tutorial else { return }
            let now = CACurrentMediaTime()
            tutorial.startHover(at: now)
            tutorial.ready = true
            self.updateTrialHitPanel(at: now)
        }
        let host = NSHostingView(rootView: scene)
        host.frame = CGRect(origin: .zero, size: screenRect.size)
        panel.contentView?.addSubview(host)
        trialHosting = host
    }

    private func updateTrialHitPanel(at time: TimeInterval = CACurrentMediaTime()) {
        guard let tutorial, tutorial.canGrab(at: time),
              !screenRect.isEmpty, !displayAsleep, !sessionInactive else {
            if trialHitPanel.isVisible { trialHitPanel.orderOut(nil) }
            return
        }
        guard !tutorial.dragging else { return }

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let hover = tutorial.hover(at: time, reduceMotion: reduceMotion)
        let width = MacPortalTrial.centerWidth(in: screenRect.size)
        let height = width / MacPortalTrial.aspect
        let center = CGPoint(x: screenRect.midX + hover.offset.width, y: screenRect.midY - hover.offset.height)
        let rotated = CGRect(x: -width / 2, y: -height / 2, width: width, height: height)
            .applying(CGAffineTransform(rotationAngle: -hover.angle * .pi / 180))
        let frame = rotated.offsetBy(dx: center.x, dy: center.y).integral
        if trialHitPanel.frame != frame { trialHitPanel.setFrame(frame, display: false) }
        if !trialHitPanel.isVisible { trialHitPanel.orderFrontRegardless() }
    }

    private func grabTrial(at point: CGPoint) {
        let now = CACurrentMediaTime()
        guard let tutorial, tutorial.canGrab(at: now) else { return }
        trialGrip = (point, point)
        tutorial.beginGrip(at: now, reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    private func moveTrial(to point: CGPoint) {
        guard let tutorial, var grip = trialGrip else { return }
        grip.pointer = point
        trialGrip = grip
        tutorial.dragOffset = CGSize(width: point.x - grip.center.x, height: grip.center.y - point.y)
        publishTrialDrag()
    }

    private func publishTrialDrag() {
        let position = trialGrip.flatMap { grip -> (height: CGFloat, fraction: CGFloat)? in
            let width = MacPortalTrial.centerWidth(in: screenRect.size) * MacPortalTrial.heldScale
            guard width > 0 else { return nil }
            let fraction = 0.5 - (screenRect.maxX - grip.pointer.x) / width
            guard fraction > 0 else { return nil }
            return ((screenRect.maxY - grip.pointer.y) / screenRect.height, fraction)
        }
        link.publishTrialMotion(trialPull, position: position)
    }

    private func releaseTrial(at point: CGPoint) {
        guard let tutorial, trialGrip != nil else { return }
        moveTrial(to: point)
        if isOverDropArea(point),
           link.returnMacTrial(id: tutorial.id, height: (screenRect.maxY - point.y) / screenRect.height) {
            trialGrip = nil
        } else {
            resetTrialGrip()
        }
    }

    private func resetTrialGrip() {
        guard trialGrip != nil else { return }
        trialGrip = nil
        guard let tutorial, !tutorial.returning, !tutorial.dismissed else { return }
        let now = CACurrentMediaTime()
        tutorial.settleGrip(at: now, reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        updateTrialHitPanel(at: now)
    }

    private func armDropPanel() {
        guard canTargetDrop, dropPanel.isVisible, dropPanel.ignoresMouseEvents else { return }
        dropPanel.ignoresMouseEvents = false
    }

    private func disarmDropPanel() {
        // Leave the registered destination in WindowServer between drags. Ordinary clicks pass through.
        if !dropPanel.ignoresMouseEvents { dropPanel.ignoresMouseEvents = true }
        dropView.reset()
        pressOrigin = nil
        dropRelease = nil
        clearDragPosition()
        dragPreviewTask?.cancel()
        dragPreviewTask = nil
        dragPreview = nil
    }

    private func updateDropPanel(pointer: CGPoint, at now: CFTimeInterval) {
        guard stackGrab == nil else { return }
        let mouseDown = NSEvent.pressedMouseButtons & 1 != 0
        if !mouseDown { observeDropRelease(pointer: pointer, at: now, fromEvent: false) }
        if let release = dropRelease, let sequence = release.sequence,
           !release.loggedMovement, pointer != release.pointer {
            dropRelease?.loggedMovement = true
            Self.transferLog.notice("First observed pointer movement after drag \(sequence) release, x \(pointer.x), y \(pointer.y), delay \(now - release.time) s")
        }
        if dropView.didFinishDrop {
            disarmDropPanel()
            return
        }
        if mouseDown, dropRelease == nil {
            guard canTargetDrop, dropPanel.ignoresMouseEvents else { return }
            let origin = pressOrigin ?? pointer
            pressOrigin = origin
            if !isOverDropArea(origin) || hypot(pointer.x - origin.x, pointer.y - origin.y) >= 4 {
                armDropPanel()
            }
            return
        }
        pressOrigin = nil
        guard let release = dropRelease else { return }
        // AppKit can finish the drop after the physical release. Keep the target in place for the handoff.
        let prepared = dropView.preparedDrop
        let appKitTargeted = release.wasTargeted || dropView.isTargeted || prepared != nil
        let waitingForDrop = isOverDropArea(release.pointer) || appKitTargeted
        let handoffTime = appKitTargeted ? Self.targetedDropHandoffTime : Self.dropHandoffTime
        guard !waitingForDrop || now - (prepared?.startedAt ?? release.time) >= handoffTime else { return }
        if waitingForDrop {
            let sequence = (prepared?.sequence ?? dropView.activeSequence ?? release.sequence).map { String($0) } ?? "unknown"
            Self.transferLog.notice("Closed drop view after timing out drag \(sequence, privacy: .public), prepared \(prepared != nil), delay \(now - release.time) s")
        }
        disarmDropPanel()
    }

    private func observeDropRelease(pointer: CGPoint, at now: CFTimeInterval, fromEvent: Bool) {
        guard !dropPanel.ignoresMouseEvents else { return }
        if fromEvent {
            let inside = isOverDropArea(pointer)
            dropView.recordMouseUp(at: pointer, inside: inside)
            if !inside {
                disarmDropPanel()
                return
            }
        }
        if let release = dropRelease {
            // The run-loop poll can see the button up after the pointer has already moved.
            if fromEvent && !release.fromEvent {
                dropRelease?.pointer = pointer
                dropRelease?.fromEvent = true
            }
            return
        }
        let sequence = dropView.activeSequence
        let wasTargeted = dropView.isTargeted
        dropRelease = DropRelease(time: now, pointer: pointer, fromEvent: fromEvent,
                                  wasTargeted: wasTargeted, sequence: sequence)
        if let sequence {
            Self.transferLog.notice("Observed release of drag \(sequence), x \(pointer.x), y \(pointer.y), targeted \(wasTargeted), mouse-up event \(fromEvent)")
        }
    }

    private func trackDragPosition(at pointer: CGPoint) {
        guard link.canPreviewFiles else { return }
        let source = dropView.previewSource
        if let source, source.sequence != dragPreview?.sequence {
            clearDragPosition()
            dragPreviewTask?.cancel()
            dragPreviewTask = nil
            dragPreview = (source.sequence, [], DragArtwork())
        }
        let previousID = dragPositionID
        let id = publishDragPosition(at: pointer)
        if previousID != id, let files = dragPreview?.files, !files.isEmpty {
            publishDragPreview(files, for: id)
        }
        guard let source, let artwork = dragPreview?.artwork else { return }
        guard dragPreviewTask == nil else { return }
        let count = link.supportsBatches ? PortalFilePreview.maxStackItems : 1
        let boardName = source.pasteboard.name.rawValue
        dragPreviewTask = Task { [weak self] in
            // The source can supply its pasteboard lazily. Resolve metadata before making thumbnails.
            let files = await Self.inspectDragFiles {
                Self.hoverFiles(on: NSPasteboard(name: .init(boardName)))
            }
            guard let self, !Task.isCancelled, self.dropView.previewSource?.sequence == source.sequence else { return }
            guard let files else {
                // A lazy pasteboard may publish its URL after the first hover. The next active
                // tracking tick can retry even when the pointer stays still at the edge.
                do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                guard self.dragPreview?.sequence == source.sequence else { return }
                self.dragPreviewTask = nil
                return
            }
            guard !files.isEmpty else { return }
            self.dragPreview?.files = files
            if let id = self.dragPositionID {
                self.publishDragPreview(files, for: id)
                Self.transferLog.notice("Advertised hover for drag \(source.sequence): \(files.count) item(s), promises \(files.first?.url == nil)")
            }
            for (index, file) in files.prefix(count).enumerated() {
                guard let url = file.url else { continue }
                let image = await artwork.image(for: url, pixelLimit: self.link.previewPixelLimit, priority: .userInitiated)
                guard !Task.isCancelled, self.dragPreview?.sequence == source.sequence else { return }
                self.dragPreview?.files[index].item.image = image
                guard let id = self.dragPositionID else { continue }
                if self.link.supportsBatches {
                    self.link.setFilePreviewItemImage(image, itemID: file.item.id, for: id)
                } else {
                    self.link.setFilePreviewImage(image, for: id)
                }
            }
        }
    }

    private func publishDragPreview(_ files: [DragPreviewFile], for id: UUID) {
        if link.supportsBatches {
            let visible = files.prefix(PortalFilePreview.maxStackItems)
            link.setFilePreviewItems(visible.map(\.item), for: id, photosOnly: files.allSatisfy { $0.item.isPhoto })
            for file in visible {
                link.setFilePreviewItemImage(file.item.image, itemID: file.item.id, for: id)
            }
        } else {
            link.setFilePreviewImage(files.first?.item.image, for: id)
        }
    }

    private func prepareDroppedPreview(for urls: [URL], id: UUID, inspected: [DragPreviewFile]? = nil) async -> [UUID?] {
        let empty = Array<UUID?>(repeating: nil, count: urls.count)
        guard link.supportsBatches, link.localFilePreview?.id == id else { return empty }
        var files: [DragPreviewFile]
        if let cached = inspected, cached.count == urls.count, cached.compactMap(\.url) == urls {
            files = cached
        } else {
            files = await Self.inspectDragFiles { Self.classifyDragFiles(urls) } ?? []
            if let inspected, inspected.allSatisfy({ $0.url == nil }) {
                // Keep each promised stack slot when AppKit delivers the actual named files.
                for i in 0..<min(inspected.count, files.count) {
                    let item = files[i].item
                    files[i].item = .init(id: inspected[i].item.id, name: item.name, isPhoto: item.isPhoto)
                }
            }
        }
        guard !files.isEmpty, !Task.isCancelled, link.localFilePreview?.id == id else { return empty }
        publishDragPreview(files, for: id)
        outgoingPreview?.items = files.map(\.item)
        return files.map { $0.item.id }
    }

    @discardableResult
    private func publishDragPosition(at pointer: CGPoint) -> UUID {
        let id = dragPositionID ?? UUID()
        dragPositionID = id
        let width: CGFloat = 72
        link.trackFilePreview(id: id, pose: .init(
            y: (screenRect.maxY - pointer.y) / screenRect.height,
            fraction: 0.5 - (screenRect.maxX - pointer.x) / width,
            width: width,
            aspect: 1
        ))
        return id
    }

    private func clearDragPosition() {
        guard dragPositionID != nil else { return }
        dragPositionID = nil
        link.clearFilePreview(onlyWhileDragging: true)
    }

    private func sendDroppedPreviews(for files: [URL], itemIDs: [UUID?], id: UUID, artwork: DragArtwork) async {
        if !link.supportsBatches {
            guard let file = files.first, link.localFilePreview?.id == id, link.localFilePreview?.image == nil else { return }
            let image = await artwork.image(for: file, pixelLimit: link.previewPixelLimit, priority: .userInitiated)
            link.setFilePreviewImage(image, for: id)
            return
        }
        for (file, itemID) in zip(files, itemIDs) {
            guard !Task.isCancelled, let preview = link.localFilePreview, preview.id == id else { return }
            guard let itemID, preview.items.first(where: { $0.id == itemID })?.image == nil else { continue }
            let image = await artwork.image(for: file, pixelLimit: link.previewPixelLimit, priority: .userInitiated)
            guard !Task.isCancelled else { return }
            link.setFilePreviewItemImage(image, itemID: itemID, for: id, forLanding: true)
        }
    }

    // Tiny files can be saved before their artwork is ready. Let the existing item-image message
    // catch the landing animation without ever holding the file or its acknowledgement.
    private func finishDroppedPreview(at confirmation: TimeInterval?, thumbnail: Task<Void, Never>?, scratch: URL? = nil) -> Bool {
        guard let thumbnail, let confirmation, let preview = link.localFilePreview, link.supportsBatches,
              preview.items.contains(where: { $0.image == nil }) else {
            link.finishFilePreview(at: confirmation)
            return false
        }
        let deadline = confirmation + 1
        link.finishFilePreview(at: deadline)
        Task {
            try? await Task.sleep(for: .seconds(max(0, deadline - CACurrentMediaTime())))
            thumbnail.cancel()
            if let scratch { try? FileManager.default.removeItem(at: scratch) }
        }
        return true
    }

    private func makeOutgoingPreview(for urls: [URL], at relativeY: CGFloat, startedAt: TimeInterval) -> PortalFilePreview {
        let items = urls.map { url in
            DragPreviewFile(url: url, isPhoto: PortalFilePreview.photosMediaType(named: url.lastPathComponent) != nil).item
        }
        return PortalFilePreview(id: UUID(), pose: .init(y: relativeY, fraction: 0.5, width: 72, aspect: 1),
                                 releasedAt: startedAt,
                                 items: items.isEmpty ? [.init(id: UUID(), name: "", isPhoto: false)] : items)
    }

    private func showQueuedPreview(for urls: [URL], at pointer: CGPoint?, startedAt: TimeInterval, batchID: UUID) {
        hideQueuedPreview()
        guard !screenRect.isEmpty, CACurrentMediaTime() - startedAt < Self.queuedPreviewDuration else { return }
        let y = pointer.map { (screenRect.maxY - $0.y) / screenRect.height } ?? 0.5
        let preview = makeOutgoingPreview(for: Array(urls.prefix(PortalFilePreview.maxStackItems)), at: y, startedAt: startedAt)
        queuedFilePreview = preview
        queuedPreviewBatch = batchID
        queuedPreviewTask = Task { [weak self] in
            guard let self else { return }
            let artwork = DragArtwork()
            for (index, url) in urls.prefix(preview.items.count).enumerated() {
                let image = await artwork.image(for: url, pixelLimit: link.previewPixelLimit, priority: .utility)
                guard !Task.isCancelled, queuedFilePreview?.id == preview.id else { return }
                queuedFilePreview?.items[index].image = image
            }
        }
    }

    private func hideQueuedPreview() {
        queuedPreviewTask?.cancel()
        queuedPreviewTask = nil
        queuedFilePreview = nil
        queuedPreviewBatch = nil
    }

    private func outgoingStackFrames(at now: TimeInterval, animate: Bool) -> [PreviewCardFrame] {
        guard let preview = outgoingPreview ?? queuedFilePreview else { return [] }
        let base = preview.layout(in: screenRect.size, at: .right, receiving: false,
                                  time: stackGrab?.layoutTime ?? now, animate: animate)
        let offset = stackGrab?.offset ?? .zero
        let wire = outgoingPreview == nil ? nil : link.localFilePreview
        return preview.items.prefix(PortalFilePreview.maxStackItems).enumerated().map { index, item in
            let layout = PortalFilePreview.stackLayout(for: index, in: base)
            let image = wire?.items.first(where: { $0.id == item.id })?.image ?? item.image
            return PreviewCardFrame(id: item.id, data: image ?? (index == 0 ? wire?.image : nil),
                                    layout: .init(rect: layout.rect.offsetBy(dx: offset.x, dy: -offset.y), angle: layout.angle),
                                    filename: item.name, isOutgoing: true)
        }
    }

    private func updateStackDragPanel(for cards: [PreviewCardFrame]) {
        guard stackGrab == nil else { return }
        guard !cards.isEmpty, canStopActiveTransfer || queuedPreviewBatch != nil else {
            if stackPanel.isVisible { stackPanel.orderOut(nil) }
            return
        }
        let rect = cards.reduce(CGRect.null) { $0.union($1.layout.rect) }.insetBy(dx: -5, dy: -5)
        let bounds = CGRect(x: screenRect.minX + rect.minX, y: screenRect.maxY - rect.maxY,
                            width: rect.width, height: rect.height).intersection(screenRect).integral
        guard !bounds.isEmpty else { return }
        if stackPanel.frame != bounds { stackPanel.setFrame(bounds, display: false) }
        if !stackPanel.isVisible { stackPanel.orderFrontRegardless() }
    }

    private func grabOutgoingStack(at pointer: CGPoint, timestamp: TimeInterval) {
        guard canStopActiveTransfer || queuedPreviewBatch != nil else { return }
        disarmDropPanel()
        stackGrab = StackGrab(pointer: pointer, layoutTime: CACurrentMediaTime(), timestamp: timestamp)
    }

    private func releaseOutgoingStack(at pointer: CGPoint, timestamp: TimeInterval) {
        stackGrab?.move(to: pointer, at: timestamp)
        stackGrab?.releasedAt = timestamp
        guard let grab = stackGrab, grab.offset.x < -8, !isOverDropArea(pointer) else {
            stackGrab = nil
            if queuedPreviewBatch != nil { startPendingTransfers() }
            return
        }
        if canStopActiveTransfer { stopActiveTransfer() }
        else if let batchID = queuedPreviewBatch { cancelQueuedTransfers(batchID: batchID) }
        stackGrab = nil
    }

    private func retractOutgoingStack(fallback: PortalFilePreview? = nil) {
        let now = CACurrentMediaTime()
        let animate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        var cards = outgoingStackFrames(at: now, animate: animate)
        if cards.isEmpty, let fallback {
            let base = fallback.layout(in: screenRect.size, at: .right, receiving: false, time: now, animate: animate)
            cards = fallback.items.prefix(PortalFilePreview.maxStackItems).enumerated().map { index, item in
                PreviewCardFrame(id: item.id, data: item.image, layout: PortalFilePreview.stackLayout(for: index, in: base),
                                 filename: item.name, isOutgoing: true)
            }
        }
        if !cards.isEmpty {
            let velocity = stackGrab.flatMap { grab in grab.releasedAt.map(grab.releaseVelocity(at:)) }
                ?? CGPoint(x: -300, y: 0)
            let duration: TimeInterval = animate && velocity != .zero ? 0.58 : 0.18
            let travel = CGPoint(x: velocity.x * duration, y: velocity.y * duration)
            stackFlights.append(StackFlight(cards: cards, startedAt: now, duration: duration,
                                            travel: animate ? travel : .zero, retracted: true,
                                            opensPortal: stackGrab == nil))
        }
        stackGrab = nil
        stackPanel.orderOut(nil)
        outgoingPreview = nil
        hideQueuedPreview()
    }

    private func confirmOutgoingFile(at confirmation: TimeInterval?) {
        let now = CACurrentMediaTime()
        let start = confirmation ?? now
        let animate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if let card = outgoingStackFrames(at: now, animate: animate).first {
            let distance = screenRect.width - card.layout.rect.minX + 12
            stackFlights.append(StackFlight(cards: [card], startedAt: start, duration: animate ? 0.23 : 0.15,
                                            travel: animate ? CGPoint(x: distance, y: 0) : .zero, retracted: false))
        }
        outgoingPreview?.items.removeFirst()
        if outgoingPreview?.items.isEmpty == true {
            outgoingPreview = nil
            stackGrab = nil
        } else if let remaining = outgoingPreview?.items, let id = link.localFilePreview?.id {
            link.setFilePreviewItems(remaining, for: id, photosOnly: remaining.allSatisfy(\.isPhoto))
        }
        sentConfirmation = PortalConfirmation(startedAt: start)
    }

    private func animateIntoDock(_ arrival: PortalLink.PreviewArrival, from rect: CGRect) {
        guard let url = arrival.fileURL else { return }
        let original = PortalFilePreview.decode(arrival.preview.image).map {
            NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height))
        } ?? NSWorkspace.shared.icon(forFile: url.path)
        let image = NSImage(size: rect.size, flipped: false) { bounds in
            let radius = min(16, bounds.width * 0.13)
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).addClip()
            let scale = max(bounds.width / original.size.width, bounds.height / original.size.height)
            let size = CGSize(width: original.size.width * scale, height: original.size.height * scale)
            original.draw(in: CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                                     width: size.width, height: size.height))
            return true
        }
        let screenFrame = CGRect(x: screenRect.minX + rect.minX, y: screenRect.maxY - rect.maxY,
                                 width: rect.width, height: rect.height)
        // Dock observes the file operation and chooses the matching stack from the file URL.
        let progress = Progress.discreteProgress(totalUnitCount: 1)
        progress.kind = .file
        progress.fileOperationKind = .downloading
        progress.fileURL = url
        progress.setUserInfoObject(image, forKey: .fileAnimationImageKey)
        progress.setUserInfoObject(NSValue(rect: screenFrame), forKey: .fileAnimationImageOriginalRectKey)
        progress.publish()
        Task {
            try? await Task.sleep(for: .milliseconds(180))
            progress.completedUnitCount = 1
            try? await Task.sleep(for: .milliseconds(650))
            progress.unpublish()
        }
    }

    private func clipboardCard(at now: TimeInterval, animate: Bool) -> (frame: PreviewCardFrame, opacity: Double)? {
        guard let drag = link.clipboardDrag, drag.pull > Double(PortalAppearance.approachStart) else {
            clipboardArrival = nil
            return nil
        }
        let preview = PortalFilePreview(id: drag.id, pose: drag.pose, image: drag.preview.image, releasedAt: drag.releasedAt)
        let layout = preview.layout(in: screenRect.size, at: .right, receiving: drag.direction == .toMac,
                                    time: min(now, drag.confirmationAt ?? now), animate: animate)
        guard let confirmation = drag.confirmationAt, now >= confirmation else {
            return (.init(id: drag.id, data: drag.preview.image, layout: layout, fallbackSymbol: drag.preview.symbol), 1)
        }
        guard drag.direction == .toMac, drag.releasedAt != nil else { return nil }
        let elapsed = now - confirmation
        if !animate {
            clipboardArrival = ClipboardArrival(id: drag.id, destination: nil)
        } else if clipboardArrival?.id != drag.id || (clipboardArrival?.destination == nil && elapsed < 0.075) {
            clipboardArrival = ClipboardArrival(id: drag.id, destination: statusItemCenter())
        }
        guard let arrival = clipboardArrival,
              let sample = arrival.sample(from: layout, elapsed: elapsed) else { return nil }
        return (.init(id: drag.id, data: drag.preview.image, layout: sample.layout,
                      fallbackSymbol: drag.preview.symbol, arrivalScale: sample.scale), sample.opacity)
    }

    private func endClipboardFlight() {
        clipboardFlightPanel?.window.orderOut(nil)
        clipboardFlightPanel = nil
    }

    private func flightPanel(for frame: PreviewCardFrame?) -> NSPanel? {
        guard let frame, frame.arrivalScale != nil, let arrival = clipboardArrival,
              arrival.id == frame.id, let destination = arrival.destination else {
            if clipboardFlightPanel != nil { endClipboardFlight() }
            return nil
        }
        if let current = clipboardFlightPanel {
            if current.id == frame.id { return current.window }
            endClipboardFlight()
        }
        // Only the confirmed card crosses the menu bar. The desktop ripple and the drop
        // destination keep their existing window levels and input behavior.
        let card = frame.layout.rect
        let target = CGRect(origin: destination, size: CGSize(width: 1, height: 1))
        let padding = hypot(card.width, card.height) / 2 + 2 * PortalFilePreview.shadowRadius
        let path = card.union(target).insetBy(dx: -ClipboardArrival.maximumBend - padding, dy: -padding)
        let desktop = NSScreen.screens.reduce(CGRect.null) { $0.union($1.frame) }
        let bounds = CGRect(x: screenRect.minX + path.minX, y: screenRect.maxY - path.maxY,
                            width: path.width, height: path.height).intersection(desktop).integral
        guard !bounds.isEmpty else { return nil }
        let flight = EffectPanel(contentRect: bounds, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        flight.isOpaque = false
        flight.backgroundColor = .clear
        flight.hasShadow = false
        flight.ignoresMouseEvents = true
        flight.hidesOnDeactivate = false
        flight.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        flight.collectionBehavior = panel.collectionBehavior
        let content = NSView(frame: CGRect(origin: .zero, size: bounds.size))
        content.wantsLayer = true
        content.layer?.shadowColor = filePreviewView.layer?.shadowColor
        content.layer?.shadowOpacity = Float(PortalFilePreview.shadowOpacity)
        content.layer?.shadowRadius = PortalFilePreview.shadowRadius
        content.layer?.shadowOffset = CGSize(width: 0, height: -5)
        flight.contentView = content
        clipboardFlightPanel = (frame.id, flight)
        flight.orderFrontRegardless()
        Self.transferLog.notice("Clipboard arrival to menu bar at x \(destination.x), y \(destination.y), window level \(flight.level.rawValue)")
        return flight
    }

    private func drawIncomingFilePreview(at now: TimeInterval, animate: Bool) -> Bool {
        if let startedAt = queuedPreviewStartedAt, now - startedAt >= Self.queuedPreviewDuration, stackGrab == nil {
            hideQueuedPreview()
        }
        let ready = arrivingPreviews.filter { now >= $0.startsAt + 0.12 }
        if !ready.isEmpty {
            arrivingPreviews.removeAll { now >= $0.startsAt + 0.12 }
            if animate {
                for arrival in ready {
                    let base = arrival.preview.layout(in: screenRect.size, at: .right, receiving: true,
                                                      time: arrival.startsAt + 0.12, animate: true)
                    let origin = PortalFilePreview.stackLayout(for: arrival.stackIndex, in: base)
                    animateIntoDock(arrival, from: origin.rect)
                }
            }
        }
        var frames: [PreviewCardFrame]
        var fade = 1.0
        if let preview = link.remoteFilePreview {
            let base = preview.layout(in: screenRect.size, at: .right, receiving: true, time: now, animate: animate)
            if preview.items.isEmpty {
                frames = preview.image == nil ? [] : [.init(id: preview.id, data: preview.image, layout: base)]
            } else {
                frames = preview.items.enumerated().map { index, item in
                    let layout = PortalFilePreview.stackLayout(for: index, in: base)
                    return PreviewCardFrame(id: item.id, data: item.image ?? (index == 0 ? preview.image : nil), layout: layout, filename: item.name)
                }
            }
        } else if let first = arrivingPreviews.first {
            frames = arrivingPreviews.prefix(while: { $0.startsAt == first.startsAt })
                .prefix(PortalFilePreview.maxStackItems)
                .map { arrival in
                    let base = arrival.preview.layout(in: screenRect.size, at: .right, receiving: true, time: now, animate: animate)
                    let layout = PortalFilePreview.stackLayout(for: arrival.stackIndex, in: base)
                    return PreviewCardFrame(id: arrival.preview.id, data: arrival.preview.image, layout: layout, filename: arrival.fileURL?.lastPathComponent)
                }
            if !animate { fade = min(1, max(0, (first.startsAt + 0.12 - now) / 0.12)) }
        } else if let clipboard = clipboardCard(at: now, animate: animate) {
            frames = [clipboard.frame]
            fade = clipboard.opacity
        } else {
            frames = []
        }
        var stack = outgoingStackFrames(at: now, animate: animate)
        if let startedAt = queuedPreviewStartedAt, outgoingPreview == nil, stackGrab == nil {
            let opacity = min(1, max(0, (startedAt + Self.queuedPreviewDuration - now) / 0.2))
            for index in stack.indices { stack[index].opacity = opacity }
        }
        updateStackDragPanel(for: stack)
        stackFlights.removeAll { now >= $0.startedAt + $0.duration }
        if frames.first?.arrivalScale == nil {
            frames += stackFlights.flatMap { $0.frames(at: now) }
            frames += stack
        }
        let flight = flightPanel(for: frames.first)
        guard !frames.isEmpty || !previewCards.isEmpty else { return false }
        let host = flight?.contentView?.layer ?? filePreviewView.layer
        let hostFrame = flight?.frame ?? screenRect
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if flight != nil { filePreviewView.layer?.shadowPath = nil }
        for id in Set(previewCards.keys).subtracting(frames.map(\.id)) {
            previewCards.removeValue(forKey: id)?.layer.removeFromSuperlayer()
        }
        let silhouette = CGMutablePath()
        var hasTransparentCard = false
        for (index, frame) in frames.enumerated() {
            let existing = previewCards[frame.id]
            let card = existing ?? PreviewCard(at: now)
            if card.layer.superlayer !== host { host?.addSublayer(card.layer) }
            if existing == nil { previewCards[frame.id] = card }
            if existing == nil || card.data != frame.data {
                card.data = frame.data
                let fallback = frame.fallbackSymbol.flatMap { symbol in
                    NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(
                        .init(pointSize: 36, weight: .medium).applying(.init(paletteColors: [.white]))
                    )?.cgImage(forProposedRect: nil, context: nil, hints: nil)
                }
                let bitmap = frame.fallbackSymbol == nil ? PortalFilePreview.decode(frame.data) : PortalLink.ClipboardPreview.decode(frame.data)
                let typeIcon = bitmap == nil && frame.fallbackSymbol == nil ? frame.filename.flatMap { filename -> CGImage? in
                    let type = UTType(filenameExtension: (filename as NSString).pathExtension) ?? .data
                    var rect = CGRect(x: 0, y: 0, width: 128, height: 128)
                    return NSWorkspace.shared.icon(for: type).cgImage(forProposedRect: &rect, context: nil, hints: nil)
                } : nil
                card.transparent = bitmap.map(PortalFilePreview.hasAlpha) ?? (frame.fallbackSymbol == nil)
                card.layer.backgroundColor = card.transparent ? nil : NSColor(white: 0.17, alpha: 0.94).cgColor
                card.imageLayer.contentsGravity = card.transparent ? .resizeAspect : (fallback != nil && bitmap == nil ? .center : .resizeAspectFill)
                card.imageLayer.contents = bitmap ?? fallback ?? typeIcon ?? genericFileIcon
            }
            hasTransparentCard = hasTransparentCard || card.transparent
            let rect = animate && frame.arrivalScale == nil && !frame.isOutgoing
                ? frame.layout.entering(at: .right, in: screenRect.size, elapsed: now - card.readyAt)
                : frame.layout.rect
            let bounds = CGRect(origin: .zero, size: rect.size)
            let corner = min(16, rect.width * 0.13)
            if card.layer.bounds != bounds {
                card.layer.bounds = bounds
                card.layer.cornerRadius = corner
                card.imageLayer.frame = bounds
                card.imageLayer.cornerRadius = corner
            }
            card.layer.zPosition = CGFloat(frames.count - index)
            card.layer.opacity = Float(frame.opacity)
            card.layer.position = CGPoint(x: screenRect.minX + rect.midX - hostFrame.minX,
                                          y: screenRect.maxY - rect.midY - hostFrame.minY)
            let angle = -frame.layout.angle * .pi / 180
            let scale = frame.arrivalScale ?? 1
            card.layer.setAffineTransform(CGAffineTransform(rotationAngle: angle).scaledBy(x: scale, y: scale))
            let transform = CGAffineTransform(translationX: card.layer.position.x, y: card.layer.position.y)
                .rotated(by: angle).scaledBy(x: scale, y: scale).translatedBy(x: -bounds.midX, y: -bounds.midY)
            silhouette.addRoundedRect(in: bounds, cornerWidth: corner, cornerHeight: corner, transform: transform)
        }
        let shadowPath: CGPath? = hasTransparentCard ? nil : silhouette
        if host?.shadowPath != shadowPath {
            host?.shadowPath = shadowPath
        }
        host?.opacity = Float(fade)
        return flight == nil && !frames.isEmpty
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        let files = filenames.map { URL(fileURLWithPath: $0) }
        sender.reply(toOpenOrPrint: sendFiles(.urls(files)) ? .success : .failure)
    }

    private func sendFiles(_ payload: DroppedFiles, at dropPosition: CGPoint? = nil, dragSequence: Int? = nil) -> Bool {
        guard !link.requestSetupIfUnpaired(), canReceiveDrop else { return false }
        if case let .urls(files) = payload, files.isEmpty { return false }
        let peer = link.pairedTransferQueueID
        let connectedAtDrop = link.status == .connected
        preview = nil
        let startedAt = CACurrentMediaTime()
        let batchID = UUID()
        let relativeY = dropPosition.flatMap {
            screenRect.height > 0 ? Double((screenRect.maxY - $0.y) / screenRect.height) : nil
        }
        let immediateFiles: [URL]
        if case let .urls(files) = payload { immediateFiles = files } else { immediateFiles = [] }
        sendingStartedAt = connectedAtDrop ? startedAt : nil
        if link.localFilePreview?.releasedAt != nil { link.clearFilePreview() }
        if !screenRect.isEmpty, link.canPreviewFiles {
            publishDragPosition(at: dropPosition ?? CGPoint(x: screenRect.maxX, y: screenRect.midY))
        }
        let previewID = dragPositionID
        let inspected = dragPreview?.files
        let artwork = dragPreview?.artwork ?? DragArtwork()
        link.releaseFilePreview(at: startedAt)
        hideQueuedPreview()
        if connectedAtDrop {
            outgoingPreview = makeOutgoingPreview(for: immediateFiles, at: relativeY ?? 0.5, startedAt: startedAt)
            if let inspected, !inspected.isEmpty { outgoingPreview?.items = inspected.map(\.item) }
        } else {
            activeQueueBatch = batchID
            showQueuedPreview(for: immediateFiles, at: dropPosition, startedAt: startedAt, batchID: batchID)
        }
        dragPositionID = nil
        sentConfirmation = nil
        let drag = dragSequence.map { "drag \($0)" } ?? "open files"
        sendingFiles = Task {
            if connectedAtDrop { link.setPortalPull(0.84) }
            transferMessage = connectedAtDrop ? "Sending files to iPhone…" : "Queuing files…"
            var sent = 0
            var total = 0
            var scratch: URL?
            var thumbnail: Task<Void, Never>?
            defer {
                thumbnail?.cancel()
                if let scratch { try? FileManager.default.removeItem(at: scratch) }
                activeQueueBatch = nil
                cancelledQueueBatch = nil
                outgoingPreview = nil
                sendingFiles = nil
                link.setPortalPull(nil)
                Task {
                    await refreshPendingQueue()
                    startPendingTransfers()
                }
            }
            do {
                let files: [URL]
                switch payload {
                case let .urls(urls):
                    files = urls
                case let .promises(promises):
                    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                            attributes: [.posixPermissions: 0o700])
                    scratch = folder
                    files = try await FilePromiseDelivery().receive(promises, in: folder)
                }
                total = files.count
                try Task.checkCancellation()
                if !connectedAtDrop || link.status != .connected || !link.supportsMacFileTransfer {
                    guard let peer, link.pairedTransferQueueID == peer else { throw FileTransferError.disconnected }
                    activeQueueBatch = batchID
                    outgoingPreview = nil
                    if case .promises = payload, connectedAtDrop || queuedPreviewStartedAt != nil {
                        showQueuedPreview(for: files, at: dropPosition, startedAt: startedAt, batchID: batchID)
                    } else if connectedAtDrop {
                        showQueuedPreview(for: files, at: dropPosition, startedAt: startedAt, batchID: batchID)
                    }
                    let count = try await pendingTransfers.enqueue(files, for: peer, batchID: batchID, relativeY: relativeY)
                    try Task.checkCancellation()
                    transferMessage = "Queued: \(count)"
                    link.clearFilePreview()
                    sendingStartedAt = nil
                    if link.status != .connected, webPush.isConfigured(for: peer) {
                        Task {
                            guard link.pairedTransferQueueID == peer, link.status != .connected else { return }
                            do { try await webPush.send(to: peer, fileCount: count) }
                            catch { Self.transferLog.error("Could not send a queued-transfer web notification") }
                        }
                    }
                    return
                }
                if case .promises = payload {
                    outgoingPreview?.items = makeOutgoingPreview(for: files, at: relativeY ?? 0.5, startedAt: startedAt).items
                }
                let itemIDs: [UUID?]
                if let previewID {
                    let ids = await prepareDroppedPreview(for: files, id: previewID, inspected: inspected)
                    itemIDs = ids
                    thumbnail = Task { await sendDroppedPreviews(for: files, itemIDs: ids, id: previewID, artwork: artwork) }
                } else {
                    itemIDs = Array(repeating: nil, count: files.count)
                }
                Self.transferLog.notice("Sending \(total) file(s) to iPhone for \(drag, privacy: .public)")
                var confirmationAt: TimeInterval?
                for (index, file) in files.enumerated() {
                    confirmationAt = try await link.sendMacFile(at: file, final: index == files.count - 1,
                                                              previewID: itemIDs[index], onSaved: confirmOutgoingFile)
                    sent += 1
                }
                if finishDroppedPreview(at: confirmationAt, thumbnail: thumbnail, scratch: scratch) {
                    thumbnail = nil
                    scratch = nil
                }
                transferMessage = "Saved on iPhone: \(sent)"
                Self.transferLog.notice("iPhone confirmed \(sent) file(s) for \(drag, privacy: .public)")
            } catch {
                hideQueuedPreview()
                link.abortOutgoingBatch()
                link.clearFilePreview()
                sendingStartedAt = nil
                if let peer { await discardCancelledBatch(for: peer) }
                if error is CancellationError || Task.isCancelled { return }
                Self.transferLog.error("iPhone transfer for \(drag, privacy: .public) stopped after \(sent) of \(total) file(s): \(error.localizedDescription, privacy: .private)")
                let message = "Transfer to iPhone interrupted"
                let progress = total > 0 ? "iPhone confirmed \(sent) of \(total) files." : nil
                transferMessage = progress.map { "\(message). \($0)" } ?? message
                let details = [progress, transferFailureDetail(for: error)].compactMap { $0 }
                showTransferFailure(message, detail: details.joined(separator: "\n"))
            }
        }
        return true
    }

    private func transferFailureDetail(for error: Error) -> String {
        switch error as? FileTransferError {
        case .disconnected: "Connection lost. Open Portal on iPhone and wait for it to connect."
        case .updatePhone: "Update Portal on iPhone to receive files."
        case .busy: "Wait for the current transfer to finish."
        case .readFailed: "Portal couldn’t read the file."
        case .saveFailed: "iPhone couldn’t save the file."
        default: error.localizedDescription
        }
    }

    private func showTransferFailure(_ message: String, detail: String) {
        transferFailurePanel?.close()
        let notice = TransferFailurePanel(message: message, detail: detail)
        transferFailurePanel = notice
        // A Finder drag can leave Portal Edge inactive when the transfer fails.
        notice.orderFrontRegardless()
    }

    private func clearPendingQueueStatus() {
        pendingRetry = nil
        hasQueuedTransfers = false
        queueMessage = nil
    }

    private func refreshPendingQueue() async {
        guard let peer = link.pairedTransferQueueID else {
            clearPendingQueueStatus()
            return
        }
        do {
            let batch = try await pendingTransfers.next(for: peer)
            guard link.pairedTransferQueueID == peer else { return }
            pendingRetry = batch?.requiresRetry == true ? batch?.files.first : nil
            hasQueuedTransfers = batch != nil
            queueMessage = if batch == nil { nil }
                else if pendingRetry != nil { "Delivery unconfirmed" }
                else { pendingQueueError ?? (link.status == .connected ? "Files queued" : "Queued files are waiting for iPhone") }
        } catch {
            guard link.pairedTransferQueueID == peer else { return }
            pendingRetry = nil
            hasQueuedTransfers = false
            queueMessage = "Couldn’t read the transfer queue"
        }
    }

    @objc private func cancelPendingTransfers() {
        cancelQueuedTransfers()
    }

    private func cancelQueuedTransfers(batchID: UUID? = nil) {
        guard sendingFiles == nil, let peer = link.pairedTransferQueueID else { return }
        let hadPreview = queuedFilePreview != nil
        if hadPreview { retractOutgoingStack() }
        sendingFiles = Task {
            defer {
                sendingFiles = nil
                Task {
                    await refreshPendingQueue()
                    if batchID != nil { startPendingTransfers() }
                }
            }
            do {
                if !hadPreview, let batch = try await pendingTransfers.next(for: peer), !screenRect.isEmpty {
                    let fallback = makeOutgoingPreview(for: batch.files.map(\.url), at: batch.relativeY ?? 0.5,
                                                       startedAt: CACurrentMediaTime())
                    retractOutgoingStack(fallback: fallback)
                }
                try await pendingTransfers.discard(for: peer, batchID: batchID)
                pendingQueueError = nil
                transferMessage = "Queued transfers canceled"
            } catch {
                transferMessage = error.localizedDescription
            }
        }
    }

    private func discardCancelledBatch(for peer: String) async {
        guard let batchID = cancelledQueueBatch else { return }
        do {
            try await pendingTransfers.discard(for: peer, batchID: batchID)
            pendingQueueError = nil
        } catch {
            pendingQueueError = "Couldn’t cancel queued files"
            transferMessage = error.localizedDescription
        }
    }

    @objc private func retryPendingTransfer() {
        guard sendingFiles == nil, let file = pendingRetry, let peer = link.pairedTransferQueueID else { return }
        statusPopover.performClose(nil)
        let alert = NSAlert()
        alert.messageText = "Retry sending “\(file.name)”?"
        alert.informativeText = "If iPhone already saved this file, retrying may create a copy."
        alert.addButton(withTitle: "Retry")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            do {
                try await pendingTransfers.retry(file, for: peer)
                startPendingTransfers()
            } catch {
                queueMessage = error.localizedDescription
            }
        }
    }

    private func startPendingTransfers() {
        guard stackGrab == nil, sendingFiles == nil, link.status == .connected, link.supportsMacFileTransfer,
              let peer = link.pairedTransferQueueID else { return }
        sendingFiles = Task {
            defer {
                let resumeQueue = cancelledQueueBatch != nil
                link.setPortalPull(nil)
                activeQueueBatch = nil
                cancelledQueueBatch = nil
                outgoingPreview = nil
                sendingFiles = nil
                Task {
                    await refreshPendingQueue()
                    if resumeQueue { startPendingTransfers() }
                }
            }
            do {
                while !Task.isCancelled, link.status == .connected, link.supportsMacFileTransfer, link.pairedTransferQueueID == peer,
                      let batch = try await pendingTransfers.next(for: peer), !batch.requiresRetry {
                    guard link.status == .connected, link.supportsMacFileTransfer,
                          link.pairedTransferQueueID == peer else { return }
                    pendingQueueError = nil
                    try await sendPendingBatch(batch, for: peer)
                }
            } catch {
                link.abortOutgoingBatch()
                link.clearFilePreview()
                sendingStartedAt = nil
                await discardCancelledBatch(for: peer)
                if !Task.isCancelled {
                    let detail = transferFailureDetail(for: error)
                    pendingQueueError = "Queue paused: \(detail)"
                    Self.transferLog.error("Queued transfer stopped: \(error.localizedDescription, privacy: .private)")
                    showTransferFailure("Transfer queue paused", detail: detail)
                }
            }
        }
    }

    private func sendPendingBatch(_ batch: PendingMacTransfers.Batch, for peer: String) async throws {
        try Task.checkCancellation()
        guard link.status == .connected, link.pairedTransferQueueID == peer else { throw FileTransferError.disconnected }
        hideQueuedPreview()
        let files = batch.files.map(\.url)
        let now = CACurrentMediaTime()
        activeQueueBatch = batch.id
        outgoingPreview = makeOutgoingPreview(for: files, at: batch.relativeY ?? 0.5, startedAt: now)
        sendingStartedAt = now
        sentConfirmation = nil
        link.setPortalPull(0.84)
        link.clearFilePreview()
        var ids = Array<UUID?>(repeating: nil, count: files.count)
        var thumbnail: Task<Void, Never>?
        defer { thumbnail?.cancel() }
        if link.canPreviewFiles, !screenRect.isEmpty {
            let y = screenRect.maxY - screenRect.height * (batch.relativeY ?? 0.5)
            let id = publishDragPosition(at: CGPoint(x: screenRect.maxX, y: y))
            dragPositionID = nil
            let itemIDs = await prepareDroppedPreview(for: files, id: id)
            ids = itemIDs
            link.releaseFilePreview(at: now)
            thumbnail = Task { await sendDroppedPreviews(for: files, itemIDs: itemIDs, id: id, artwork: DragArtwork()) }
        }
        var confirmedAt: TimeInterval?
        for (index, file) in batch.files.enumerated() {
            confirmedAt = try await link.sendMacFile(at: file.url, named: file.name, final: index == files.count - 1,
                                                     previewID: ids[index], onSaved: confirmOutgoingFile) {
                try await self.pendingTransfers.markAttempt(file, for: peer)
            }
            try await pendingTransfers.acknowledge(file, for: peer)
        }
        activeQueueBatch = nil
        if finishDroppedPreview(at: confirmedAt, thumbnail: thumbnail) { thumbnail = nil }
        transferMessage = "Delivered from queue: \(files.count)"
        if let end = sentConfirmation?.endsAt {
            try await Task.sleep(for: .seconds(max(0, end - CACurrentMediaTime())))
        }
    }

    private func updateFileReception(_ event: PortalLink.FileReception, at now: CFTimeInterval) {
        switch event {
        case let .started(startedAt):
            transferStartedAt = startedAt ?? now
            confirmation = nil
        case let .saved(_, _, _, confirmationAt, final):
            if final { confirmation = PortalConfirmation(startedAt: confirmationAt ?? now) }
        case .interrupted, .photoSaveFailed:
            transferStartedAt = nil
        }
    }

    @objc private func tick() {
        let now = CACurrentMediaTime()
        updateStatusImage(at: now)
        guard !screenRect.isEmpty, !displayAsleep, !sessionInactive else { return }

        if tutorial?.ready == true, tutorial?.returning == false, tutorial?.dismissed == false {
            updateTrialHitPanel(at: now)
        }
        let pointer = NSEvent.mouseLocation
        updateDropPanel(pointer: pointer, at: now)
        if link.trialPull != nil {
            if incomingTrialStartedAt == nil {
                incomingTrialStartedAt = now
                preview = nil
            }
        } else {
            incomingTrialStartedAt = nil
        }
        let demoDistance = previewDistance(at: now)
        let animate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let showsPreviewOnOverlay = drawIncomingFilePreview(at: now, animate: animate)
        let dragPoint = dropRelease?.pointer ?? pointer
        let isTargeted = dropView.isTargeted || dropView.isPreparingDrop || dropRelease?.wasTargeted == true
        let dragPull = canTargetDrop && isOverDropArea(dragPoint) && isTargeted
            ? EdgeHover.dropPull(at: dragPoint, on: screenRect) : 0
        let activelySending = sendingFiles?.isCancelled == false && outgoingPreview != nil
        let opensForRetraction = !activelySending && stackFlights.contains { $0.opensPortal && now - $0.startedAt < 0.26 }
        let localDirection = preview?.direction ?? (opensForRetraction ? .exit : .entrance)
        let finishedSending = sentConfirmation.map { now >= $0.endsAt } ?? false
        if finishedSending {
            self.sentConfirmation = nil
            if !activelySending { sendingStartedAt = nil }
        }
        let sending = activelySending || sentConfirmation != nil
        let retractionPull = stackGrab.map { EdgeHover.dropPull(at: $0.pointer, on: screenRect) }
        let localPull = sending || queuedPreviewStartedAt != nil || opensForRetraction ? retractionPull ?? 0.84
            : demoDistance.map { EdgeHover.pull(at: $0) } ?? dragPull
        if PortalAppearance.approach(at: Float(localPull)) > 0 {
            if localStartedAt == nil { localStartedAt = now }
        } else {
            localStartedAt = nil
        }
        let advertisedPull: Double? = activelySending ? 0.84 : (dragPull > 0 ? dragPull : nil)
        link.setPortalPull(advertisedPull)
        if sendingFiles == nil, dropRelease == nil {
            if dragPull > 0 { trackDragPosition(at: pointer) }
            else { clearDragPosition() }
        }

        let finished = confirmation.map { now >= $0.endsAt } ?? false
        if finished {
            confirmation = nil
            transferStartedAt = nil
        }
        let activeIncomingStart = link.remoteFilePreview?.releasedAt ?? transferStartedAt
        let incomingPull = link.remotePortalPull ?? (activeIncomingStart == nil ? nil : 0.84)
        if incomingPull != nil {
            if incomingStartedAt == nil { incomingStartedAt = now }
        } else {
            incomingStartedAt = nil
        }
        let hasIncoming = !sending && incomingStartedAt != nil
        let clipboard = !sending && !hasIncoming && dragPull == 0 && preview == nil
            ? link.clipboardDrag.flatMap { $0.pull > Double(PortalAppearance.approachStart) ? $0 : nil } : nil
        let clipboardClosing = clipboard?.confirmationAt.map { now >= $0 } ?? false
        let ordinaryTarget = clipboardClosing ? 0 : (clipboard?.pull ?? (hasIncoming ? incomingPull ?? 0 : localPull))
        let trialActive = tutorial?.dismissed == false
        if trialActive { publishTrialDrag() }
        if let trialConfirmation, now >= trialConfirmation.endsAt { self.trialConfirmation = nil }
        let target = max(ordinaryTarget, trialActive ? trialPull : link.trialPull ?? 0)
        let openedAt = clipboard?.beganAt ?? (hasIncoming ? incomingStartedAt : localStartedAt)
            ?? (trialActive ? tutorial?.effectStartedAt : incomingTrialStartedAt)
        if (finished || finishedSending) && openedAt == nil {
            glowPull = PortalPull(at: now)
            ripplePull = PortalPull(at: now)
            glowStartedAt = nil
        }
        let visibleConfirmation = clipboard == nil ? ((hasIncoming ? confirmation : sentConfirmation) ?? trialConfirmation)
            : clipboard?.confirmationAt.map { PortalConfirmation(startedAt: $0) }
        let visibleTransferStart = clipboard?.releasedAt ?? (hasIncoming ? activeIncomingStart : (sendingStartedAt ?? queuedPreviewStartedAt))
        let receipt = PortalConfirmation.sample(at: now, transferringSince: visibleTransferStart,
                                                confirmation: visibleConfirmation, animate: animate)
        if let openedAt {
            if glowStartedAt != openedAt { gradient = PortalGradient(at: now) }
            glowStartedAt = openedAt
            if let clipboard { glowDirection = clipboard.direction == .toMac ? .exit : .entrance }
            else if hasIncoming || incomingTrialStartedAt != nil { glowDirection = .exit }
            else if trialActive && ordinaryTarget == 0 {
                glowDirection = tutorial?.dragging == true || tutorial?.returning == true ? .entrance : .exit
            } else { glowDirection = localDirection }
        }
        gradient.update(pull: openedAt == nil ? 0 : target, at: now)
        glowPull.retarget(to: openedAt == nil ? 0 : target, at: now)
        let glow = Float(glowPull.value(at: now))
        let approach = PortalAppearance.approach(at: glow)
        let intensity = PortalAppearance.intensity(at: approach)

        // Starting or stopping ScreenCaptureKit can synchronously touch the window server.
        // Wait until AppKit finishes the drag before reconfiguring the stream.
        let trackingDrop = !dropPanel.ignoresMouseEvents
        let canRefract = screenAccess && rippleEnabled && animate && displayID != nil
            && (!trackingDrop || capture.frame != nil)
        let wantsCapture = canRefract && (target > 0 || ripplePresentation != .hidden)
        let needsCapture = wantsCapture && captureSize != .zero
        let needsGlow = visibleConfirmation != nil
            || (openedAt != nil && target > Double(PortalAppearance.approachStart)) || approach > 0
        // The separate drop destination stays registered above this panel.
        if needsGlow || needsCapture || showsPreviewOnOverlay || trialHosting != nil {
            if !panel.isVisible { panel.orderFrontRegardless() }
        } else if panel.isVisible {
            panel.orderOut(nil)
        }
        if !needsGlow && !needsCapture {
            glowStartedAt = nil
            if !trackingDrop { capture.update(nil, at: now) }
            hideRipple(at: now)
            view.isHidden = true
            return
        }

        let captureTarget = needsCapture ? displayID.map {
            DesktopCapture.Target(displayID: $0, overlayWindow: CGWindowID(clamping: panel.windowNumber),
                                  width: Int(captureSize.width), height: Int(captureSize.height))
        } : nil
        if !trackingDrop { capture.update(captureTarget, at: now) }
        let pulsePhase = PortalPulse.phase(at: link.synchronizedTime(now))
        let breath = PortalPulse.transferBreath(for: receipt, animate: animate)
        let rippleTarget = target > Double(PortalAppearance.approachStart) ? target : 0
        let refraction = drawRipple(toward: rippleTarget, enabled: needsCapture,
                                    pulse: SIMD2(pulsePhase, breath), visibility: receipt.visibility, at: now)

        let height = view.bounds.height
        let strength = receipt.intensity(from: intensity)
        let sinceOpen = now - (glowStartedAt ?? now)
        let showsTrialLight = ordinaryTarget == 0 && (trialActive || incomingTrialStartedAt != nil || trialConfirmation != nil)
        var gradientFrame = gradient.frame(at: now, steady: showsTrialLight)
        gradientFrame.w = breath
        let frame = EffectFrame(
            geometry: SIMD4(Float(view.bounds.width), Float(height), Float(height / 2), strength),
            motion: SIMD4(Float(sinceOpen), gradientFrame.x, animate ? 1 : 0, 0),
            approach: max(approach, receipt.tint * 0.83),
            pulsePhase: pulsePhase,
            pulsePull: canRefract ? refraction : glow,
            exitAmount: glowDirection.rawValue,
            gradient: gradientFrame,
            confirmation: receipt
        )
        view.isHidden = false
        view.submit { [renderer = renderer!] in renderer.draw(frame, into: $0) }
    }

    private func drawRipple(toward target: Double, enabled: Bool, pulse: SIMD2<Float>, visibility: Float,
                            at now: CFTimeInterval) -> Float {
        guard enabled else {
            hideRipple(at: now)
            return 0
        }

        let desktop = capture.frame
        if target > 0, desktop != nil {
            switch ripplePresentation {
            case .hidden, .clearing: ripplePresentation = .priming(UUID())
            case .restoring: ripplePresentation = .ready
            default: break
            }
        } else if case .priming = ripplePresentation {
            ripplePresentation = .clearing(UUID())
        }

        ripplePull.retarget(to: ripplePresentation == .ready ? target : 0, at: now)
        let pull = Float(ripplePull.value(at: now))
        if ripplePresentation == .ready && target == 0 && pull <= PortalAppearance.approachStart {
            ripplePresentation = .restoring(UUID())
        }

        if desktop == nil {
            switch ripplePresentation {
            case .ready, .restoring: ripplePresentation = .clearing(UUID())
            default: break
            }
        }

        let presentation = ripplePresentation
        let onPresented: (@Sendable () -> Void)?
        switch presentation {
        case .hidden: return 0
        case .ready: onPresented = nil
        case .priming, .restoring, .clearing:
            // Each transition waits for an actual presentation. A newer stroke can supersede it.
            onPresented = { [weak self] in
                Task { @MainActor in
                    self?.rippleFramePresented(presentation)
                }
            }
        }

        let image: DesktopFrame?
        if case .clearing = presentation { image = nil } else { image = desktop }
        let strength = presentation == .ready
            ? PortalAppearance.intensity(at: PortalAppearance.approach(at: pull)) * visibility : 0
        let frame = DesktopRippleRenderer.Frame(
            desktop: image,
            uniforms: SIMD4(Float(screenRect.width), Float(screenRect.height), pull, strength),
            contentBounds: rippleContentBounds,
            pulse: pulse,
            onPresented: onPresented
        )
        rippleView.isHidden = false
        rippleView.submit { [rippleRenderer = rippleRenderer!] in rippleRenderer.draw(frame, into: $0) }
        return pull
    }

    private func rippleFramePresented(_ presentation: RipplePresentation) {
        guard ripplePresentation == presentation else { return }
        switch presentation {
        case .priming:
            Self.rippleLog.debug("Flat desktop presented before bending")
            ripplePresentation = .ready
        case .restoring:
            Self.rippleLog.debug("Flat desktop restored before removing the capture")
            ripplePresentation = .clearing(UUID())
        case .clearing:
            Self.rippleLog.debug("Desktop capture removed")
            hideRipple(at: CACurrentMediaTime())
        default: break
        }
    }

    private func hideRipple(at now: CFTimeInterval) {
        ripplePresentation = .hidden
        ripplePull = PortalPull(at: now)
        rippleView.isHidden = true
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let mouseDragMonitor { NSEvent.removeMonitor(mouseDragMonitor) }
        timer?.invalidate()
        link.setMacCubeDiscoveryActive(false)
        link.setActive(false)
    }
}

@main
private enum PortalEdgeMac {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = EdgePortal()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
