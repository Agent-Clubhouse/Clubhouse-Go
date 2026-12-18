import SwiftUI

/// How a notice's place draws it (#1131). Each place passes the style it has always used, so moving onto the one
/// model changes nothing a person sees. A modifier the place never applied stays unapplied: an unset font or tint
/// inherits from the surroundings, as before.
struct CompanionNoticeStyle: Equatable {
    enum Tint: Equatable { case inherited, systemRed, error, warning, secondaryLabel }
    /// A leading SF Symbol, drawn as a `Label`; none draws plain `Text`.
    var icon: String?
    var font: Font?
    var tint: Tint = .inherited
    /// Wraps to any height instead of truncating.
    var wraps = false

    /// Plain text in its surroundings' font and color (Dispatcher recovery).
    static let plain = Self()
    /// System red (agent settings, app update).
    static let red = Self(tint: .systemRed)
    /// Warning color (finished runs, project changes).
    static let warning = Self(tint: .warning)
    /// Footnote in its surroundings' color (the Dispatcher tab's turn-on error).
    static let footnote = Self(font: .footnote)
    /// Caption in the error color, wrapping (helper and grant request rows, the Dispatcher switch).
    static let caption = Self(font: .caption, tint: .error, wraps: true)
    /// Subheadline in the secondary label color (Settings › Dispatcher's reset outcome).
    static let outcome = Self(font: .subheadline, tint: .secondaryLabel)
    /// Exclamation symbol, subheadline, error color (the new-agent sheet).
    static let sheetError = Self(icon: "exclamationmark.circle", font: .subheadline, tint: .error)
    /// Exclamation symbol in the warning color (the composer).
    static let composerWarning = Self(icon: "exclamationmark.circle", tint: .warning)
    /// Exclamation symbol, subheadline, in the card's color (the conversation's operation card).
    static let operationCard = Self(icon: "exclamationmark.circle", font: .subheadline)
    /// Exclamation symbol, subheadline, wrapping (the home not-sent cards).
    static let notSentCard = Self(icon: "exclamationmark.circle", font: .subheadline, wraps: true)
}

/// The one view an inline notice is drawn with: its words in its place's style, one static text that carries the
/// identifier its place gives it.
struct CompanionNoticeLabel: View {
    let text: String
    var style: CompanionNoticeStyle
    @Environment(\.companionPalette) private var palette

    init(_ text: String, style: CompanionNoticeStyle) { self.text = text; self.style = style }

    var body: some View {
        wrapping(tinted(sized(content)))
    }

    @ViewBuilder private var content: some View {
        if let icon = style.icon { Label(text, systemImage: icon) } else { Text(text) }
    }
    @ViewBuilder private func sized(_ view: some View) -> some View {
        if let font = style.font { view.font(font) } else { view }
    }
    @ViewBuilder private func tinted(_ view: some View) -> some View {
        switch style.tint {
        case .inherited: view
        case .systemRed: view.foregroundStyle(.red)
        case .error: view.foregroundStyle(Color(palette.error))
        case .warning: view.foregroundStyle(Color(palette.warning))
        case .secondaryLabel: view.foregroundStyle(Color(palette.secondaryLabel))
        }
    }
    @ViewBuilder private func wrapping(_ view: some View) -> some View {
        if style.wraps { view.fixedSize(horizontal: false, vertical: true) } else { view }
    }
}

extension CompanionNoticeLabel {
    /// The notice at `key` in its place's style, or nothing.
    @ViewBuilder static func at(_ key: CompanionNotice.Key, in store: CompanionStore, style: CompanionNoticeStyle,
                                identifier: String? = nil) -> some View {
        if let text = store.notices[key] {
            if let identifier {
                CompanionNoticeLabel(text, style: style).accessibilityIdentifier(identifier)
            } else {
                CompanionNoticeLabel(text, style: style)
            }
        }
    }
}

extension View {
    /// The one way a show-once notice is drawn: an alert with its title, its words and OK. OK, or any other dismissal,
    /// takes it down. A `shared` alert is attached by several screens that can be mounted at once; SwiftUI cannot
    /// present one alert from two of them, so only the screen that became active last presents it, and `shows`
    /// says whether this screen is one that may (#833).
    func companionNoticeAlert(_ title: String, _ key: CompanionNotice.Key, store: CompanionStore, when shows: Bool = true,
                              shared: Bool = false) -> some View {
        modifier(CompanionNoticeAlert(title: title, key: key, store: store, shows: shows, shared: shared))
    }
}

private struct CompanionNoticeAlert: ViewModifier {
    let title: String
    let key: CompanionNotice.Key
    let store: CompanionStore
    let shows: Bool
    let shared: Bool
    @State private var id = UUID()
    @State private var isOnScreen = false

    func body(content: Content) -> some View {
        // Read here, in body, so a notice appearing or going re-evaluates the alert wherever it is attached.
        let text = store.notices[key]
        let owner = store.noticeAlertOwners[key]?.current
        content
            .onAppear { isOnScreen = true; claim() }
            .onDisappear { isOnScreen = false; claim() }
            .onChange(of: shows) { claim() }
            .alert(title, isPresented: Binding(get: { shows && text != nil && (!shared || owner == id) },
                                               set: { if !$0 { store.dismissNotice(key) } })) {
                Button("OK", role: .cancel) { }
            } message: { Text(text ?? "") }
    }

    private func claim() {
        guard shared else { return }
        if shows && isOnScreen { store.claimNoticeAlert(key, id) } else { store.releaseNoticeAlert(key, id) }
    }
}

/// The one view a notice the person dismisses is drawn with: its words, any actions it offers, and Dismiss, on a
/// warning-tinted background. Its place's layout comes in as parameters, so each card looks as it always has.
struct CompanionNoticeCard<Actions: View>: View {
    let text: String
    var style: CompanionNoticeStyle
    /// The Spacer's minimum length before Dismiss; nil keeps the system default.
    var spacerMinLength: CGFloat?
    /// A rounded background; nil fills the card's rectangle.
    var cornerRadius: CGFloat?
    /// What VoiceOver reads for Dismiss; nil keeps the button's own title.
    var dismissLabel: String?
    /// The identifiers on the card and on its words, where its place has them.
    var identifier: String?
    var textIdentifier: String?
    let dismiss: () -> Void
    /// Whether the words sit in a stack with the actions under them.
    var stacksActions = true
    @ViewBuilder var actions: Actions
    @Environment(\.companionPalette) private var palette

    var body: some View {
        if let identifier { card.accessibilityIdentifier(identifier) } else { card }
    }

    private var card: some View {
        background(HStack(alignment: .top) {
            if stacksActions {
                VStack(alignment: .leading, spacing: 8) {
                    words
                    actions
                }
            } else {
                words
            }
            Spacer(minLength: spacerMinLength)
            dismissButton
        }
        .padding())
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var words: some View {
        if let textIdentifier {
            CompanionNoticeLabel(text, style: style).accessibilityIdentifier(textIdentifier)
        } else {
            CompanionNoticeLabel(text, style: style)
        }
    }
    @ViewBuilder private var dismissButton: some View {
        let button = Button("Dismiss", systemImage: "xmark", action: dismiss).labelStyle(.iconOnly)
        if let dismissLabel { button.accessibilityLabel(dismissLabel) } else { button }
    }
    @ViewBuilder private func background(_ view: some View) -> some View {
        let tint = Color(palette.warning).opacity(0.12)
        if let cornerRadius { view.background(tint, in: RoundedRectangle(cornerRadius: cornerRadius)) } else { view.background(tint) }
    }
}

extension CompanionNoticeCard where Actions == EmptyView {
    /// A card with no actions: its words sit directly beside Dismiss.
    init(_ text: String, style: CompanionNoticeStyle, spacerMinLength: CGFloat? = nil, cornerRadius: CGFloat? = nil,
         dismissLabel: String? = nil, identifier: String? = nil, textIdentifier: String? = nil, dismiss: @escaping () -> Void) {
        self.init(text: text, style: style, spacerMinLength: spacerMinLength, cornerRadius: cornerRadius, dismissLabel: dismissLabel,
                  identifier: identifier, textIdentifier: textIdentifier, dismiss: dismiss, stacksActions: false) { EmptyView() }
    }
}
