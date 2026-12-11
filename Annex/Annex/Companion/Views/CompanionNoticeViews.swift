import SwiftUI

/// The one way an inline notice is drawn (#1131): its words in its tone's color, wrapping, read as one static text that
/// carries the identifier its place gives it.
struct CompanionNoticeLabel: View {
    let text: String
    var tone: CompanionNotice.Tone = .error
    @Environment(\.companionPalette) private var palette

    init(_ text: String, tone: CompanionNotice.Tone = .error) { self.text = text; self.tone = tone }

    var body: some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var color: Color {
        switch tone {
        case .error: Color(palette.error)
        case .warning: Color(palette.warning)
        case .outcome: Color(palette.secondaryLabel)
        }
    }
}

extension CompanionNoticeLabel {
    /// The notice at `key`, drawn in its key's tone, or nothing.
    @ViewBuilder static func at(_ key: CompanionNotice.Key, in store: CompanionStore, identifier: String? = nil) -> some View {
        if let text = store.notices[key] {
            if let identifier {
                CompanionNoticeLabel(text, tone: key.tone).accessibilityIdentifier(identifier)
            } else {
                CompanionNoticeLabel(text, tone: key.tone)
            }
        }
    }
}

extension View {
    /// The one way a show-once notice is drawn: an alert with its title, its words and OK. OK, or any other dismissal,
    /// takes it down.
    func companionNoticeAlert(_ title: String, _ key: CompanionNotice.Key, store: CompanionStore, when shows: Bool = true) -> some View {
        modifier(CompanionNoticeAlert(title: title, key: key, store: store, shows: shows))
    }
}

private struct CompanionNoticeAlert: ViewModifier {
    let title: String
    let key: CompanionNotice.Key
    let store: CompanionStore
    let shows: Bool

    func body(content: Content) -> some View {
        // Read here, in body, so a notice appearing or going re-evaluates the alert wherever it is attached.
        let text = store.notices[key]
        content.alert(title, isPresented: Binding(get: { shows && text != nil }, set: { if !$0 { store.dismissNotice(key) } })) {
            Button("OK", role: .cancel) { }
        } message: { Text(text ?? "") }
    }
}

/// The one way a notice the person dismisses is drawn: its words, any actions it offers, and Dismiss, on a tinted card.
struct CompanionNoticeCard<Actions: View>: View {
    let text: String
    var tone: CompanionNotice.Tone
    /// What VoiceOver reads for the Dismiss button.
    var dismissLabel: String = "Dismiss"
    /// The identifiers on the card and on its words, where its place has them.
    var identifier: String?
    var textIdentifier: String?
    let dismiss: () -> Void
    @ViewBuilder var actions: Actions
    @Environment(\.companionPalette) private var palette

    var body: some View {
        if let identifier { card.accessibilityIdentifier(identifier) } else { card }
    }

    private var card: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 8) {
                if let textIdentifier {
                    CompanionNoticeLabel(text, tone: tone).accessibilityIdentifier(textIdentifier)
                } else {
                    CompanionNoticeLabel(text, tone: tone)
                }
                actions
            }
            Spacer(minLength: 8)
            Button("Dismiss", systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly)
                .accessibilityLabel(dismissLabel)
        }
        .padding().background(Color(palette.warning).opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
    }
}

extension CompanionNoticeCard where Actions == EmptyView {
    init(_ text: String, tone: CompanionNotice.Tone, dismissLabel: String = "Dismiss", identifier: String? = nil,
         textIdentifier: String? = nil, dismiss: @escaping () -> Void) {
        self.init(text: text, tone: tone, dismissLabel: dismissLabel, identifier: identifier, textIdentifier: textIdentifier,
                  dismiss: dismiss) { EmptyView() }
    }
}
