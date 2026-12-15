import SwiftUI
import Combine

/// Viewport measurements update only the end spacer and Latest control, not transcript projection.
@MainActor final class CompanionTranscriptLayoutState {
    struct Value: Equatable {
        var limit: CGFloat?
        var atLatest: Bool
    }
    private(set) var value: Value
    private let values: CurrentValueSubject<Value, Never>
    let changes: AnyPublisher<Value, Never>

    nonisolated deinit {
        // A subscriber can retain SwiftUI state. Avoid isolated deinit on iOS 26.0, but keep final release on MainActor.
        Task { @MainActor [values, changes] in
            withExtendedLifetime((values, changes)) {}
        }
    }

    init(atLatest: Bool) {
        let value = Value(limit: nil, atLatest: atLatest)
        self.value = value
        let values = CurrentValueSubject<Value, Never>(value)
        self.values = values
        changes = values.eraseToAnyPublisher()
    }

    var limit: CGFloat? {
        get { value.limit }
        set { var next = value; next.limit = newValue; publish(next) }
    }
    var atLatest: Bool { value.atLatest }
    func recordAtLatest(_ atLatest: Bool) {
        var next = value; next.atLatest = atLatest; publish(next)
    }
    private func publish(_ next: Value) {
        guard value != next else { return }
        // Layout can reenter a body during notification. Consumers must read the committed sample.
        #if DEBUG
        if CompanionConversationBuildProbe.traceKeyboardCause { print("KEYBOARD_CAUSE_LAYOUT t=\(ProcessInfo.processInfo.systemUptime) identity=\(ObjectIdentifier(self)) old=\(value) next=\(next)") }
        #endif
        value = next
        values.send(next)
    }
}

struct CompanionTranscriptLayoutReader<Content: View>: View {
    let layout: CompanionTranscriptLayoutState
    @ViewBuilder let content: (CompanionTranscriptLayoutState.Value) -> Content
    @State private var value: CompanionTranscriptLayoutState.Value

    init(layout: CompanionTranscriptLayoutState,
         @ViewBuilder content: @escaping (CompanionTranscriptLayoutState.Value) -> Content) {
        self.layout = layout
        self.content = content
        _value = State(initialValue: layout.value)
    }

    var body: some View {
        content(value).onReceive(layout.changes) { _ in
            // A reader can publish again during delivery. Always pull the latest committed value.
            value = layout.value
        }
    }
}
