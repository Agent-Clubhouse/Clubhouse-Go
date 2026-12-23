import SwiftUI
import UIKit
import ClubhouseTransport

/// Opens terminals from anywhere: a project's header menu and page, an agent's long-press and chat menus.
struct CompanionTerminalAction: Equatable {
    let availability: @MainActor (CompanionTerminalScope) -> CompanionTerminalAvailability
    let open: @MainActor (CompanionTerminalScope) -> Void
    private let identity: CompanionActionIdentity

    init(availability: @escaping @MainActor (CompanionTerminalScope) -> CompanionTerminalAvailability,
         open: @escaping @MainActor (CompanionTerminalScope) -> Void) {
        self.availability = availability
        self.open = open
        self.identity = .instance(UUID())
    }

    init(identity: UUID,
         availability: @escaping @MainActor (CompanionTerminalScope) -> CompanionTerminalAvailability,
         open: @escaping @MainActor (CompanionTerminalScope) -> Void) {
        self.availability = availability
        self.open = open
        self.identity = .bridged(identity)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity
    }
}

extension EnvironmentValues {
    @Entry var companionTerminal: CompanionTerminalAction? = nil
}

/// "Terminal" in a menu: a shell at the project root, or in the agent's worktree. Hidden when the desktop has no terminals.
struct CompanionTerminalMenuItem: View {
    let scope: CompanionTerminalScope
    @Environment(\.companionTelemetryScreen) private var screen
    @Environment(\.companionTerminal) private var terminal
    #if DEBUG
    @Environment(\.companionHomeBuildCounting) private var countsHomeBuilds
    #endif
    var body: some View {
        #if DEBUG
        let _ = CompanionHomeBuildProbe.count(.rowMenu, when: countsHomeBuilds)
        let _ = CompanionHomeBuildProbe.count(.rowMenuTerminal, when: countsHomeBuilds)
        #endif
        if let terminal {
            let availability = terminal.availability(scope)
            if availability.isShown {
                Button("Terminal", systemImage: "terminal") {
                    CompanionUIActions.record(scope.agent == nil ? .openProjectTerminal : .openAgentTerminal, on: screen)
                    terminal.open(scope)
                }
                    .disabled(!availability.isAvailable)
            }
        }
    }
}

// MARK: Full screen

/// A full-screen terminal, presented over everything: the shell (or agent PTY), the key bar, and its state.
struct CompanionTerminalScreenView: View {
    @Bindable var store: CompanionStore
    let scope: CompanionTerminalScope
    @Environment(\.dismiss) private var dismiss
    @State private var session: CompanionTerminalSession?
    @State private var openError: String?
    @State private var copied = false
    @State private var focus = CompanionTerminalFocus()
    @State private var showLinks = false
    /// What the Links sheet asked to open, shown once the sheet has gone.
    @State private var pendingLink: CompanionTerminalLink?
    /// The keyboard was up when a sheet or page covered the terminal, and comes back with it.
    @State private var keyboardWasUp = false

    var body: some View {
        if case .agentPTY(let target) = scope, store.agent(for: target)?.usesReadOnlyAgentBuffer == true {
            CompanionAgentBufferView(store: store, target: target)
        } else { interactiveBody }
    }
    private var interactiveBody: some View {
        NavigationStack {
            Group {
                if let session {
                    CompanionTerminalPane(session: session, colors: colors, focus: focus,
                                          offline: .init(store: store, hostID: scope.hostID))
                } else {
                    ContentUnavailableView("Terminal unavailable", systemImage: "terminal", description: Text(openError ?? ""))
                }
            }
            .navigationTitle(session?.title ?? "Terminal")
            .navigationBarTitleDisplayMode(.inline)
            .companionSheetChrome(kind: .readOnly, usesTheme: false, dismissIdentifier: "terminal-done", onDismiss: {
                CompanionUIActions.record(.done, on: .terminal)
                dismiss()
            })
            .toolbarBackground(Color(colors.background), for: .navigationBar)
            .toolbarColorScheme(colors.background.luminance < 0.4 ? .dark : .light, for: .navigationBar)
            .toolbar {
                if let session {
                    if !session.links.isEmpty {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button {
                                keyboardWasUp = focus.isEditing
                                showLinks = true
                            } label: {
                                Image(systemName: "link").foregroundStyle(Color(colors.foreground)).accessibilityLabel("Links")
                            }
                            .accessibilityIdentifier("terminal-links")
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button("Copy all", systemImage: "doc.on.doc") {
                                CompanionUIActions.record(.copyTerminalOutput, on: .terminal)
                                UIPasteboard.general.string = session.screen.plainText()
                                copied = true
                            }
                            if case .exited = session.state {
                                Button(restartLabel, systemImage: "arrow.clockwise") {
                                    CompanionUIActions.record(.restartTerminal, on: .terminal)
                                    session.restart()
                                }
                            }
                            if case .failed = session.state {
                                Button("Try again", systemImage: "arrow.clockwise") {
                                    CompanionUIActions.record(.retry, on: .terminal)
                                    session.restart()
                                }
                            }
                            if let cwd = session.cwd { Section(cwd) {} }
                        } label: { Label("Terminal actions", systemImage: "ellipsis") }
                        .accessibilityIdentifier("terminal-menu")
                    }
                }
            }
        }
        .companionTelemetryScreen(.terminal)
        .tint(Color(colors.foreground))
        .sensoryFeedback(.success, trigger: copied) { _, now in now }
        .task(id: copied) {
            guard copied else { return }
            try? await AnnexClock.live.sleep(.seconds(1.5)); copied = false
        }
        .sheet(isPresented: $showLinks, onDismiss: linksDismissed) {
            if let session {
                CompanionTerminalLinksSheet(links: session.links) { link in
                    pendingLink = link
                    showLinks = false
                }
            }
        }
        .onAppear(perform: open)
        // The browser is presented over full screen, which doesn't take this view off screen, so this only runs when
        // the terminal itself goes (Done, or every presentation cleared by an App Intent): then the shell ends.
        .onDisappear { session?.close() }
    }

    private func linksDismissed() {
        if let link = pendingLink {
            pendingLink = nil
            guard let session else { return }
            session.openInBrowser(link)
            let shown = CompanionInAppBrowser.present(link) {
                session.browserDismissed()
                restoreKeyboard()
            }
            if !shown { session.browserDismissed(); restoreKeyboard() }
        } else {
            restoreKeyboard()
        }
    }

    private func restoreKeyboard() {
        guard keyboardWasUp else { return }
        keyboardWasUp = false
        focus.show()
    }

    private var restartLabel: String { scope.resizesPTY ? "New shell" : "Reattach" }

    private var colors: CompanionTerminalColors {
        (store.hosts.first { $0.id == scope.hostID }?.theme ?? .clubhouse).terminal
    }

    private func open() {
        guard session == nil else { return }
        do {
            let session = try store.makeTerminal(scope)
            session.start()
            self.session = session
        } catch {
            openError = error.localizedDescription
        }
    }
}

/// A terminal-mode agent's own PTY in its chat, where the "runs in a terminal" notice was.
struct CompanionAgentTerminalPane: View {
    @Bindable var store: CompanionStore
    let target: CompanionTarget
    @State private var session: CompanionTerminalSession?
    @State private var openError: String?

    var body: some View {
        if store.agent(for: target)?.usesReadOnlyAgentBuffer == true {
            CompanionAgentBufferView(store: store, target: target, embedded: true)
        } else { interactiveBody }
    }
    private var interactiveBody: some View {
        Group {
            if let session {
                CompanionTerminalPane(session: session, colors: (store.host(for: target)?.theme ?? .clubhouse).terminal,
                                      offline: .init(store: store, hostID: target.hostID))
            } else if let openError {
                ContentUnavailableView("Terminal unavailable", systemImage: "terminal", description: Text(openError))
            } else {
                ProgressView()
            }
        }
        .task(id: target) {
            guard session == nil else { return }
            do {
                let session = try store.makeTerminal(.agentPTY(target))
                session.start()
                self.session = session
            } catch {
                openError = error.localizedDescription
            }
        }
        .onDisappear { session?.close(); session = nil }
    }
}

// MARK: Pane

/// The terminal itself: its state, the screen, and the key bar above the keyboard.
struct CompanionTerminalPane: View {
    let session: CompanionTerminalSession
    let colors: CompanionTerminalColors
    /// Set while the terminal's computer has settled as offline: the banner says so instead of spinning.
    private let offline: Offline?
    struct Offline {
        let label: String
        let retry: () -> Void
        init?(store: CompanionStore, hostID: String) {
            guard let host = store.hostMetadata(forHostID: hostID), host.connection == .offline else { return nil }
            label = "\(CompanionOfflineLabel.text(host.connection, lastSeen: host.lastSeen)). The terminal reopens when it reconnects."
            retry = { Task { await store.reconnect(hostID: hostID) } }
        }
    }
    /// The full-screen terminal shares its focus with the toolbar, which restores the keyboard after a sheet or page.
    private let sharedFocus: CompanionTerminalFocus?
    @State private var ownFocus = CompanionTerminalFocus()
    @Environment(\.companionTelemetryScreen) private var screen
    private var focus: CompanionTerminalFocus { sharedFocus ?? ownFocus }

    init(session: CompanionTerminalSession, colors: CompanionTerminalColors, focus: CompanionTerminalFocus? = nil, offline: Offline? = nil) {
        self.session = session; self.colors = colors; sharedFocus = focus; self.offline = offline
    }

    var body: some View {
        VStack(spacing: 0) {
            statusBanner
            CompanionTerminalCanvas(session: session, colors: colors, revision: session.revision, focus: focus)
                .accessibilityElement(children: .contain)
            CompanionTerminalKeyBar(session: session, focus: focus, colors: colors)
        }
        .background(Color(colors.background))
    }

    @ViewBuilder private var statusBanner: some View {
        switch session.state {
        case .running:
            if let message = session.inputError {
                banner(message, systemImage: "exclamationmark.triangle", action: ("Dismiss", .close, session.clearInputError))
            }
        case .closed: EmptyView()
        case .connecting where offline != nil, .reconnecting where offline != nil:
            if let offline { banner(offline.label, systemImage: "wifi.slash", action: ("Retry", .retry, offline.retry)) }
        case .connecting: banner("Connecting…", systemImage: nil, progress: true)
        case .reconnecting: banner("Reconnecting to your computer…", systemImage: nil, progress: true)
        case .exited(let code):
            banner(code.map { "Exited with code \($0)." } ?? "Exited.", systemImage: "stop.circle",
                   action: (session.scope.resizesPTY ? "New shell" : "Reattach", .restartTerminal, session.restart))
        case .failed(let message):
            banner(message, systemImage: "exclamationmark.triangle", action: ("Try again", .retry, session.restart))
        }
    }

    private func banner(_ text: String, systemImage: String?, progress: Bool = false, action: (String, AnnexUIAction.Control, () -> Void)? = nil) -> some View {
        HStack(spacing: 8) {
            if progress { ProgressView().controlSize(.small) }
            if let systemImage { Image(systemName: systemImage) }
            Text(text).font(.footnote).frame(maxWidth: .infinity, alignment: .leading)
            if let action {
                Button(action.0) {
                    CompanionUIActions.record(action.1, on: screen)
                    action.2()
                }.font(.footnote.weight(.semibold)).accessibilityIdentifier("terminal-retry")
            }
        }
        .foregroundStyle(Color(colors.foreground))
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Color(colors.foreground).opacity(0.08))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("terminal-status")
    }
}

/// Lets SwiftUI buttons show and hide the keyboard of the UIKit view that takes typing.
@MainActor @Observable final class CompanionTerminalFocus {
    // ARC-only teardown; reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}
    @ObservationIgnored weak var view: CompanionTerminalUIView?
    private(set) var isEditing = false
    func toggle() { if isEditing { _ = view?.resignFirstResponder() } else { show() } }
    /// Brings the keyboard up. Right after a sheet or page goes, the terminal isn't back in its window yet, so it
    /// tries again a few times rather than giving up on the first.
    func show(attempts: Int = 8) {
        guard !isEditing, attempts > 0 else { return }
        if view?.window == nil || view?.becomeFirstResponder() != true {
            AnnexClock.live.after(.milliseconds(150)) { [weak self] in self?.show(attempts: attempts - 1) }
        }
    }
    func editingChanged(_ editing: Bool) { isEditing = editing }
}

// MARK: Key bar

/// Esc, Tab, Ctrl, ⌃C, the arrows and the symbols a phone keyboard hides, then Paste and the keyboard.
struct CompanionTerminalKeyBar: View {
    let session: CompanionTerminalSession
    let focus: CompanionTerminalFocus
    let colors: CompanionTerminalColors
    @Environment(\.companionTelemetryScreen) private var screen
    private static let symbols = ["|", "~", "/", "-", "*", "$", "&", ">"]
    fileprivate static let hitSize: CGFloat = 44

    var body: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    key("esc", "Escape", id: "esc", control: .terminalEscape) { session.press(.escape) }
                    key("tab", "Tab", id: "tab", control: .terminalTab) { session.press(.tab) }
                    key("ctrl", "Control", id: "ctrl", control: .terminalControl, selected: session.controlArmed) { session.controlArmed.toggle() }
                    key("⌃C", "Interrupt", id: "interrupt", control: .terminalInterrupt) { session.press(.interrupt) }
                    icon("arrow.left", "Left", id: "left", control: .terminalLeft) { session.press(.left) }
                    icon("arrow.up", "Up", id: "up", control: .terminalUp) { session.press(.up) }
                    icon("arrow.down", "Down", id: "down", control: .terminalDown) { session.press(.down) }
                    icon("arrow.right", "Right", id: "right", control: .terminalRight) { session.press(.right) }
                    ForEach(Self.symbols, id: \.self) { symbol in
                        key(symbol, symbol, id: symbol, control: .terminalSymbol) { session.type(symbol) }
                    }
                }
                .padding(.horizontal, 8)
            }
            PasteButton(payloadType: String.self) { strings in
                CompanionUIActions.record(.pasteTerminalInput, on: screen)
                Task { @MainActor in session.paste(strings.joined(separator: "\n")) }
            }
            // The system draws and hit-tests this control, so it has to be large itself rather than padded.
            .labelStyle(.titleAndIcon).buttonBorderShape(.capsule).controlSize(.large)
            .frame(minWidth: Self.hitSize, minHeight: Self.hitSize)
            .accessibilityIdentifier("terminal-paste")
            Button {
                CompanionUIActions.record(.toggleTerminalKeyboard, on: screen)
                focus.toggle()
            } label: {
                Image(systemName: focus.isEditing ? "keyboard.chevron.compact.down" : "keyboard")
                    .frame(minWidth: Self.hitSize, minHeight: Self.hitSize)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(focus.isEditing ? "Hide keyboard" : "Show keyboard")
            .accessibilityIdentifier("terminal-keyboard")
            .padding(.trailing, 8)
        }
        .disabled(!session.state.isLive)
        .foregroundStyle(Color(colors.foreground))
        .background(Color(colors.foreground).opacity(0.06))
    }

    private func key(_ title: String, _ label: String, id: String, control: AnnexUIAction.Control, selected: Bool = false, action: @escaping () -> Void) -> some View {
        Button {
            CompanionUIActions.record(control, on: screen)
            action()
        } label: {
            Text(title).font(.system(.callout, design: .monospaced).weight(.medium)).frame(minWidth: 30, minHeight: 32)
        }
        .buttonStyle(CompanionTerminalKeyStyle(selected: selected, colors: colors))
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("terminal-key-\(id)")
    }

    private func icon(_ systemImage: String, _ label: String, id: String, control: AnnexUIAction.Control, action: @escaping () -> Void) -> some View {
        Button {
            CompanionUIActions.record(control, on: screen)
            action()
        } label: {
            Image(systemName: systemImage).font(.callout.weight(.medium)).frame(minWidth: 30, minHeight: 32)
        }
        .buttonStyle(CompanionTerminalKeyStyle(selected: false, colors: colors))
        .accessibilityLabel(label)
        .accessibilityIdentifier("terminal-key-\(id)")
    }
}

private struct CompanionTerminalKeyStyle: ButtonStyle {
    let selected: Bool
    let colors: CompanionTerminalColors
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 6)
            .foregroundStyle(Color(selected ? colors.background : colors.foreground))
            .background(Color(selected ? colors.cursor : colors.foreground).opacity(selected ? 1 : configuration.isPressed ? 0.25 : 0.12),
                        in: .rect(cornerRadius: 8))
            // The hit area is larger than the drawn key, so a thumb doesn't land on the neighbouring one.
            .frame(minWidth: CompanionTerminalKeyBar.hitSize, minHeight: CompanionTerminalKeyBar.hitSize)
            .contentShape(Rectangle())
    }
}

// MARK: Canvas

/// The screen in a read-only, selectable text view, with a key-input view that sends typing to the PTY.
struct CompanionTerminalCanvas: UIViewRepresentable {
    let session: CompanionTerminalSession
    let colors: CompanionTerminalColors
    /// Read here so SwiftUI redraws on every screen change.
    let revision: Int
    let focus: CompanionTerminalFocus

    func makeUIView(context: Context) -> CompanionTerminalUIView {
        let view = CompanionTerminalUIView(session: session, colors: colors)
        view.onEditingChanged = { [focus] in focus.editingChanged($0) }
        focus.view = view
        // A shell is for typing; an agent's terminal is mostly for watching.
        view.focusWhenShown = session.scope.resizesPTY
        return view
    }

    func updateUIView(_ view: CompanionTerminalUIView, context: Context) {
        view.colors = colors
        view.setNeedsRender()
    }
}

final class CompanionTerminalUIView: UIView, UITextViewDelegate, UIGestureRecognizerDelegate {
    private let session: CompanionTerminalSession
    var colors: CompanionTerminalColors { didSet { if colors != oldValue { applyColors(); setNeedsRender() } } }
    var onEditingChanged: ((Bool) -> Void)?
    let textView = UITextView(usingTextLayoutManager: false)
    /// Scrolls an agent terminal sideways when the desktop's columns are wider than the phone.
    let horizontalScroll = UIScrollView()
    private let keyInput: CompanionTerminalKeyInput
    private var renderTask: Task<Void, Never>?
    /// The earliest time for the next redraw. Not a wall-clock time: a clock set back would hold up the output.
    private var nextRender = ContinuousClock.now
    private var followsOutput = true
    private var measuredSize = CGSize.zero
    private var resizeWork: Task<Void, Never>?
    private(set) var fontSize = CGFloat(CompanionTerminalMetrics.baseSize)
    private var fittedCols = 0
    private(set) var zoom = 1.0
    private var unzoomedSize = CompanionTerminalMetrics.baseSize
    private var lastRendered: NSAttributedString?
    private(set) var textReplacements = 0
    private(set) var redraws = 0
    private var output = CompanionTerminalOutputTracker()
    private var announceTask: Task<Void, Never>?
    /// The announcement VoiceOver hasn't finished. Nothing more is posted until it does.
    private var speaking: String?
    private var speechTimeout: Task<Void, Never>?
    private var lastAnnouncement: Date?
    private var lastTyped = Date.distantPast
    var isVoiceOverRunning: () -> Bool = { UIAccessibility.isVoiceOverRunning }
    /// New output is queued, so it doesn't cut off what VoiceOver is saying. What the person asked for is immediate.
    var announce: (_ text: String, _ immediate: Bool) -> Void = { text, immediate in
        let priority: UIAccessibilityPriority = immediate ? .high : .default
        UIAccessibility.post(notification: .announcement, argument: NSAttributedString(string: text, attributes: [
            .accessibilitySpeechQueueAnnouncement: !immediate, .accessibilitySpeechAnnouncementPriority: priority,
        ]))
    }
    private static let inset = UIEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)

    init(session: CompanionTerminalSession, colors: CompanionTerminalColors) {
        self.session = session; self.colors = colors
        keyInput = CompanionTerminalKeyInput(session: session)
        super.init(frame: .zero)
        keyInput.owner = self
        keyInput.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        addSubview(keyInput)
        textView.isEditable = false
        textView.isSelectable = true
        textView.textContainerInset = Self.inset
        textView.textContainer.lineFragmentPadding = 0
        textView.textContainer.lineBreakMode = .byCharWrapping
        textView.alwaysBounceVertical = true
        textView.keyboardDismissMode = .interactive
        textView.delegate = self
        textView.accessibilityIdentifier = "terminal-output"
        textView.accessibilityLabel = "Terminal output"
        textView.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "Read latest output") { [weak self] _ in
            self?.readLatestOutput() ?? false
        }]
        horizontalScroll.contentInsetAdjustmentBehavior = .never
        horizontalScroll.scrollsToTop = false
        horizontalScroll.isScrollEnabled = !session.scope.resizesPTY
        horizontalScroll.addSubview(textView)
        addSubview(horizontalScroll)
        if !session.scope.resizesPTY {
            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
            pinch.delegate = self
            addGestureRecognizer(pinch)
        }
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: CompanionTerminalUIView, _) in
            view.fitToSize()
        }
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        tap.cancelsTouchesInView = false
        textView.addGestureRecognizer(tap)
        // A selector observer is removed with the view.
        NotificationCenter.default.addObserver(self, selector: #selector(announcementFinished(_:)),
                                               name: UIAccessibility.announcementDidFinishNotification, object: nil)
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func applyColors() {
        keyInput.appearance = colors.background.luminance < 0.4 ? .dark : .light
        backgroundColor = UIColor(colors.background)
        textView.backgroundColor = UIColor(colors.background)
        textView.tintColor = UIColor(colors.cursor)
    }

    @objc private func tapped() {
        // A tap with text selected clears the selection; the next one brings the keyboard back.
        if textView.selectedRange.length == 0, !isFirstResponder { _ = becomeFirstResponder() }
    }

    // MARK: Size

    override func layoutSubviews() {
        super.layoutSubviews()
        horizontalScroll.frame = bounds
        layoutText()
        guard bounds.size != measuredSize, bounds.width > 0, bounds.height > 0 else { return }
        measuredSize = bounds.size
        // Rotation and the keyboard animate the size; send the size it settles at.
        resizeWork?.cancel()
        resizeWork = AnnexClock.live.after(.milliseconds(150)) { [weak self] in self?.fitToSize() }
        if !session.scope.resizesPTY { fitToSize() }
    }

    private func cellSize(_ size: CGFloat) -> CGSize {
        let font = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
        return CGSize(width: ("M" as NSString).size(withAttributes: [.font: font]).width, height: font.lineHeight)
    }

    private func fitToSize() {
        fit()
        setNeedsRender()
    }

    /// The font for the person's text size and the space there is. A shell's new grid goes to the computer.
    private func fit() {
        let width = bounds.width - Self.inset.left - Self.inset.right
        let height = bounds.height - Self.inset.top - Self.inset.bottom
        guard width > 0, height > 0 else { return }
        let perPoint = Double(cellSize(100).width / 100)
        let metrics = UIFontMetrics(forTextStyle: .body)
        func scaled(_ size: Double) -> Double { Double(metrics.scaledValue(for: CGFloat(size), compatibleWith: traitCollection)) }
        if session.scope.resizesPTY {
            fontSize = CGFloat(CompanionTerminalMetrics.shellFontSize(scaled: scaled(CompanionTerminalMetrics.baseSize),
                                                                      width: Double(width), advancePerPoint: perPoint))
            let cell = cellSize(fontSize)
            let grid = CompanionTerminalMetrics.gridSize(width: Double(width), height: Double(height),
                                                         cellWidth: Double(cell.width), cellHeight: Double(cell.height))
            session.resize(cols: grid.cols, rows: grid.rows)
        } else {
            // An agent's PTY keeps the desktop's columns.
            fittedCols = session.screen.cols
            fontSize = CGFloat(CompanionTerminalMetrics.agentFontSize(width: Double(width), cols: fittedCols, advancePerPoint: perPoint,
                                                                      scaledFloor: scaled(CompanionTerminalMetrics.agentFloorBase), zoom: zoom))
            unzoomedSize = CompanionTerminalMetrics.agentUnzoomedSize(width: Double(width), cols: fittedCols, advancePerPoint: perPoint,
                                                                      scaledFloor: scaled(CompanionTerminalMetrics.agentFloorBase))
        }
        layoutText()
    }

    private func layoutText() {
        var width = bounds.width
        if !session.scope.resizesPTY {
            // A point spare, so rounding never wraps the last column.
            let columns = (cellSize(fontSize).width * CGFloat(session.screen.cols)).rounded(.up) + 1
            width = max(width, columns + Self.inset.left + Self.inset.right)
        }
        textView.frame = CGRect(x: 0, y: 0, width: width, height: bounds.height)
        horizontalScroll.contentSize = textView.frame.size
        let furthest = max(0, width - bounds.width)
        if horizontalScroll.contentOffset.x > furthest { horizontalScroll.contentOffset.x = furthest }
    }

    @objc private func pinched(_ pinch: UIPinchGestureRecognizer) {
        guard pinch.state == .began || pinch.state == .changed else { return }
        // Applied step by step, so reversing at a limit takes effect at once.
        setZoom(zoom * Double(pinch.scale))
        pinch.scale = 1
    }

    func setZoom(_ value: Double) {
        zoom = CompanionTerminalMetrics.effectiveZoom(value, size: unzoomedSize)
        fitToSize()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    // MARK: Render

    /// Output can arrive hundreds of times a second; the screen redraws at most 30 times, and less often when a
    /// redraw is slow.
    func setNeedsRender() {
        guard renderTask == nil else { return }
        renderTask = AnnexClock.live.after(max(.zero, nextRender - .now)) { [weak self] in
            // Setting the text reports a selection change, which asks for another redraw. This task stays in place until
            // the redraw is over, so that request is dropped: what it would draw has just been drawn.
            self?.render()
            self?.renderTask = nil
        }
    }

    func render() {
        scheduleAnnouncement()
        // Redrawing would clear a selection the user is making; it resumes once they're done.
        guard textView.selectedRange.length == 0 else { return }
        redraws += 1
        let started = ContinuousClock.now
        defer {
            let ended = ContinuousClock.now
            nextRender = ended + CompanionTerminalMetrics.redrawPause(after: ended - started)
        }
        // A snapshot can bring the desktop's column count after the view was first measured.
        if !session.scope.resizesPTY, session.screen.cols != fittedCols { fit() }
        let text = CompanionTerminalRenderer.attributed(session.screen, colors: colors, fontSize: fontSize,
                                                        showCursor: isFirstResponder || !session.scope.resizesPTY)
        // Replacing the same text would move VoiceOver's reading position.
        if lastRendered?.isEqual(to: text) != true {
            lastRendered = text
            textView.attributedText = text
            textReplacements += 1
        }
        if followsOutput { scrollToBottom() }
    }

    private func scrollToBottom() {
        textView.layoutIfNeeded()
        let bottom = max(-textView.adjustedContentInset.top, textView.contentSize.height - textView.bounds.height + textView.adjustedContentInset.bottom)
        textView.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
    }

    // MARK: VoiceOver

    private var outputLines: [String] { session.screen.plainText().components(separatedBy: "\n") }

    /// Looks at new output after it settles, at a limited rate, and only while VoiceOver is on.
    private func scheduleAnnouncement() {
        guard isVoiceOverRunning() else {
            announceTask?.cancel(); announceTask = nil
            speechTimeout?.cancel(); speechTimeout = nil
            speaking = nil
            output.reset()
            return
        }
        guard announceTask == nil else { return }
        let delay = CompanionTerminalOutputTracker.delay(since: lastAnnouncement.map { Date().timeIntervalSince($0) })
        announceTask = AnnexClock.live.after(.seconds(delay)) { [weak self] in
            self?.announceTask = nil
            self?.announceNewOutput()
        }
    }

    func announceNewOutput() {
        // While VoiceOver is still speaking, output isn't looked at, so what arrives meanwhile is read as one.
        guard isVoiceOverRunning(), window != nil, speaking == nil else { return }
        guard let text = output.observe(outputLines, typing: Date().timeIntervalSince(lastTyped) < 2) else { return }
        lastAnnouncement = Date()
        speak(text, immediate: false)
    }

    @discardableResult
    func readLatestOutput() -> Bool {
        announceTask?.cancel(); announceTask = nil
        // What is read now is not announced again.
        _ = output.observe(outputLines)
        speak(CompanionTerminalOutputTracker.latestOutput(session.screen.readableLines) ?? "No output yet", immediate: true)
        return true
    }

    private func speak(_ text: String, immediate: Bool) {
        speaking = text
        speechTimeout?.cancel()
        let timeout = CompanionTerminalOutputTracker.speechTimeout(characters: text.count)
        speechTimeout = AnnexClock.live.after(.seconds(timeout)) { [weak self] in self?.speechEnded() }
        announce(text, immediate)
    }

    @objc private func announcementFinished(_ notification: Notification) {
        let value = notification.userInfo?[UIAccessibility.announcementStringValueUserInfoKey]
        // Other announcements finish too; only this view's own one lets the next go.
        guard let text = (value as? String) ?? (value as? NSAttributedString)?.string, text == speaking else { return }
        speechEnded()
    }

    private func speechEnded() {
        speechTimeout?.cancel(); speechTimeout = nil
        speaking = nil
        scheduleAnnouncement()
    }

    fileprivate func noteTyping() { lastTyped = Date() }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView.isTracking || scrollView.isDecelerating else { return }
        let distance = scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom - scrollView.contentOffset.y
        followsOutput = distance < 24
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
        if textView.selectedRange.length == 0 { setNeedsRender() }
    }

    // UITextView already owns an edit-menu interaction for selection and Copy. Expose the
    // standard Paste action in its responder chain, sending input instead of editing output.
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) { return session.state.isLive && UIPasteboard.general.hasStrings }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        guard session.state.isLive else { return }
        textView.selectedRange = NSRange(location: 0, length: 0)
        keyInput.paste(sender)
        setNeedsRender()
    }

    // MARK: Keyboard

    /// Typing goes to a small view of its own, so the output stays an accessible, selectable text view.
    override var isFirstResponder: Bool { keyInput.isFirstResponder }
    override func becomeFirstResponder() -> Bool { keyInput.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool { keyInput.resignFirstResponder() }

    fileprivate func editingChanged(_ editing: Bool) {
        if editing { followsOutput = true }
        onEditingChanged?(editing)
        setNeedsRender()
    }

    /// The keyboard comes up as soon as the terminal is on screen, when it should.
    var focusWhenShown = false
    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, focusWhenShown else { return }
        focusWhenShown = false
        DispatchQueue.main.async { [weak self] in _ = self?.becomeFirstResponder() }
    }
}

/// The view that takes the keyboard: typing, Return and Delete, paste, and a hardware keyboard's keys.
final class CompanionTerminalKeyInput: UIView, UIKeyInput {
    private let session: CompanionTerminalSession
    weak var owner: CompanionTerminalUIView?
    var appearance: UIKeyboardAppearance = .dark

    init(session: CompanionTerminalSession) {
        self.session = session
        super.init(frame: .zero)
        isAccessibilityElement = true
        accessibilityLabel = "Terminal input"
        accessibilityIdentifier = "terminal-input"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var canBecomeFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { owner?.editingChanged(true) }
        return became
    }
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { owner?.editingChanged(false) }
        return resigned
    }

    var hasText: Bool { true }
    func insertText(_ text: String) { owner?.editingChanged(true); owner?.noteTyping(); session.type(text) }
    func deleteBackward() { owner?.noteTyping(); session.press(.backspace) }

    var autocorrectionType: UITextAutocorrectionType { get { .no } set {} }
    var autocapitalizationType: UITextAutocapitalizationType { get { .none } set {} }
    var spellCheckingType: UITextSpellCheckingType { get { .no } set {} }
    var smartQuotesType: UITextSmartQuotesType { get { .no } set {} }
    var smartDashesType: UITextSmartDashesType { get { .no } set {} }
    var smartInsertDeleteType: UITextSmartInsertDeleteType { get { .no } set {} }
    var inlinePredictionType: UITextInlinePredictionType { get { .no } set {} }
    var keyboardAppearance: UIKeyboardAppearance { get { appearance } set {} }

    override func paste(_ sender: Any?) { session.paste(UIPasteboard.general.string ?? "") }
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        action == #selector(paste(_:)) ? session.state.isLive && UIPasteboard.general.hasStrings : super.canPerformAction(action, withSender: sender)
    }

    /// A hardware keyboard's arrows, Escape and Ctrl-letters.
    override var keyCommands: [UIKeyCommand]? {
        let keys: [(String, CompanionTerminalKey)] = [(UIKeyCommand.inputUpArrow, .up), (UIKeyCommand.inputDownArrow, .down),
                                                      (UIKeyCommand.inputLeftArrow, .left), (UIKeyCommand.inputRightArrow, .right),
                                                      (UIKeyCommand.inputEscape, .escape), (UIKeyCommand.inputHome, .home), (UIKeyCommand.inputEnd, .end),
                                                      (UIKeyCommand.inputPageUp, .pageUp), (UIKeyCommand.inputPageDown, .pageDown)]
        var commands = keys.map { input, _ in UIKeyCommand(input: input, modifierFlags: [], action: #selector(hardwareKey(_:))) }
        commands += "abcdefghijklmnopqrstuvwxyz[]\\".map { UIKeyCommand(input: String($0), modifierFlags: .control, action: #selector(hardwareKey(_:))) }
        commands.forEach { $0.wantsPriorityOverSystemBehavior = true }
        return commands
    }

    @objc private func hardwareKey(_ command: UIKeyCommand) {
        guard let input = command.input else { return }
        if command.modifierFlags.contains(.control) { session.type(CompanionTerminalInput.control(input)); return }
        let keys: [String: CompanionTerminalKey] = [UIKeyCommand.inputUpArrow: .up, UIKeyCommand.inputDownArrow: .down, UIKeyCommand.inputLeftArrow: .left,
                                                    UIKeyCommand.inputRightArrow: .right, UIKeyCommand.inputEscape: .escape, UIKeyCommand.inputHome: .home,
                                                    UIKeyCommand.inputEnd: .end, UIKeyCommand.inputPageUp: .pageUp, UIKeyCommand.inputPageDown: .pageDown]
        if let key = keys[input] { session.press(key) }
    }
}

extension UIColor {
    convenience init(_ rgb: CompanionRGB) { self.init(red: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1) }
}

/// The screen as styled text: the theme's terminal colors, bold and italic faces, and the cursor as a block.
enum CompanionTerminalRenderer {
    static func attributed(_ screen: CompanionTerminalScreen, colors: CompanionTerminalColors, fontSize: CGFloat, showCursor: Bool) -> NSAttributedString {
        let regular = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let bold = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .bold)
        func font(_ style: CompanionTerminalScreen.Style) -> UIFont {
            let base = style.bold ? bold : regular
            guard style.italic, let descriptor = base.fontDescriptor.withSymbolicTraits(base.fontDescriptor.symbolicTraits.union(.traitItalic)) else { return base }
            return UIFont(descriptor: descriptor, size: fontSize)
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byCharWrapping
        let result = NSMutableAttributedString()
        let newline = NSAttributedString(string: "\n", attributes: [.font: regular, .paragraphStyle: paragraph])
        for (index, line) in screen.renderedLines(showCursor: showCursor).enumerated() {
            if index > 0 { result.append(newline) }
            for run in line {
                var (foreground, background) = colors.colors(for: run.style)
                if run.isCursor { background = colors.cursor; foreground = colors.background }
                var attributes: [NSAttributedString.Key: Any] = [.font: font(run.style), .foregroundColor: UIColor(foreground), .paragraphStyle: paragraph]
                if let background { attributes[.backgroundColor] = UIColor(background) }
                if run.style.underline { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                if run.style.strikethrough { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                result.append(NSAttributedString(string: run.text, attributes: attributes))
            }
        }
        if result.length == 0 { result.append(NSAttributedString(string: " ", attributes: [.font: regular])) }
        return result
    }
}
