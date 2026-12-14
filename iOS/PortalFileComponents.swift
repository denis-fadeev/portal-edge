import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

struct PortalBlankFilePage: View {
    var body: some View {
        Canvas { context, size in
            let width = size.width
            let height = size.height
            let fold = width * 0.24
            let corner = min(4, width * 0.06)
            var page = Path()
            page.move(to: CGPoint(x: corner, y: 0))
            page.addLine(to: CGPoint(x: width - fold, y: 0))
            page.addLine(to: CGPoint(x: width, y: fold))
            page.addLine(to: CGPoint(x: width, y: height - corner))
            page.addQuadCurve(to: CGPoint(x: width - corner, y: height), control: CGPoint(x: width, y: height))
            page.addLine(to: CGPoint(x: corner, y: height))
            page.addQuadCurve(to: CGPoint(x: 0, y: height - corner), control: CGPoint(x: 0, y: height))
            page.addLine(to: CGPoint(x: 0, y: corner))
            page.addQuadCurve(to: CGPoint(x: corner, y: 0), control: .zero)
            page.closeSubpath()
            context.fill(page, with: .color(.white))

            var dogEar = Path()
            dogEar.move(to: CGPoint(x: width - fold, y: 0))
            dogEar.addLine(to: CGPoint(x: width, y: fold))
            dogEar.addLine(to: CGPoint(x: width - fold + corner, y: fold))
            dogEar.addQuadCurve(to: CGPoint(x: width - fold, y: fold - corner),
                                control: CGPoint(x: width - fold, y: fold))
            dogEar.closeSubpath()
            context.fill(dogEar, with: .color(Color(white: 0.88)))
        }
        .accessibilityHidden(true)
    }
}

struct PortalFooterAction: View {
    static let diameter: CGFloat = 44
    static let spacing: CGFloat = 10
    static let contentPadding: CGFloat = 8
    static let reservedHeight = diameter + spacing + contentPadding
    static let toastSpacing: CGFloat = 6

    let label: LocalizedStringKey
    let symbol: String
    var busy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label {
                Text(label)
                    .fontWeight(.regular)
            } icon: {
                Image(systemName: symbol)
                    .opacity(busy ? 0 : 1)
                    .overlay {
                        if busy { ProgressView().controlSize(.small) }
                    }
                    .accessibilityHidden(true)
            }
            .labelStyle(.titleAndIcon)
        }
        .accessibilityLabel(Text(label))
        .accessibilityValue(busy ? Text("Opening file") : Text(""))
        .buttonStyle(FooterActionStyle())
        .disabled(busy)
    }

    struct FooterActionStyle: ButtonStyle {
        @ScaledMetric(relativeTo: .body) private var labelSize: CGFloat = 17
        var leadingInset: CGFloat = 16

        func makeBody(configuration: Configuration) -> some View {
            let label = configuration.label
                .font(.system(size: min(labelSize, 34), weight: .medium))
                .lineLimit(1)
                .padding(.leading, leadingInset)
                .padding(.trailing, 16)
                .frame(minWidth: PortalFooterAction.diameter)
                .frame(height: PortalFooterAction.diameter)
                .contentShape(.capsule)
            label.modifier(PortalFooterCapsule(isPressed: configuration.isPressed))
        }
    }
}

struct PortalUnburnButton: View {
    private static let ringDiameter: CGFloat = 32
    private static let ringStroke: CGFloat = 3
    private static let inset = (PortalFooterAction.diameter - ringDiameter) / 2

    let progress: Double
    let seconds: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                ZStack {
                    Circle().strokeBorder(.primary.opacity(0.16), lineWidth: Self.ringStroke)
                    Circle().inset(by: Self.ringStroke / 2)
                        .trim(from: 0, to: progress)
                        .stroke(.primary, style: StrokeStyle(lineWidth: Self.ringStroke, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Text(seconds, format: .number)
                        .font(.system(size: 15, weight: .semibold).monospacedDigit())
                }
                .frame(width: Self.ringDiameter, height: Self.ringDiameter)
                .accessibilityHidden(true)
                Text("Unburn").fontWeight(.regular)
            }
        }
        .buttonStyle(PortalFooterAction.FooterActionStyle(leadingInset: Self.inset))
        .accessibilityLabel("Unburn")
        .accessibilityValue(Text("\(seconds) seconds remaining"))
    }
}

struct PortalBurnFooter: ViewModifier {
    static let duration: TimeInterval = 0.22
    static let travel: CGFloat = 32

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let hidden: Bool

    func body(content: Content) -> some View {
        let offset = hidden && !reduceMotion ? Self.travel : 0
        let opacity = hidden ? 0.0 : 1.0
        return content
            .geometryGroup()
            .animation(.easeInOut(duration: Self.duration)) { footer in
                footer.visualEffect { effect, _ in
                    effect.offset(y: offset).opacity(opacity)
                }
            }
            .allowsHitTesting(!hidden)
            .accessibilityHidden(hidden)
    }
}

struct PortalRecoveryCue: Equatable {
    let startedAt: TimeInterval
    let reduceMotion: Bool

    var noticeAt: TimeInterval { startedAt + (reduceMotion ? 0 : 0.34) }
    var animation: Animation { reduceMotion ? .easeOut(duration: 0.2) : .bouncy(duration: 0.55, extraBounce: 0.12) }

    static func transition(bottomInset: CGFloat, reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : .asymmetric(
            insertion: .offset(y: bottomInset + PortalFooterAction.diameter),
            removal: .offset(y: 14).combined(with: .opacity)
        )
    }
}

struct PortalRecoveryPlume: View {
    let cue: PortalRecoveryCue?
    let bottomInset: CGFloat
    @State private var finishedCue: PortalRecoveryCue?

    private static let duration: TimeInterval = 1.42

    var body: some View {
        let active = cue.flatMap { $0.reduceMotion || $0 == finishedCue ? nil : $0 }
        let reach = bottomInset + PortalFooterAction.diameter + 60
        GeometryReader { geometry in
            TimelineView(.animation(minimumInterval: 1.0 / 60, paused: active == nil)) { _ in
                let age = active.map { (CACurrentMediaTime() - $0.startedAt) / Self.duration } ?? 0
                let frame = if age > 0 && age < 1 {
                    EffectFrame(geometry: SIMD4(Float(geometry.size.height), Float(geometry.size.width), Float(reach), 1),
                                motion: SIMD4(Float(age), 0, 0, 0))
                } else { EffectFrame() }
                PortalLight(frame: frame, pass: .recovery)
            }
        }
        .frame(height: reach + 110)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: active) {
            guard let active else { return }
            do { try await Task.sleep(for: .seconds(max(0, active.startedAt + Self.duration - CACurrentMediaTime()))) }
            catch { return }
            guard !Task.isCancelled else { return }
            finishedCue = active
        }
    }
}

struct PortalFooterCapsule: ViewModifier {
    var isPressed = false
    var interactive = true

    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.glassEffect(.regular.interactive(interactive), in: .capsule)
        } else {
            content.background(.regularMaterial, in: .capsule)
                .opacity(isPressed ? 0.75 : 1)
        }
    }
}

struct PortalChooseFileButton: View {
    let importing: Bool
    let action: () -> Void
    private static let documentSymbol = UIImage(systemName: "doc.fill.badge.plus") != nil
        ? "doc.fill.badge.plus" : "doc.badge.plus"

    var body: some View {
        PortalFooterAction(label: "Choose File", symbol: Self.documentSymbol, busy: importing, action: action)
    }
}

struct PortalOpenDocumentPicker: UIViewControllerRepresentable {
    let finish: (URL?) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: false)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {
        context.coordinator.finish = finish
    }

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        var finish: (URL?) -> Void
        private var finished = false

        init(finish: @escaping (URL?) -> Void) { self.finish = finish }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            complete(urls.first)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            complete(nil)
        }

        private func complete(_ url: URL?) {
            guard !finished else { return }
            finished = true
            finish(url)
        }
    }
}

final class PortalFilePreviewLease {
    private let access: PortalFileAccess
    private let presenter: Presenter?

    init(_ access: PortalFileAccess) {
        self.access = access
        presenter = access.isExternal ? Presenter(url: access.url) : nil
        if let presenter { NSFileCoordinator.addFilePresenter(presenter) }
    }

    deinit {
        if let presenter { NSFileCoordinator.removeFilePresenter(presenter) }
    }

    private final class Presenter: NSObject, NSFilePresenter {
        let presentedItemURL: URL?
        let presentedItemOperationQueue = OperationQueue.main

        init(url: URL) { presentedItemURL = url }
    }
}
