import Foundation
import ImageIO
import os
import QuickLookThumbnailing
import UniformTypeIdentifiers

struct PortalSharePayload: Sendable {
    static let maxItems = 12
    private static let maxTextBytes = 2 * 1024 * 1024

    struct File: Sendable {
        let url: URL
        let title: String
        let kind: Kind
        let byteCount: Int?
    }

    enum Kind: Sendable {
        case image, document, text(String), link(String)
    }

    let files: [File]
    private let workspace: Workspace

    @MainActor static func receive(_ inputItems: [Any]) async throws -> Self {
        let items = inputItems.compactMap { $0 as? NSExtensionItem }
        let sources = items.flatMap { item -> [Source] in
            if let attachments = item.attachments, !attachments.isEmpty {
                let text = attachments.count == 1 ? item.attributedContentText?.string : nil
                return attachments.map { .provider($0, text: text) }
            }
            if let text = item.attributedContentText?.string, !text.isEmpty { return [.text(text)] }
            return []
        }
        guard (1...maxItems).contains(sources.count) else { throw Failure.itemCount }
        let workspace = try Workspace()
        var files: [File] = []
        for source in sources {
            try Task.checkCancellation()
            switch source {
            case let .provider(provider, text):
                files.append(try await receive(provider, text: text, in: workspace))
            case let .text(text):
                files.append(try textFile(text, in: workspace))
            }
        }
        return Self(files: files, workspace: workspace)
    }

    @MainActor func leadingThumbnail() async -> CGImage? {
        guard let file = files.first else { return nil }
        switch file.kind {
        case .image:
            return await Task.detached(priority: .utility) {
                let options = [kCGImageSourceShouldCache: false] as CFDictionary
                guard let source = CGImageSourceCreateWithURL(file.url as CFURL, options) else { return nil as CGImage? }
                return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 480
                ] as CFDictionary)
            }.value
        case .document:
            let type = UTType(filenameExtension: file.url.pathExtension) ?? .data
            if type.conforms(to: .pdf) {
                let bitmap = await Task.detached(priority: .utility) {
                    PortalFilePreview.pdfThumbnail(CGPDFDocument(file.url as CFURL), pixelLimit: 480)
                }.value
                if let bitmap { return bitmap }
            }
            if !type.conforms(to: .archive) {
                let request = QLThumbnailGenerator.Request(fileAt: file.url, size: CGSize(width: 160, height: 160),
                                                           scale: 3, representationTypes: [.thumbnail, .lowQualityThumbnail])
                request.contentType = type
                let thumbnail = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
                if let thumbnail { return thumbnail.cgImage }
            }
            return await PortalFilePreview.systemDocumentIcon(at: file.url, contentType: type, scale: 3)?.cgImage
        case .text, .link:
            return nil
        }
    }

    private enum Source {
        case provider(NSItemProvider, text: String?), text(String)
    }

    private enum Failure: LocalizedError {
        case itemCount, unsupported, unavailable

        var errorDescription: String? {
            switch self {
            case .itemCount: String(localized: "Choose between 1 and 12 items to send.")
            case .unsupported: String(localized: "Portal can share photos, files, text and web links.")
            case .unavailable: String(localized: "One of the shared items couldn’t be opened.")
            }
        }
    }

    @MainActor private static func receive(
        _ provider: NSItemProvider, text: String?, in workspace: Workspace
    ) async throws -> File {
        let types = provider.registeredContentTypes
        let name = provider.suggestedName
        if types.contains(where: { $0.conforms(to: .fileURL) }) {
            return try await receiveFileURL(provider, name: name, in: workspace)
        }

        // A document provider may also advertise a JPEG preview for the same item.
        let filenameExtension = name.map { ($0 as NSString).pathExtension } ?? ""
        if let declaredType = UTType(filenameExtension: filenameExtension), types.contains(declaredType) {
            return try await receiveFile(provider, type: declaredType, name: name, in: workspace)
        }
        if let pdf = types.first(where: { $0.conforms(to: .pdf) }) {
            return try await receiveFile(provider, type: pdf, name: name, in: workspace)
        }

        // The provider registers the remaining representations in order of fidelity.
        let concrete = types.filter { $0 != .data && $0 != .content && $0 != .item }
        guard let type = (concrete + types).first(where: { $0.conforms(to: .url) || $0.conforms(to: .data) }) else {
            throw Failure.unsupported
        }
        if type.conforms(to: .url) {
            return try await receiveLink(provider, in: workspace)
        }
        if type.conforms(to: .plainText) && filenameExtension.isEmpty {
            return try await receiveText(provider, type: type, fallback: text, in: workspace)
        }
        return try await receiveFile(provider, type: type, name: name, in: workspace)
    }

    @MainActor private static func receiveText(
        _ provider: NSItemProvider, type: UTType, fallback: String?, in workspace: Workspace
    ) async throws -> File {
        if provider.canLoadObject(ofClass: NSString.self) {
            do {
                return try await PortalShareProviderLoad<File>().receive { complete in
                    provider.loadObject(ofClass: NSString.self) { item, _ in
                        let text = item as? String
                        complete {
                            guard let text else { throw Failure.unavailable }
                            return try textFile(text, in: workspace)
                        }
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Some providers supply the representation as encoded data.
            }
        }
        return try await PortalShareProviderLoad<File>().receive { complete in
            provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
                complete {
                    let encoding: String.Encoding = type.conforms(to: .utf16PlainText) ? .utf16 : .utf8
                    let value = data.flatMap { $0.count <= maxTextBytes ? String(data: $0, encoding: encoding) : nil }
                    guard let text = value ?? fallback else { throw Failure.unavailable }
                    return try textFile(text, in: workspace)
                }
            }
        }
    }

    @MainActor private static func receiveFile(
        _ provider: NSItemProvider, type: UTType, name: String?, in workspace: Workspace
    ) async throws -> File {
        try await PortalShareProviderLoad<File>().receive { complete in
            provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                complete {
                    guard let url else { throw Failure.unavailable }
                    // Foundation owns the temporary provider URL only until this callback returns.
                    return try workspace.copy(url, name: name, type: type, coordinate: false)
                }
            }
        }
    }

    @MainActor private static func receiveFileURL(
        _ provider: NSItemProvider, name: String?, in workspace: Workspace
    ) async throws -> File {
        try await PortalShareProviderLoad<File>().receive { complete in
            provider.loadObject(ofClass: NSURL.self) { item, _ in
                let url = item as? URL
                complete {
                    guard let url, url.isFileURL else { throw Failure.unavailable }
                    return try workspace.copy(url, name: name, type: nil, coordinate: true)
                }
            }
        }
    }

    @MainActor private static func receiveLink(_ provider: NSItemProvider, in workspace: Workspace) async throws -> File {
        try await PortalShareProviderLoad<File>().receive { complete in
            provider.loadObject(ofClass: NSURL.self) { item, _ in
                let url = item as? URL
                complete {
                    guard let url else { throw Failure.unavailable }
                    return try linkFile(url, in: workspace)
                }
            }
        }
    }

    private static func textFile(_ text: String, in workspace: Workspace) throws -> File {
        guard !text.isEmpty, text.utf8.count <= maxTextBytes else { throw Failure.unsupported }
        return try workspace.write(Data(text.utf8), named: "Shared Text.txt", title: String(localized: "Text"),
                                   kind: .text(String(text.prefix(140))))
    }

    private static func linkFile(_ url: URL, in workspace: Workspace) throws -> File {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.absoluteString.utf8.count <= 8192 else { throw Failure.unsupported }
        let content = try PropertyListSerialization.data(fromPropertyList: ["URL": url.absoluteString],
                                                        format: .xml, options: 0)
        let name = Workspace.safeName(host + ".webloc", fallback: "Shared Link.webloc")
        return try workspace.write(content, named: name, title: host, kind: .link(host))
    }

    private final class Workspace: Sendable {
        let root: URL

        init() throws {
            root = URL.temporaryDirectory.appending(path: "PortalShare-" + UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                    attributes: [.protectionKey: FileProtectionType.complete])
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        private func destination(for name: String) throws -> URL {
            let directory = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            return directory.appending(path: name, directoryHint: .notDirectory)
        }

        func write(_ data: Data, named name: String, title: String, kind: Kind) throws -> File {
            let url = try destination(for: name)
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            return File(url: url, title: title, kind: kind, byteCount: data.count)
        }

        func copy(_ source: URL, name: String?, type: UTType?, coordinate: Bool) throws -> File {
            let wanted = name ?? source.lastPathComponent
            var name = Self.safeName(wanted, fallback: "Shared File")
            if (name as NSString).pathExtension.isEmpty {
                let actual = source.pathExtension
                if let ext = type?.preferredFilenameExtension ?? (actual.isEmpty ? nil : actual) {
                    name = Self.safeName(name + "." + ext, fallback: "Shared File")
                }
            }
            let destination = try destination(for: name)
            func transfer(_ url: URL) throws {
                let metadata = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard metadata.isRegularFile == true, metadata.isSymbolicLink != true else { throw Failure.unsupported }
                try FileManager.default.copyItem(at: url, to: destination)
            }
            if coordinate {
                let accessing = source.startAccessingSecurityScopedResource()
                defer { if accessing { source.stopAccessingSecurityScopedResource() } }
                // Host-provided URLs may already be readable. A coordinated copy verifies access to the bytes.
                var coordinationError: NSError?
                var result: Result<Void, Error>?
                NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) { url in
                    result = Result { try transfer(url) }
                }
                if let coordinationError { throw coordinationError }
                guard let result else { throw Failure.unavailable }
                try result.get()
            } else {
                try transfer(source)
            }
            let isImage = (type ?? UTType(filenameExtension: destination.pathExtension))?.conforms(to: .image) == true
            let byteCount = try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize
            return File(url: destination, title: name, kind: isImage ? .image : .document, byteCount: byteCount)
        }

        static func safeName(_ text: String, fallback: String) -> String {
            let invalid = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:"))
            let name = text.components(separatedBy: invalid).joined(separator: "_")
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
            guard !name.isEmpty else { return fallback }
            return String(name.prefix(100))
        }
    }
}

private final class PortalShareProviderLoad<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Value, Error>?
        var progress: Progress?
        var finished = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    @MainActor func receive(
        _ start: (@escaping @Sendable (@Sendable () throws -> Value) -> Void) -> Progress
    ) async throws -> Value {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let admitted = state.withLock {
                    guard !$0.finished else { return false }
                    $0.continuation = continuation
                    return true
                }
                guard admitted else { continuation.resume(throwing: CancellationError()); return }
                let progress = start { [weak self] operation in
                    guard let self, !state.withLock({ $0.finished }) else { return }
                    finish(Result(catching: operation))
                }
                let finished = state.withLock {
                    if !$0.finished { $0.progress = progress }
                    return $0.finished
                }
                if finished { progress.cancel() }
            }
        } onCancel: {
            self.finish(.failure(CancellationError()), cancelProgress: true)
        }
    }

    private func finish(_ result: Result<Value, Error>, cancelProgress: Bool = false) {
        let handles = state.withLock { state -> (CheckedContinuation<Value, Error>?, Progress?) in
            guard !state.finished else { return (nil, nil) }
            let handles = (state.continuation, state.progress)
            state.finished = true
            state.continuation = nil
            state.progress = nil
            return handles
        }
        if cancelProgress { handles.1?.cancel() }
        handles.0?.resume(with: result)
    }
}
