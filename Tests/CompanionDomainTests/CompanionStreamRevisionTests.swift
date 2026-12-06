import Foundation
import Testing
@testable import CompanionDomain

struct CompanionStreamRevisionTests {
    @Test func appendWitnessSurvivesCopiesAndResetsOnEveryReplacement() {
        var message = CompanionMessage(id: "id", role: .assistant, text: "é", isStreaming: true)
        let original = message
        message.appendStreamingText("\r")
        message.appendStreamingText("\nnext")
        #expect(message.streamRevision.generation == original.streamRevision.generation)
        #expect(message.streamRevision.revision == 2)
        #expect(message.streamRevision.byteCount == message.text.utf8.count)
        #expect(message.streamRevision.containsCR)
        #expect(original.text == "é")
        #expect(original.streamRevision.revision == 0)
        #expect(!original.streamRevision.containsCR)
        let appended = message.streamRevision
        message.text = "e\u{301}"
        #expect(message.streamRevision.generation != appended.generation)
        #expect(message.streamRevision.byteCount == 3)
        #expect(!message.streamRevision.containsCR)
        #expect(message == CompanionMessage(id: "id", role: .assistant, text: "é", isStreaming: true))
        let replacement = message.streamRevision
        let sameText = message.text
        message.text = sameText
        #expect(message.streamRevision.generation != replacement.generation)
    }

    @Test func realConversationDeltasKeepTheWitnessButUpsertsAndHistoryDoNot() {
        var conversation = CompanionConversation(items: [.message(.init(id: "m", role: .assistant, text: "start"))])
        guard case .message(let initial) = conversation.items[0] else { Issue.record("Missing message"); return }
        conversation.appendTextDelta(messageID: "m", text: " + delta")
        guard case .message(let delta) = conversation.items[0] else { Issue.record("Missing delta"); return }
        #expect(delta.streamRevision.generation == initial.streamRevision.generation)
        #expect(delta.streamRevision.revision == 1)
        #expect(delta.streamRevision.byteCount == delta.text.utf8.count)
        conversation.items = [.message(.init(id: "m", role: .assistant, text: "new history"))]
        guard case .message(let history) = conversation.items[0] else { Issue.record("Missing history"); return }
        #expect(history.streamRevision.generation != delta.streamRevision.generation)
    }
}
