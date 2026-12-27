import SwiftUI
import XCTest
import ClubhouseTransport
@testable import ClubhouseGo

@MainActor final class CompanionTextSelectionTests: CompanionSettledHostTestCase {
    private func mount<Content: View>(_ content: Content, width: CGFloat = 368,
                                      perform: (CompanionSelectionInput) async throws -> Void) async throws {
        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: ScrollView {
            content.frame(width: width, alignment: .leading)
        })
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible() }
        host.view.layoutIfNeeded()
        func find(_ view: UIView) -> CompanionSelectionInput? {
            if let match = view as? CompanionSelectionContainer { return match.input }
            for child in view.subviews {
                if let match = find(child) { return match }
            }
            return nil
        }
        try await pump(window, cycles: 2)
        let ready = await settles(window) { find(host.view)?.hasText == true }
        XCTAssertTrue(ready)
        let view = try XCTUnwrap(find(host.view))
        try await perform(view)
    }

    private func range(_ substring: String, in view: CompanionSelectionInput) throws -> UITextRange {
        let whole = try XCTUnwrap(view.textRange(from: view.beginningOfDocument, to: view.endOfDocument))
        let text = try XCTUnwrap(view.text(in: whole))
        let span = (text as NSString).range(of: substring, options: .literal)
        guard span.location != NSNotFound else {
            XCTFail("Missing \(substring.debugDescription) in \(text.debugDescription)")
            return whole
        }
        let from = try XCTUnwrap(view.position(from: view.beginningOfDocument, offset: span.location))
        let to = try XCTUnwrap(view.position(from: from, offset: span.length))
        return try XCTUnwrap(view.textRange(from: from, to: to))
    }

    func testGlyphHitsRespectHardBreaksSoftWrappingAndWholeGraphemes() async throws {
        let text = "\nOne\r\n\n👨🏾‍💻 paired with e\u{301} across some long wrapped lines.\nLast"
        try await mount(Text(companionText: AttributedString(text)).companionSelection(), width: 122) { view in
            XCTAssertTrue(view.interactions.isEmpty)
            view.container?.installInput()
            XCTAssertFalse(view.isEditable)
            XCTAssertTrue(view.interactions.contains { $0 is UITextInteraction })
            var previousY: CGFloat = -1
            for sample in ["O", "👨🏾‍💻", "e\u{301}", "wra", "L"] {
                let range = try self.range(sample, in: view)
                let box = try XCTUnwrap(view.selectionRects(for: range).first)
                XCTAssertGreaterThanOrEqual(box.rect.midY, previousY)
                previousY = box.rect.midY
                XCTAssertTrue(try XCTUnwrap(view.container).bounds.intersects(box.rect))
                let hit = try XCTUnwrap(view.characterRange(at: CGPoint(x: box.rect.minX + 1, y: box.rect.midY)))
                XCTAssertEqual(Array(try XCTUnwrap(view.text(in: hit)).utf8), Array(String(sample.prefix(1)).utf8))
            }
        }
    }

    func testMixedMarkdownHasOneSelectionAcrossHeadingsListsQuotesAndLinks() async throws {
        let source = """
        ## Heading

        Text **bold** and `inline`.

        - First
        - Second

        > A [web link](https://example.com) and [file](Sources/Preview.swift).
        """
        try await mount(CompanionRichText(text: source)) { view in
            let selection = "ding\n\nText bold and inline.\n• First\n• Second\n\nA web link and fi"
            let span = try self.range(selection, in: view)
            XCTAssertEqual(view.text(in: span), selection)
            let boxes = view.selectionRects(for: span)
            XCTAssertTrue(try XCTUnwrap(boxes.first).containsStart)
            XCTAssertTrue(try XCTUnwrap(boxes.last).containsEnd)
            XCTAssertGreaterThanOrEqual(boxes.count, 5)
            let acrossBreak = try self.range("ding\n\n", in: view)
            XCTAssertTrue(try XCTUnwrap(view.selectionRects(for: acrossBreak).last).containsEnd)
            let document = CompanionSelectionDocument(parts: view.parts)
            XCTAssertEqual(document.links.map { $0.1.absoluteString }, ["https://example.com", "Sources/Preview.swift"])
            for (range, _) in document.links {
                let glyph = try XCTUnwrap(document.glyph(at: range.lowerBound))
                let point = CGPoint(x: glyph.rect.midX, y: glyph.rect.midY)
                XCTAssertEqual(document.nearest(to: point)?.range, glyph.range)
            }
        }
    }

    func testWrappedSelectionsStayInsideTheLayoutAtAccessibilityFive() async throws {
        let markdown = """
        ## Progress

        - A long entry wraps onto several lines and keeps its last word.
        - A second item has `inline code`.

        > A final quote.
        """
        let content = CompanionRichText(text: markdown).dynamicTypeSize(.accessibility5).environment(\.colorScheme, .dark)
        try await mount(content, width: 316) { input in
            let bounds = try XCTUnwrap(input.container).bounds
            let all = try XCTUnwrap(input.textRange(from: input.beginningOfDocument, to: input.endOfDocument))
            let boxes = input.selectionRects(for: all)
            XCTAssertGreaterThan(boxes.count, 10, "The list must wrap at AX5")
            for box in boxes {
                XCTAssertFalse(box.rect.isEmpty)
                XCTAssertTrue(bounds.contains(box.rect), "Clipped highlight \(box.rect) outside \(bounds)")
            }
            XCTAssertTrue(try XCTUnwrap(boxes.last).containsEnd)
        }
    }

    func testMarkdownExposesOneHeadingAndOneReadableParagraph() async throws {
        // Hosted tests need the simulator's accessibility adapters, as in the settled host tests.
        let root = ProcessInfo.processInfo.environment["SIMULATOR_ROOT"] ?? ""
        for name in ["UIKit", "SwiftUI"] {
            let bundle = try XCTUnwrap(Bundle(path: root + "/System/Library/AccessibilityBundles/\(name).axbundle"))
            XCTAssertTrue(bundle.load())
        }
        let store = CompanionStore(service: SettledHostMockService())
        let (target, _) = try await loadPreviewChat(into: store)
        store.apply(.timeline(target, items: [
            .message(.init(id: "release", role: .assistant, text: "## Release status\n\nSee [the details](https://example.com).")),
            .message(.init(id: "stream", role: .assistant, text: "Still checking", isStreaming: true))
        ], sequence: 3_000, reset: true, sessionID: "selection-order"))
        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: AccessibilityTranscriptRootHarness(store: store, target: target))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { close(window, restoring: previous, stopping: store) }
        try await pump(window, cycles: 30)
        XCTAssertNotNil(findSettledHostController(in: host))
        var pending: [NSObject] = [host.view]
        var visited: Set<ObjectIdentifier> = []
        var headings: [NSObject] = []
        var paragraphs: [NSObject] = []
        while let element = pending.popLast() {
            guard visited.insert(ObjectIdentifier(element)).inserted else { continue }
            if element.accessibilityLabel == "Release status" { headings.append(element) }
            if element.accessibilityLabel == "See the details." { paragraphs.append(element) }
            let count = element.accessibilityElementCount()
            if let children = element.accessibilityElements as? [NSObject], !children.isEmpty {
                pending += children
            } else if count > 0 && count != NSNotFound {
                pending += (0..<count).compactMap { element.accessibilityElement(at: $0) as? NSObject }
            } else if let view = element as? UIView {
                pending += view.subviews
            }
        }
        XCTAssertEqual(headings.count, 1)
        XCTAssertTrue(try XCTUnwrap(headings.first).accessibilityTraits.contains(.header))
        // SwiftUI exposes an inline link within the paragraph here. The UI tests
        // query the actual link via app.links and activate it on both platforms.
        XCTAssertEqual(paragraphs.count, 1)
        XCTAssertTrue(try XCTUnwrap(paragraphs.first).accessibilityTraits.contains(.staticText))
    }

    func testTapUsesEnvironmentRouterForExactURLs() async throws {
        let destinations = ["https://example.com/Hello%20World", "companion-file://preview/Doc.swift", "Sources/Preview.swift"]
        let source = destinations.enumerated().map { "[link\($0.offset)](\($0.element))" }.joined(separator: " ")
        var opened: [String] = []
        let root = CompanionRichText(text: source).environment(\.openURL, OpenURLAction { url in
            opened.append(url.absoluteString)
            return .handled
        })
        try await mount(root) { view in
            for index in destinations.indices {
                let span = try self.range("link\(index)", in: view)
                let rect = view.firstRect(for: span)
                view.activateLink(at: CGPoint(x: rect.midX, y: rect.midY))
            }
            XCTAssertEqual(opened, destinations)
        }
    }

    func testBidirectionalTextKeepsLogicalOrderAndVisualDirection() async throws {
        try await mount(CompanionRichText(text: "Left שלום right")) { view in
            let span = try self.range("שלום", in: view)
            let box = try XCTUnwrap(view.selectionRects(for: span).first)
            XCTAssertEqual(box.writingDirection, .rightToLeft)
            XCTAssertEqual(view.text(in: span), "שלום")
            let hit = try XCTUnwrap(view.characterRange(at: CGPoint(x: box.rect.maxX - 1, y: box.rect.midY)))
            XCTAssertEqual(view.text(in: hit), "ש")
        }
    }

    @Observable fileprivate final class Reply {
        var text = CompanionExactKey(value: "A café remains")
    }

    private struct StreamingReply: View {
        let reply: Reply
        var body: some View {
            CompanionRichText(text: reply.text.value, isStreaming: true, messageID: "selection-stream")
        }
    }

    func testStreamingAppendAndRespelledTextKeepSelectionOnDisplayedScalars() async throws {
        let reply = Reply()
        try await mount(StreamingReply(reply: reply)) { view in
            view.container?.installInput()
            XCTAssertTrue(view.becomeFirstResponder())
            defer { _ = view.resignFirstResponder() }
            view.selectedTextRange = try self.range("café", in: view)
            for spelling in ["café", "cafe\u{301}"] {
                reply.text = CompanionExactKey(value: "A " + spelling + " remains in place")
                let window = try XCTUnwrap(view.container?.window)
                let updated = await self.settles(window) {
                    guard let all = view.textRange(from: view.beginningOfDocument, to: view.endOfDocument),
                          let displayed = view.text(in: all) else { return false }
                    return displayed.utf8.elementsEqual(reply.text.value.utf8)
                }
                XCTAssertTrue(updated)
                XCTAssertTrue(view.isFirstResponder)
                let selected = try XCTUnwrap(view.selectedTextRange)
                let exact = try XCTUnwrap(view.text(in: selected))
                XCTAssertEqual(Array(exact.utf8), Array(spelling.utf8))
            }
        }
    }

    func testClosingMarkdownDelimitersPreservesTheSelectedWord() async throws {
        let reply = Reply()
        reply.text = .init(value: "An **open review")
        try await mount(StreamingReply(reply: reply)) { view in
            view.container?.installInput()
            let window = try XCTUnwrap(view.window)
            view.selectedTextRange = try self.range("review", in: view)
            reply.text = .init(value: "An **open review** is ready")
            let rendered = await self.settles(window) {
                guard let entire = view.textRange(from: view.beginningOfDocument, to: view.endOfDocument) else { return false }
                return view.text(in: entire) == "An open review is ready"
            }
            XCTAssertTrue(rendered)
            XCTAssertEqual(view.text(in: try XCTUnwrap(view.selectedTextRange)), "review")
        }
    }

    func testLayoutCutInsideAWordDoesNotInsertSpaces() async throws {
        let source = String(repeating: "字", count: 183)
        let slices = CompanionMessageSlices.slices(messageID: "unbroken", text: source, streaming: false, budget: 120)
        XCTAssertGreaterThan(slices.count, 1)
        let expansion = CompanionTranscriptExpansion()
        try await mount(VStack {
            ForEach(slices) { slice in
                CompanionMessageView(message: .init(id: "unbroken", role: .assistant, text: source),
                                     slice: slice, expansion: expansion)
            }
        }) { view in
            let all = try XCTUnwrap(view.textRange(from: view.beginningOfDocument, to: view.endOfDocument))
            XCTAssertEqual(view.text(in: all), source)
        }
    }

    func testRowSlicesShareSelectionButOtherRepliesStaySeparate() async throws {
        let slices = CompanionMessageSlices.slices(messageID: "boundary", text: "One paragraph.\n\nTwo paragraphs.", streaming: false, budget: 60)
        XCTAssertEqual(slices.count, 2)
        try await mount(VStack {
            ForEach(slices) { slice in
                CompanionMarkdownBlocks(blocks: slice.blocks, depth: 0, source: .init(text: "boundary"))
                    .companionSelection(slice: .init(messageID: "boundary", slice: slice))
            }
            CompanionRichText(text: "A different message.")
        }) { view in
            let all = try XCTUnwrap(view.textRange(from: view.beginningOfDocument, to: view.endOfDocument))
            XCTAssertEqual(view.text(in: all), "One paragraph.\n\nTwo paragraphs.")
            let span = try self.range("graph.\n\nTwo", in: view)
            XCTAssertEqual(view.selectionRects(for: span).count, 2)
        }
    }
}
