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
    /// A pushed page keeps its presenting sheet’s selected detent.
    case inherited
    var initial: PresentationDetent { self == .compact ? .medium : .large }
    var detents: Set<PresentationDetent> { self == .compact ? [.medium, .large] : [.large] }
}

struct CompanionSheetConfirmation {
    var title: String
    var enabled = true
    var busy = false
    var busyLabel: String? = nil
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
    func companionSheetChrome(kind: CompanionSheetKind, size: CompanionSheetSize = .large, usesTheme: Bool = true,
                              dismissIdentifier: String = "sheet-dismiss", dismissDisabled: Bool = false,
                              onDismiss: (@MainActor () -> Void)? = nil,
                              confirm: CompanionSheetConfirmation? = nil) -> some View {
        modifier(CompanionSheetChrome(kind: kind, size: size, usesTheme: usesTheme, dismissIdentifier: dismissIdentifier,
                                      dismissDisabled: dismissDisabled, onDismiss: onDismiss, confirm: confirm))
    }
}

private struct CompanionSheetChrome: ViewModifier {
    let kind: CompanionSheetKind
    let size: CompanionSheetSize
    let usesTheme: Bool
    let dismissIdentifier: String
    let dismissDisabled: Bool
    let onDismiss: (@MainActor () -> Void)?
    let confirm: CompanionSheetConfirmation?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.companionPalette) private var palette
    @Environment(\.companionSheetSurface) private var inheritedSurface
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var detent: PresentationDetent

    init(kind: CompanionSheetKind, size: CompanionSheetSize, usesTheme: Bool, dismissIdentifier: String,
         dismissDisabled: Bool, onDismiss: (@MainActor () -> Void)?, confirm: CompanionSheetConfirmation?) {
        self.kind = kind; self.size = size; self.usesTheme = usesTheme; self.dismissIdentifier = dismissIdentifier
        self.dismissDisabled = dismissDisabled; self.onDismiss = onDismiss; self.confirm = confirm
        _detent = State(initialValue: size.initial)
    }

    @ViewBuilder func body(content: Content) -> some View {
        if size == .inherited {
            chrome(content)
        } else {
            chrome(content)
                // Medium is too short for full choices at accessibility text sizes.
                // Keep the normal medium/large presentation and use the system large
                // detent from the first frame when the compact content needs more room.
                .presentationDetents(accessibleCompact ? [.large] : size.detents,
                                     selection: accessibleCompact ? .constant(.large) : $detent)
                .presentationDragIndicator(size == .compact ? .visible : .automatic)
        }
    }

    private var compactSurface: Bool { size == .compact || (size == .inherited && inheritedSurface) }
    private var accessibleCompact: Bool { size == .compact && dynamicTypeSize.isAccessibilitySize }

    @ViewBuilder private func sheetContent(_ content: Content) -> some View {
        if compactSurface { content.scrollContentBackground(.hidden) }
        else { content }
    }

    @ViewBuilder private func appearance<V: View>(_ content: V) -> some View {
        if usesTheme {
            content
                .background(Color(palette.tint).opacity(kind == .system ? 0 : 0.06))
                .tint(Color(palette.tint))
        } else {
            // Terminals keep their own foreground tint and opaque terminal background.
            content
        }
    }

    private func chrome(_ content: Content) -> some View {
        appearance(sheetContent(content))
            // Keep the system grouped ground on large sheets; only compact surfaces reveal material.
            .environment(\.companionSheetSurface, compactSurface)
            .toolbar {
                if kind != .system {
                    ToolbarItem(placement: .cancellationAction) {
                        // A container keeps SwiftUI's sizing instead of the native toolbar's
                        // compact bar-button replacement (which ignores the minimum frame).
                        HStack(spacing: 0) {
                            Button(role: .close, action: close) {
                                Image(systemName: "xmark")
                            }
                            .buttonStyle(.glass)
                            .controlSize(.extraLarge)
                            .buttonSizing(.flexible)
                            // Partial sheets scale their content into an inset card. Leave room
                            // for that system transform while retaining a 44-point rendered target.
                            .frame(minWidth: 48, minHeight: 48)
                            .contentShape(Rectangle())
                            .accessibilityLabel(kind == .editing ? "Cancel" : "Close")
                            .accessibilityIdentifier(dismissIdentifier)
                            .disabled(dismissDisabled)
                        }
                    }
                    .sharedBackgroundVisibility(.hidden)
                    if let confirm {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(role: .confirm, action: confirm.action) {
                                HStack {
                                    if confirm.busy { ProgressView().accessibilityLabel(confirm.busyLabel ?? confirm.title) }
                                    Text(confirm.title)
                                }
                                .companionProminentLabel()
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

extension Binding {
    /// True while the optional has a value. Setting it to false clears the value, as dismissing a dialog does.
    func isPresent<Wrapped>() -> Binding<Bool> where Value == Wrapped? {
        .init(get: { wrappedValue != nil }, set: { if !$0 { wrappedValue = nil } })
    }
}

extension View {
    /// Asks before an agent gets the higher Access in `pending`. `choices` carry the computer's description of each level.
    func companionAccessConfirmation(_ pending: Binding<CompanionPermissionLevel?>, choices: [CompanionAccessChoice]?,
                                     onConfirm: @escaping (CompanionPermissionLevel) -> Void, onCancel: @escaping () -> Void = {}) -> some View {
        confirmationDialog(pending.wrappedValue.map { "Use \($0.label)?" } ?? "", isPresented: pending.isPresent(),
                           titleVisibility: .visible, presenting: pending.wrappedValue) { level in
            Button("Use \(level.label)", role: .destructive) { onConfirm(level) }
            Button("Cancel", role: .cancel, action: onCancel)
        } message: { level in Text(choices?.first { $0.id == level }?.description ?? "") }
    }
}
