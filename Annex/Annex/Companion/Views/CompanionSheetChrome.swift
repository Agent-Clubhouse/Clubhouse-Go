import SwiftUI

enum CompanionSheetKind: Equatable {
    /// Includes screens whose preferences apply immediately, with no staged draft to cancel.
    case readOnly
    case editing
    /// UIKit owns the share controller's controls and their dismissal semantics.
    case system
}

enum CompanionSheetSize: Equatable {
    case compact, large
    var initial: PresentationDetent { self == .compact ? .medium : .large }
    var detents: Set<PresentationDetent> { self == .compact ? [.medium, .large] : [.large] }
}

struct CompanionSheetConfirmation {
    var title: String
    var enabled = true
    var busy = false
    var identifier = "sheet-confirm"
    var hint = ""
    var commandReturn = false
    var action: @MainActor () -> Void
}

extension EnvironmentValues {
    @Entry var companionSheetSurface = false
}

extension View {
    /// Apply inside the sheet's NavigationStack. Inline confirmations may keep their existing
    /// location (and use `.confirm`); staged forms supply their labelled toolbar confirmation here.
    func companionSheetChrome(kind: CompanionSheetKind, size: CompanionSheetSize = .large,
                              dismissIdentifier: String = "sheet-dismiss", dismissDisabled: Bool = false,
                              onDismiss: (@MainActor () -> Void)? = nil,
                              confirm: CompanionSheetConfirmation? = nil) -> some View {
        modifier(CompanionSheetChrome(kind: kind, size: size, dismissIdentifier: dismissIdentifier,
                                      dismissDisabled: dismissDisabled, onDismiss: onDismiss, confirm: confirm))
    }
}

private struct CompanionSheetChrome: ViewModifier {
    let kind: CompanionSheetKind
    let size: CompanionSheetSize
    let dismissIdentifier: String
    let dismissDisabled: Bool
    let onDismiss: (@MainActor () -> Void)?
    let confirm: CompanionSheetConfirmation?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.companionPalette) private var palette
    @State private var detent: PresentationDetent

    init(kind: CompanionSheetKind, size: CompanionSheetSize, dismissIdentifier: String,
         dismissDisabled: Bool, onDismiss: (@MainActor () -> Void)?, confirm: CompanionSheetConfirmation?) {
        self.kind = kind; self.size = size; self.dismissIdentifier = dismissIdentifier
        self.dismissDisabled = dismissDisabled; self.onDismiss = onDismiss; self.confirm = confirm
        _detent = State(initialValue: size.initial)
    }

    func body(content: Content) -> some View {
        content
            .environment(\.companionSheetSurface, true)
            .scrollContentBackground(.hidden)
            // Preserve the system sheet material. The theme is a translucent wash, never its ground.
            .background(Color(palette.tint).opacity(kind == .system ? 0 : 0.06))
            .tint(Color(palette.tint))
            .presentationDetents(size.detents, selection: $detent)
            .presentationDragIndicator(size == .compact ? .visible : .automatic)
            .toolbar {
                if kind != .system {
                    ToolbarItem(placement: .cancellationAction) {
                        Group {
                            if kind == .editing {
                                Button("Cancel", systemImage: "xmark", role: .cancel, action: close)
                                    .labelStyle(.iconOnly)
                            } else {
                                Button(role: .close, action: close)
                            }
                        }
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                        .accessibilityLabel(kind == .editing ? "Cancel" : "Close")
                        .accessibilityIdentifier(dismissIdentifier)
                        .disabled(dismissDisabled)
                    }
                    if let confirm {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(role: .confirm, action: confirm.action) {
                                HStack {
                                    if confirm.busy { ProgressView() }
                                    Text(confirm.title)
                                }
                                .frame(minWidth: 44, minHeight: 44)
                            }
                            .disabled(!confirm.enabled)
                            .accessibilityIdentifier(confirm.identifier)
                            .accessibilityHint(confirm.hint)
                            .keyboardShortcut(confirm.commandReturn ? KeyboardShortcut(.return, modifiers: .command) : nil)
                        }
                    }
                }
            }
    }

    private func close() {
        if let onDismiss { onDismiss() } else { dismiss() }
    }
}
