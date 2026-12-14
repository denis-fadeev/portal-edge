import SwiftUI
import UniformTypeIdentifiers

struct PortalCameraButton: View {
    let action: () -> Void

    var body: some View {
        PortalFooterAction(label: "Take Photo", symbol: "camera.fill", action: action)
    }
}

struct PortalCameraPicker: UIViewControllerRepresentable {
    let finish: (UIImage?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    func makeUIViewController(context: Context) -> UIViewController {
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            let coordinator = context.coordinator
            Task { @MainActor in coordinator.complete(with: nil) }
            return UIViewController()
        }
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier]
        picker.cameraCaptureMode = .photo
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {
        context.coordinator.finish = finish
    }

    @MainActor
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        var finish: (UIImage?) -> Void
        private var didFinish = false

        init(finish: @escaping (UIImage?) -> Void) { self.finish = finish }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            complete(with: info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            complete(with: nil)
        }

        func complete(with image: UIImage?) {
            guard !didFinish else { return }
            didFinish = true
            finish(image)
        }
    }
}
