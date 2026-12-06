#if DEBUG
import SwiftUI
import ClubhouseTransport

/// Isolated entry points for real pinned-bar views, using the existing sample
/// desktop and store. No socket, additional store owner or command bypass.
struct CompanionPinnedBarsFixture: View {
    let store: CompanionStore
    @State private var ready = false
    static var showsFullReview: Bool { ProcessInfo.processInfo.arguments.contains("--companion-preview-pinned-full-review") }
    static var isEnabled: Bool { showsFullReview }
    static var reference: CompanionEventReference {
        CompanionEventReference(event: .object([
            "agentId": .string(CompanionPreviewService.target.agentID), "sessionId": .string("sample-pinned-bars"),
            "seq": .integer(1), "type": .string("permission_request"),
            "data": .object(["requestId": .string("sample-full-review"), "toolName": .string("Write"),
                             "title": .string("Review the complete sample request")])
        ]))!
    }
    var body: some View {
        Group {
            if ready {
                CompanionFullEventReview(reference: Self.reference, target: CompanionPreviewService.target, store: store)
            } else { ProgressView("Preparing sample desktop…") }
        }
        .companionTheme(CompanionPreviewService.appearanceTheme ?? .clubhouse)
        .preferredColorScheme(ProcessInfo.processInfo.arguments.contains("--companion-preview-dark") ? .dark : .light)
        .task {
            guard !ready else { return }
            store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
            ready = true
        }
    }
}
#endif
