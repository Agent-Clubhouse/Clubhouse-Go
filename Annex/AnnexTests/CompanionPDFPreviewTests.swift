import XCTest
import SwiftUI
import PDFKit
@testable import ClubhouseGo

/// Issue 187 PDF previews. Every PDF here is synthetic, drawn in memory by the test; none is a desktop
/// capture or a committed fixture. The example.invalid URLs are never fetched.
@MainActor final class CompanionPDFPreviewTests: XCTestCase {
    private let web = URL(string: "https://example.invalid/never-fetched")!
    // A synthetic file destination, never created or read. Remote GoTo uses a file specification.
    private let otherPDF = URL(fileURLWithPath: "/__clubhouse_synthetic_never_created__/other.pdf")

    /// Text pages, optionally encrypted. With `links`, PDFKit adds a URL link and a remote go-to link,
    /// then the document goes back through bytes, as a desktop response would arrive.
    private func synthetic(pages: Int = 2, links: Bool = false, password: String? = nil) throws -> Data {
        let format = UIGraphicsPDFRendererFormat()
        if let password {
            format.documentInfo = [kCGPDFContextUserPassword as String: password, kCGPDFContextOwnerPassword as String: password]
        }
        let drawn = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 300, height: 400), format: format).pdfData { context in
            for page in 0..<pages {
                context.beginPage()
                ("Synthetic page \(page + 1)" as NSString).draw(at: CGPoint(x: 24, y: 24), withAttributes: [.font: UIFont.systemFont(ofSize: 18)])
            }
        }
        guard links else { return drawn }
        let document = try XCTUnwrap(PDFDocument(data: drawn))
        let page = try XCTUnwrap(document.page(at: 0))
        let url = PDFAnnotation(bounds: CGRect(x: 0, y: 300, width: 300, height: 100), forType: .link, withProperties: nil)
        url.action = PDFActionURL(url: web)
        let remote = PDFAnnotation(bounds: CGRect(x: 0, y: 100, width: 300, height: 100), forType: .link, withProperties: nil)
        remote.action = PDFActionRemoteGoTo(pageIndex: 0, at: .zero, fileURL: otherPDF)
        page.addAnnotation(url)
        page.addAnnotation(remote)
        return try XCTUnwrap(document.dataRepresentation())
    }

    private func content(_ bytes: Data?, kind: String = "pdf", tooLarge: Bool = false) -> CompanionContent {
        CompanionContent(kind: kind, name: "out.pdf", mimeType: "application/pdf", bytes: bytes, tooLarge: tooLarge)
    }

    /// Explicit empty page tree; UIGraphicsPDFRenderer's no-beginPage output is not a zero-page contract.
    private func zeroPagePDF() -> Data {
        var text = "%PDF-1.4\n"
        var offsets = [0]
        for (index, body) in ["<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [] /Count 0 >>"].enumerated() {
            offsets.append(text.utf8.count)
            text += "\(index + 1) 0 obj\n\(body)\nendobj\n"
        }
        let xref = text.utf8.count
        text += "xref\n0 3\n0000000000 65535 f \n"
        for offset in offsets.dropFirst() { text += String(format: "%010d 00000 n \n", offset) }
        text += "trailer\n<< /Size 3 /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
        return Data(text.utf8)
    }

    private func failure(_ bytes: Data) -> String? {
        do { _ = try CompanionPDFPreview.document(for: content(bytes)); return nil } catch {
            return (error as? CompanionServiceError)?.localizedDescription ?? "unexpected \(error)"
        }
    }

    private func pdfView(in view: UIView) -> PDFView? {
        if let view = view as? PDFView { return view }
        return view.subviews.lazy.compactMap { self.pdfView(in: $0) }.first
    }

    func testValidPDFOpensFromBytesWithReadableText() throws {
        let document = try XCTUnwrap(CompanionPDFPreview.document(for: content(synthetic(pages: 2))))
        XCTAssertEqual(document.pageCount, 2)
        XCTAssertNil(document.documentURL, "The preview is in memory; no file backs it")
        XCTAssertEqual(document.page(at: 1)?.string?.contains("Synthetic page 2"), true, "The parsed document retains extractable text; accessibility interaction is separate")
    }

    func testOnlyBoundedPDFResponsesReachPDFKit() throws {
        let bytes = try synthetic()
        for response in [content(bytes, kind: "other"), content(bytes, kind: "text"), content(bytes, tooLarge: true), content(nil), content(Data(count: 8 * 1024 * 1024 + 1))] {
            XCTAssertNil(try CompanionPDFPreview.document(for: response), "\(response.kind) tooLarge=\(response.tooLarge)")
        }
    }

    #if DEBUG
    func testAcceptanceFixtureURLAnnotationCoversItsDrawnText() throws {
        let response = try CompanionContentAcceptanceFixture.content(path: CompanionContentAcceptanceFixture.homePDF)
        let document = try XCTUnwrap(CompanionPDFPreview.document(for: response))
        XCTAssertEqual(document.pageCount, 2)
        let page = try XCTUnwrap(document.page(at: 0))
        let links = page.annotations.filter { $0.action is PDFActionURL }
        XCTAssertEqual(links.count, 1)
        guard links.count == 1 else { return }
        let annotation = links[0]
        let action = try XCTUnwrap(annotation.action as? PDFActionURL)
        XCTAssertEqual(action.url, web)
        XCTAssertEqual(annotation.bounds, CGRect(x: 24, y: 286, width: 252, height: 44))
        let text = try XCTUnwrap(page.string) as NSString
        let range = text.range(of: "example.invalid/never-fetched")
        XCTAssertNotEqual(range.location, NSNotFound)
        guard range.location != NSNotFound else { return }
        let selection = try XCTUnwrap(page.selection(for: range))
        XCTAssertEqual(selection.string, "example.invalid/never-fetched")
        let textBounds = selection.bounds(for: page)
        XCTAssertTrue([textBounds.minX, textBounds.minY, textBounds.width, textBounds.height].allSatisfy { $0.isFinite })
        XCTAssertGreaterThan(textBounds.width, 0)
        XCTAssertGreaterThan(textBounds.height, 0)
        XCTAssertTrue(annotation.bounds.contains(textBounds), "The actual parsed annotation must cover the drawn URL text")
        XCTAssertTrue(page.bounds(for: .mediaBox).contains(annotation.bounds))
    }
    #endif

    func testMalformedEmptyAndLockedPDFsFailWithoutAPasswordPrompt() throws {
        XCTAssertNotNil(failure(Data("%PDF-1.7\nsynthetic".utf8)), "A header alone is not a document")
        XCTAssertNotNil(failure(Data(repeating: 0x41, count: 4096)))
        let empty = zeroPagePDF()
        // PDFKit may reject an empty page tree before it can expose a page count.
        if let parsed = PDFDocument(data: empty) {
            XCTAssertEqual(parsed.pageCount, 0, "Control: a parsed empty fixture has no pages")
        }
        let emptyFailure = failure(empty)
        XCTAssertNotNil(emptyFailure, "Empty page-tree bytes must never open a preview")
        XCTAssertTrue(emptyFailure == "This PDF can't be opened on this device. Open it on your computer."
            || emptyFailure == "This PDF has no pages to preview.", "Only the parse or no-pages rejection is accepted")
        let locked = try synthetic(password: "synthetic-password")
        XCTAssertEqual(PDFDocument(data: locked)?.isLocked, true, "Control: the synthetic file needs its password")
        XCTAssertEqual(failure(locked), "This PDF is password-protected. Open it on your computer.")
    }

    /// Control on this runtime's PDFKit: a URL action parsed from bytes and a constructed remote
    /// go-to action reach separate delegate callbacks. This does not prove parsed remote-link routing.
    func testPDFKitRoutesURLAndRemoteGoToActionsToSeparateDelegateCallbacks() throws {
        let document = try XCTUnwrap(PDFDocument(data: synthetic(links: true)))
        let actions = try XCTUnwrap(document.page(at: 0)).annotations.compactMap(\.action)
        let url = try XCTUnwrap(actions.lazy.compactMap { $0 as? PDFActionURL }.first)
        XCTAssertTrue(actions.contains { $0 is PDFActionRemoteGoTo }, "Control: remote action type survives bytes")
        XCTAssertEqual(url.url, web)
        // The parsed remote action had a nil URL on cd49. Its writer/reader/resolution cause is unknown.
        // Exercise the documented native dispatch contract without assuming a serialized file destination.
        let remote = PDFActionRemoteGoTo(pageIndex: 0, at: .zero, fileURL: otherPDF)
        let remoteURL = try XCTUnwrap(remote.value(forKey: "URL") as? URL, "Control: constructed remote file destination exists")
        XCTAssertEqual(remoteURL, otherPDF)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        defer { window.isHidden = true; window.rootViewController = nil }
        let view = PDFView(frame: window.bounds)
        let recorder = Recorder()
        view.delegate = recorder
        view.document = document
        window.addSubview(view)
        window.makeKeyAndVisible()
        view.perform(url)
        view.perform(remote)
        XCTAssertEqual(recorder.urls, [web])
        XCTAssertEqual(recorder.remoteURLs, [otherPDF])
        window.isHidden = true
    }

    func testHostedPreviewKeepsItsGuardThroughReplacementAndDismantlesDocumentFirst() async throws {
        let first = try XCTUnwrap(CompanionPDFPreview.document(for: content(synthetic(links: true))))
        let second = try XCTUnwrap(CompanionPDFPreview.document(for: content(synthetic(pages: 3))))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        defer { window.isHidden = true; window.rootViewController = nil }
        let host = UIHostingController(rootView: AnyView(CompanionPDFPreview(document: first)))
        window.rootViewController = host
        window.makeKeyAndVisible()
        // rootView reconciliation is asynchronous; wait only for the observed lifecycle condition.
        // No direct update/dismantle call substitutes for SwiftUI delivering these transitions.
        func settle(_ condition: () -> Bool) async throws {
            for _ in 0..<100 {
                host.view.layoutIfNeeded()
                if condition() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("SwiftUI did not deliver the requested PDF lifecycle transition within the bounded observation")
        }
        try await settle { self.pdfView(in: host.view)?.document === first }
        host.view.layoutIfNeeded()
        let view = try XCTUnwrap(pdfView(in: host.view))
        XCTAssertTrue(view.document === first)
        let linkGuard = try XCTUnwrap(view.delegate as? CompanionPDFPreview.LinkGuard)
        XCTAssertTrue(linkGuard.responds(to: #selector(PDFViewDelegate.pdfViewWillClick(onLink:with:))))
        XCTAssertTrue(linkGuard.responds(to: #selector(PDFViewDelegate.pdfViewOpenPDF(_:forRemoteGoToAction:))))
        // Native dispatch of the file's own actions goes to the installed guard and leaves the preview as it was.
        for action in try XCTUnwrap(first.page(at: 0)).annotations.compactMap(\.action) { view.perform(action) }
        XCTAssertTrue(view.document === first && view.delegate === linkGuard)

        host.rootView = AnyView(CompanionPDFPreview(document: second))
        try await settle { view.document === second }
        host.view.layoutIfNeeded()
        XCTAssertTrue(pdfView(in: host.view) === view, "The rendered PDFView itself is retained")
        XCTAssertTrue(view.document === second, "A replacement document reuses the view")
        XCTAssertTrue(view.delegate === linkGuard, "and keeps its guard")

        host.rootView = AnyView(Color.clear)
        try await settle { view.document == nil && view.delegate == nil }
        host.view.layoutIfNeeded()
        XCTAssertNil(view.document, "Dismissal leaves nothing tappable")
        XCTAssertNil(view.delegate)
        window.isHidden = true
    }
}

@MainActor private final class Recorder: NSObject, @preconcurrency PDFViewDelegate {
    var urls: [URL] = []
    var remoteURLs: [URL?] = []
    func pdfViewWillClick(onLink sender: PDFView, with url: URL) { urls.append(url) }
    func pdfViewOpenPDF(_ sender: PDFView, forRemoteGoToAction action: PDFActionRemoteGoTo) { remoteURLs.append(action.value(forKey: "URL") as? URL) }
}
