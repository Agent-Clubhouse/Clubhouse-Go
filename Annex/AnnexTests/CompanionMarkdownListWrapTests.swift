import XCTest
import SwiftUI
@testable import ClubhouseGo

/// The transcript can offer a reply a concrete height equal to the one it measured. A stack splits such an offer into
/// equal shares, which cut long list items to one line while paragraphs took the rest (#1086). These hold the reply
/// to that offer and read back what SwiftUI actually drew.
@MainActor final class CompanionMarkdownListWrapTests: XCTestCase {
    private let intro = "The next preview build is ready and has been reviewed independently. It includes the earlier changes plus these:"
    private let outro = "I'd say yes to the install, and then you could simply try a call yourself."

    func testLongBulletedItemsStayWhole() async throws {
        let long = "Clearer messages when a computer can't take calls from the phone at all."
        let longer = "A new call screen that keeps the one-tap hang-up within reach of your thumb."
        try await assertWhole("\(intro)\n\n- Done.\n- Lock Screen calls.\n- \(long)\n- \(longer)\n\n\(outro)",
                              texts: [intro, "Done.", "Lock Screen calls.", long, longer, outro], long: [long, longer])
        try await assertWholeAtAccessibilityExtraLarge(marker: "- ")
    }

    func testLongNumberedItemsStayWhole() async throws {
        let heading = "Two separate yes-or-no questions:"
        let first = "Install it on the large phone only, and keep the other phone exactly as it is?"
        let second = "Do a short test call to check the Lock Screen controls and the new call screen?"
        try await assertWhole("\(intro)\n\n**\(heading)**\n\n1. \(first)\n2. \(second)\n\n\(outro)",
                              texts: [intro, heading, first, second, outro], long: [first, second])
        try await assertWholeAtAccessibilityExtraLarge(marker: "1. ")
    }

    func testNestedListItemsStayWhole() async throws {
        let first = "A first-level follow-up that is long enough to need a second line on any phone."
        let second = "A second-level follow-up that is long enough to need a second line on any phone."
        let third = "A third-level follow-up that is long enough to need a second line on any phone."
        try await assertWhole("\(intro)\n\n- Done.\n- \(first)\n  - Done too.\n  - \(second)\n    - Also done.\n    - \(third)\n\n\(outro)",
                              texts: [intro, "Done.", first, "Done too.", second, "Also done.", third, outro],
                              long: [first, second, third])

        let paragraph = Array(repeating: "The next preview build is ready and has been reviewed independently.", count: 4).joined(separator: " ")
        let deep = "Check the Lock Screen controls today."
        let leaves = String(repeating: "    - Done.\n", count: 7)
        try await assertWhole("\(paragraph)\n\n- Done.\n- Done.\n  - Done.\n  - Done.\n\(leaves)    - \(deep)\n\n\(paragraph)",
                              size: .accessibility3,
                              texts: [paragraph, "Done.", "Done.", "Done.", "Done."] + Array(repeating: "Done.", count: 7) + [deep, paragraph],
                              long: [deep])
    }

    func testTaskListItemsStayWhole() async throws {
        let open = "Check the Lock Screen controls during a short call before this build ships."
        let done = "Reviewed the call screen changes with someone who did not write any of them."
        try await assertWhole("\(intro)\n\n- [ ] Call.\n- [x] Build.\n- [ ] \(open)\n- [x] \(done)\n\n\(outro)",
                              texts: [intro, "Call.", "Build.", open, done, outro], long: [open, done])
        try await assertWholeAtAccessibilityExtraLarge(marker: "- [ ] ")
    }

    private struct Drawn {
        let lines: Int
        let truncated: Bool
        /// From the first character drawn to the last, inclusive.
        let characters: Int
    }

    private final class Recorder { var texts: [Drawn] = [] }

    /// What SwiftUI did in the transcript: measure with no height, then lay out again offering the measured height.
    private struct OfferingMeasuredHeight: Layout {
        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            subviews[0].sizeThatFits(.init(width: proposal.width, height: nil))
        }
        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews[0].place(at: bounds.origin, proposal: .init(bounds.size))
        }
    }

    /// At AX-XL the squeeze needs a list taller than the paragraph beside it.
    private func assertWholeAtAccessibilityExtraLarge(marker: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        let first = "Check the Lock Screen controls today."
        let second = "Check the new call screen once more."
        let items = ["Done.", "Done.", "Done.", first, second].map { marker + $0 }.joined(separator: "\n")
        try await assertWhole("\(intro)\n\n\(items)", size: .accessibility3,
                              texts: [intro, "Done.", "Done.", "Done.", first, second], long: [first, second], file: file, line: line)
    }

    private func assertWhole(_ source: String, size: DynamicTypeSize = .large, texts: [String], long: [String],
                             file: StaticString = #filePath, line: UInt = #line) async throws {
        let name = size == .large ? "default" : "AX-XL"
        let drawn = try await render(source, size: size)
        XCTAssertEqual(drawn.count, texts.count, "\(name): every text is drawn", file: file, line: line)
        for (text, result) in zip(texts, drawn) {
            XCTAssertFalse(result.truncated, "\(name): cut off: \(text)", file: file, line: line)
            XCTAssertEqual(result.characters, text.count, "\(name): the last word is missing: \(text)", file: file, line: line)
            if long.contains(text) {
                XCTAssertGreaterThan(result.lines, 1, "\(name): did not wrap: \(text)", file: file, line: line)
            }
        }
    }

    private func render(_ source: String, size: DynamicTypeSize) async throws -> [Drawn] {
        let recorder = Recorder()
        let root = ScrollView {
            OfferingMeasuredHeight { CompanionRichText(text: source) }
                .padding(.horizontal, 22)
                .overlayPreferenceValue(Text.LayoutKey.self) { layouts in
                    // List markers are a character or two; task checkboxes are images, not text.
                    let _ = recorder.texts = layouts.map(\.layout).compactMap { layout in
                        let indices = layout.flatMap { line in line.flatMap(\.characterIndices) }
                        guard let first = indices.min(), let last = indices.max() else { return nil }
                        let characters = first.distance(to: last) + 1
                        return characters > 3 ? Drawn(lines: layout.count, truncated: layout.isTruncated, characters: characters) : nil
                    }
                    Color.clear.allowsHitTesting(false)
                }
        }
        .environment(\.dynamicTypeSize, size)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        let host = UIHostingController(rootView: root)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        for _ in 0..<20 {
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        return recorder.texts
    }
}
