import SwiftUI
import Combine

/// Process keyboard state survives switching chats while the keyboard is already presented.
/// Only chrome that uses visibility reads it; the conversation and transcript do not observe it.
@MainActor final class CompanionKeyboardVisibility {
    static let shared = CompanionKeyboardVisibility()
    private(set) var isVisible = false
    private let values: CurrentValueSubject<Bool, Never>
    let changes: AnyPublisher<Bool, Never>
    private var subscriptions: Set<AnyCancellable> = []

    nonisolated deinit {
        // Subscribers can retain SwiftUI state; release their publishers and observer tokens on MainActor.
        Task { @MainActor [values, changes, subscriptions] in
            for subscription in subscriptions { subscription.cancel() }
            withExtendedLifetime((values, changes, subscriptions)) {}
        }
    }

    private init() {
        let values = CurrentValueSubject<Bool, Never>(false)
        self.values = values
        changes = values.eraseToAnyPublisher()
        for (name, visible) in [(UIResponder.keyboardWillShowNotification, true),
                                (UIResponder.keyboardWillHideNotification, false)] {
            NotificationCenter.default.publisher(for: name).sink { [weak self] _ in
                // UIKit keyboard notifications arrive on the main thread, before layout animates.
                MainActor.assumeIsolated {
                    guard let self, self.isVisible != visible else { return }
                    // A bar host can reevaluate a body synchronously from a will-set observer.
                    // Commit first, then deliver the value into each consumer's private SwiftUI State.
                    #if DEBUG
                    if CompanionConversationBuildProbe.traceKeyboardCause { print("KEYBOARD_CAUSE_OWNER_ENTER t=\(ProcessInfo.processInfo.systemUptime) old=\(self.isVisible) next=\(visible)") }
                    #endif
                    self.isVisible = visible
                    #if DEBUG
                    if CompanionConversationBuildProbe.traceKeyboardCause { print("KEYBOARD_CAUSE_OWNER_COMMITTED t=\(ProcessInfo.processInfo.systemUptime) visible=\(self.isVisible)") }
                    #endif
                    self.values.send(visible)
                    #if DEBUG
                    if CompanionConversationBuildProbe.traceKeyboardCause { print("KEYBOARD_CAUSE_OWNER_RETURN t=\(ProcessInfo.processInfo.systemUptime) visible=\(self.isVisible)") }
                    #endif
                }
            }.store(in: &subscriptions)
        }
    }
}

/// Keep the prebuilt composer outside the observation boundary for permission-menu placement.
struct CompanionKeyboardMenuEnvironment<Content: View>: View {
    let target: CompanionTarget
    @ViewBuilder var content: Content
    @State private var visible = CompanionKeyboardVisibility.shared.isVisible

    var body: some View {
        #if DEBUG
        let _ = CompanionConversationBuildProbe.recordKeyboardConsumer?(.menus, target, visible)
        #endif
        content.environment(\.companionPermissionMenuKeyboardVisible, visible)
            .onReceive(CompanionKeyboardVisibility.shared.changes) { _ in
                // Nested notifications can deliver an older payload after the newer signal.
                visible = CompanionKeyboardVisibility.shared.isVisible
            }
    }
}
