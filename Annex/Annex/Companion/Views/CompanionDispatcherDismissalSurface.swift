import SwiftUI

/// GestureState resets on cancellation as well as completion. Only a committed drag changes navigation.
struct CompanionDispatcherDismissalSurface<Content: View>: View {
    @Binding var progress: CGFloat
    let canDismiss: Bool
    let close: @MainActor () -> Void
    @ViewBuilder var content: () -> Content
    @GestureState private var drag: CompanionDispatcherDismissal? = nil

    var body: some View {
        GeometryReader { geometry in
            content()
                .simultaneousGesture(DragGesture(coordinateSpace: .global)
                    .updating($drag) { value, state, _ in
                        guard canDismiss else { return }
                        state = CompanionDispatcherDismissal.drag(start: value.startLocation, translation: value.translation,
                            predicted: value.predictedEndTranslation, size: geometry.size)
                    }
                    .onEnded { value in
                        guard canDismiss,
                              CompanionDispatcherDismissal.drag(start: value.startLocation, translation: value.translation,
                                predicted: value.predictedEndTranslation, size: geometry.size)?.shouldClose == true else { return }
                        close()
                    })
        }
        .onChange(of: canDismiss) { _, allowed in if !allowed { progress = 0 } }
        .onChange(of: drag) { _, value in progress = value?.progress ?? 0 }
        .accessibilityAction(.escape, close)
    }
}
