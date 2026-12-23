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
        try await settle()
        #expect(view.textReplacements == replacements + 1)
        #expect(view.redraws == redraws + 1)
    }

    private func finish(_ text: String) {
        NotificationCenter.default.post(name: UIAccessibility.announcementDidFinishNotification, object: nil,
                                        userInfo: [UIAccessibility.announcementStringValueUserInfoKey: text])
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
