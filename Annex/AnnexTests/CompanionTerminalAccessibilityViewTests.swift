import Testing
import UIKit
@testable import ClubhouseGo

/// #1354: the terminal's UIKit view at large text sizes and with VoiceOver on.
@MainActor struct CompanionTerminalAccessibilityViewTests {
    private final class Channel: CompanionTerminalChannel {
        func events() -> AsyncStream<CompanionTerminalChannelEvent> { AsyncStream { $0.finish() } }
        func open(cols: Int, rows: Int) async {}
        func send(_ input: String) async throws {}
        private(set) var sizes: [(cols: Int, rows: Int)] = []
        func resize(cols: Int, rows: Int) async { sizes.append((cols, rows)) }
        func close() async {}
    }

    private let target = CompanionTarget(hostID: "host", projectID: "project", agentID: "agent")

    private func terminal(_ scope: CompanionTerminalScope) throws
        -> (UIWindow, CompanionTerminalUIView, CompanionTerminalSession, Channel) {
        let channel = Channel()
        let session = CompanionTerminalSession(scope: scope, title: "Terminal", channel: channel)
        session.apply(.opened(cwd: nil, snapshot: nil, cols: nil, rows: nil))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        let view = CompanionTerminalUIView(session: session, colors: CompanionDesktopTheme.clubhouse.terminal)
        view.traitOverrides.preferredContentSizeCategory = .large
        view.frame = window.bounds
        window.rootViewController?.view.addSubview(view)
        view.layoutIfNeeded()
        return (window, view, session, channel)
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(400)) }

    @Test func accessibilityTextGrowsTheShellFontAndSendsTheNewGrid() async throws {
        let (window, view, session, channel) = try terminal(.agentShell(target))
        defer { window.isHidden = true }
        try await settle()
        let font = view.fontSize, cols = session.screen.cols

        view.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        view.updateTraitsIfNeeded()
        try await settle()
        #expect(view.fontSize > font)
        #expect(session.screen.cols < cols)
        let advance = ("M" as NSString).size(withAttributes: [.font: UIFont.monospacedSystemFont(ofSize: view.fontSize, weight: .regular)]).width
        #expect(session.screen.cols == Int((view.bounds.width - 16) / advance))
        #expect(channel.sizes.last?.cols == session.screen.cols)
    }

    @Test func anAgentTerminalStaysReadableAndScrollsSideways() throws {
        let (window, view, session, _) = try terminal(.agentPTY(target))
        defer { window.isHidden = true }
        session.apply(.opened(cwd: nil, snapshot: String(repeating: "x", count: 200), cols: 200, rows: 24))
        view.render()
        #expect(view.fontSize >= 11)
        #expect(view.horizontalScroll.contentSize.width > view.bounds.width)
        let font = view.fontSize, width = view.horizontalScroll.contentSize.width
        view.setZoom(2)
        #expect(view.fontSize > font)
        #expect(view.horizontalScroll.contentSize.width > width)
        #expect(session.screen.cols == 200, "Zoom never resizes the desktop's terminal")
    }

    /// Setting the text reports a selection change; that must not start another redraw straight away (#840).
    @Test func oneChangeIsDrawnOnce() async throws {
        let (window, view, session, _) = try terminal(.agentPTY(target))
        defer { window.isHidden = true }
        try await settle()
        let redraws = view.redraws, replacements = view.textReplacements
        session.apply(.output("ready\r\n"))
        view.setNeedsRender()
        let deadline = ContinuousClock.now + .seconds(5)
        while view.textReplacements == replacements, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try await settle()
        #expect(view.textReplacements == replacements + 1)
        #expect(view.redraws == redraws + 1)
    }

    /// Changing only the lines that differ must leave exactly what drawing everything again would (#840).
    @Test func changedLinesMatchAFullRedraw() throws {
        func textView() -> UITextView {
            let view = UITextView(usingTextLayoutManager: false)
            view.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
            return view
        }
        // Text is compared as Swift strings: a kept line may still have the other spelling of an accented letter.
        struct Run: Equatable { let text: String; let style: NSDictionary }
        func runs(_ view: UITextView) -> [Run] {
            let storage = view.textStorage
            var runs: [Run] = []
            storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length)) { style, range, _ in
                runs.append(Run(text: storage.attributedSubstring(from: range).string, style: style as NSDictionary))
            }
            return runs
        }
        var screen = CompanionTerminalScreen(cols: 30, rows: 8), text = CompanionTerminalText()
        let edited = textView(), colors = CompanionDesktopTheme.clubhouse.terminal
        let numbered = (0..<1_100).map { "line \($0)\r\n" }.joined()
        let steps: [(name: String, output: String)] = [
            ("nothing yet", ""), ("one line", "ready"), ("more lines", "\r\n\u{1B}[31mred\u{1B}[0m\r\nplain\r\n"),
            ("past the scrollback limit", numbered), ("a few more", "a\r\nb\r\nc\r\n"), ("a wide letter", "漢👍\r\n"),
            ("an accent", "\u{1B}[H\u{E9}x"), ("its other spelling", "\u{1B}[He\u{301}x"), ("after that spelling", "\u{1B}[8;1Hend\r\n"),
            ("another program's screen", "\u{1B}[?1049hfull screen"), ("back", "\u{1B}[?1049l"),
            ("cleared", "\u{1B}[2J\u{1B}[H"), ("scrollback cleared", "\u{1B}[3J"), ("again past the limit", numbered + numbered),
            ("reset", "\u{1B}c"), ("after a reset", "one\r\ntwo\r\n"),
        ]
        for step in steps {
            screen.feed(step.output)
            _ = text.update(edited, to: screen, colors: colors, fontSize: 12, showCursor: true)
            let full = textView()
            var fresh = CompanionTerminalText()
            _ = fresh.update(full, to: screen, colors: colors, fontSize: 12, showCursor: true)
            #expect(runs(edited) == runs(full), "\(step.name)")
            #expect(abs(edited.sizeThatFits(edited.bounds.size).height - full.sizeThatFits(full.bounds.size).height) < 4, "\(step.name)")
            let changedAgain = text.update(edited, to: screen, colors: colors, fontSize: 12, showCursor: true)
            #expect(!changedAgain, "Nothing changed after \(step.name)")
        }
        let resized = text.update(edited, to: screen, colors: colors, fontSize: 14, showCursor: true)
        #expect(resized, "A new size redraws everything")
        #expect((edited.textStorage.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)?.pointSize == 14)
    }

    private func finish(_ text: String) {
        NotificationCenter.default.post(name: UIAccessibility.announcementDidFinishNotification, object: nil,
                                        userInfo: [UIAccessibility.announcementStringValueUserInfoKey: text])
    }

    @Test func readingAfterAClearDoesNotAnnounceHistoryAgain() throws {
        let (window, view, session, _) = try terminal(.agentPTY(target))
        defer { window.isHidden = true }
        var spoken: [String] = []
        view.isVoiceOverRunning = { true }
        view.announce = { text, _ in spoken.append(text) }
        view.announceNewOutput()

        let count = session.screen.rows + CompanionTerminalOutputTracker.window
        session.apply(.output(String(repeating: "earlier output\r\n", count: count)))
        session.apply(.output("\u{1B}[2J\u{1B}[Hresult"))
        #expect(session.screen.scrollback.count >= CompanionTerminalOutputTracker.window)
        view.readLatestOutput()
        #expect(spoken == ["result"])

        finish("result")
        view.announceNewOutput()
        #expect(spoken == ["result"])
        session.apply(.output("\r\nnext step"))
        view.announceNewOutput()
        #expect(spoken == ["result", "next step"])
    }

    @Test func unchangedOutputIsNotReplacedAndLatestOutputIsRead() throws {
        let (window, view, session, _) = try terminal(.agentPTY(target))
        defer { window.isHidden = true }
        var spoken: [String] = []
        view.isVoiceOverRunning = { true }
        var immediate: [Bool] = []
        view.announce = { spoken.append($0); immediate.append($1) }
        session.apply(.output("ready\r\n"))
        view.render()
        let replacements = view.textReplacements
        view.render()
        #expect(view.textReplacements == replacements)

        view.announceNewOutput()
        #expect(spoken.isEmpty, "The first look only records where the output stands")
        session.apply(.output("build passed\r\n"))
        view.render()
        #expect(view.textReplacements == replacements + 1)
        view.announceNewOutput()
        #expect(spoken == ["build passed"])
        #expect(view.textView.accessibilityCustomActions?.map(\.name) == ["Read latest output"])
        // Nothing more goes out until VoiceOver finishes, and then what arrived meanwhile is read together.
        session.apply(.output("step one\r\n"))
        view.announceNewOutput()
        session.apply(.output("step two\r\n"))
        view.announceNewOutput()
        #expect(spoken == ["build passed"])
        finish("something else")
        view.announceNewOutput()
        #expect(spoken == ["build passed"])
        finish("build passed")
        view.announceNewOutput()
        #expect(spoken == ["build passed", "step one\nstep two"])

        // Asking goes at once, even while an announcement is in flight.
        view.readLatestOutput()
        #expect(spoken.last == "ready\nbuild passed\nstep one\nstep two")
        #expect(immediate == [false, false, true])
    }
}
