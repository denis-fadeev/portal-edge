// Run on macOS from the project root with:
// xcrun swiftc PortalLink.swift PortalFilePreview.swift PortalFilePublication.swift PendingMacTransfers.swift EdgeRendering.swift Tests/PortalClipboardKindTests.swift -o /tmp/portal-clipboard-kind-test && /tmp/portal-clipboard-kind-test
import AppKit

@main
struct PortalClipboardKindTests {
    @MainActor
    static func main() throws {
        typealias Kind = PortalLink.ClipboardPreview.Kind
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        let web = "https://example.org/article?q=1#section"
        let selection = "Посмотри \(web) вечером"
        let cases: [(String?, String?, Kind)] = [
            ("Просто текст", nil, .text), ("Просто текст", web, .text),
            (selection, web, .text), ("example.org", nil, .text),
            ("/Users/example.org", nil, .text), ("https:///missing-host", nil, .text),
            ("https://example.org/" + String(repeating: "a", count: 130) + " has more text", nil, .text),
            (web, nil, .link), ("  HTTP://EXAMPLE.ORG/path\n", nil, .link),
            (web, web, .link), (nil, web, .link),
            (nil, "обычный текст", .text), ("mailto:person@example.org", nil, .text),
            (nil, "mailto:person@example.org", .link)
        ]
        for (plain, target, kind) in cases {
            let item = NSPasteboardItem()
            var representations: [String: Data] = [:]
            for (type, value) in [(NSPasteboard.PasteboardType.string, plain), (.URL, target)] {
                guard let value else { continue }
                item.setString(value, forType: type)
                representations[type.rawValue] = Data(value.utf8)
            }
            board.clearContents()
            precondition(board.writeObjects([item]))
            guard let live = PortalLink.readMacClipboardPreview(board),
                  let received = PortalLink.makeClipboardPreview([representations]) else {
                fatalError("Missing preview")
            }
            precondition(live.kind == kind && received == live, "Incorrect preview for \(String(describing: plain)), \(String(describing: target))")
            precondition(live.symbol == (kind == .text ? "text.alignleft" : "link"))
            if plain == selection { precondition(live.text == selection) }
            for preview in [live, live.legacyOfferPreview()] {
                let offer = PortalLink.ClipboardOffer(id: UUID(), preview: preview)
                let packet = try JSONEncoder().encode(offer)
                let decoded = try JSONDecoder().decode(PortalLink.ClipboardOffer.self, from: packet)
                precondition(decoded == offer && decoded.preview.symbol == live.symbol)
            }
        }
        board.clearContents()
        precondition(board.writeObjects([NSURL(string: web)!]))
        precondition(PortalLink.readMacClipboardPreview(board)?.kind == .link)
        board.clearContents()
        let webLocation = URL(fileURLWithPath: "/tmp/Example.webloc")
        precondition(board.writeObjects([webLocation as NSURL]))
        precondition(PortalLink.readMacClipboardPreview(board)?.kind == .document)

        let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0)!.representation(using: .png, properties: [:])!
        let mixed = NSPasteboardItem()
        mixed.setData(image, forType: .png)
        mixed.setString(web, forType: .URL)
        board.clearContents()
        precondition(board.writeObjects([mixed]))
        precondition(PortalLink.readMacClipboardPreview(board)?.kind == .image)
        precondition(PortalLink.makeClipboardPreview([[NSPasteboard.PasteboardType.png.rawValue: image,
                                                       NSPasteboard.PasteboardType.URL.rawValue: Data(web.utf8)]])?.kind == .image)

        print("Passed \(cases.count) pasteboard, payload and offer cases")
    }
}
