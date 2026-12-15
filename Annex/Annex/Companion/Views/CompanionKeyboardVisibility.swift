import SwiftUI
import Combine

/// Process keyboard state survives switching chats while the keyboard is already presented.
/// Only chrome that uses visibility reads it; the conversation and transcript do not observe it.
@MainActor @Observable final class CompanionKeyboardVisibility {
    static let shared = CompanionKeyboardVisibility()
    private(set) var isVisible = false
    @ObservationIgnored private var subscriptions: Set<AnyCancellable> = []

    private init() {
        for (name, visible) in [(UIResponder.keyboardWillShowNotification, true),
                                (UIResponder.keyboardWillHideNotification, false)] {
            NotificationCenter.default.publisher(for: name).sink { [weak self] _ in
                // UIKit keyboard notifications arrive on the main thread, before layout animates.
                MainActor.assumeIsolated {
                    guard let self, self.isVisible != visible else { return }
                    self.isVisible = visible
                }
            }.store(in: &subscriptions)
        }
    }
}

/// Keep the prebuilt composer outside the observation boundary for permission-menu placement.
struct CompanionKeyboardMenuEnvironment: ViewModifier {
    let target: CompanionTarget

    func body(content: Content) -> some View {
        let visible = CompanionKeyboardVisibility.shared.isVisible
        #if DEBUG
        let _ = CompanionConversationBuildProbe.recordKeyboardConsumer?(.menus, target, visible)
        #endif
        content.environment(\.companionPermissionMenuKeyboardVisible, visible)
    }
}
