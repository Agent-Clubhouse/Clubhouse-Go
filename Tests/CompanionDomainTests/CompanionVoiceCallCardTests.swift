import Foundation
import Testing
import ClubhouseTransport
@testable import CompanionDomain

/// #1033: a voice call's card in the Dispatcher chat. The desktop posts it as a `notice` with code `voice_call_summary`
/// and a `voiceCall` card (Clubhouse src/shared/chat/events.ts, docs/contracts/voice-broker-v1.md §9): first "Summary
/// pending", then the same call's card again with its summary, which replaces the first where it stands.
@Suite @MainActor struct CompanionVoiceCallCardTests {
    /// A notice exactly as the desktop's call log posts it (dispatcher-voice-call-log.ts `defaultPostCard`).
    private func cardEvent(seq: Int64, callID: String = "call-1", state: String, summary: String? = nil,
                           extra: [String: AnnexJSON] = [:]) -> AnnexJSON {
        let title = "Voice call 2026-12-11 09:30 (4 min)"
        var card: [String: AnnexJSON] = ["callId": .string(callID), "page": .string("calls/\(callID).md"),
                                         "title": .string(title), "state": .string(state)]
        if let summary { card["summary"] = .string(summary) }
        for (key, value) in extra { card[key] = value }
        let tail = state == "written" ? summary ?? "" : state == "unavailable" ? "No summary could be written." : "Summary pending."
        return .object(["sessionId": .string("s"), "seq": .integer(seq), "type": .string("notice"), "data": .object([
            "level": .string("info"), "code": .string("voice_call_summary"), "message": .string("\(title): \(tail)"),
            "voiceCall": .object(card)])])
    }
    private func cards(_ projection: CompanionChatProjector) -> [CompanionVoiceCallCard] {
        projection.items.compactMap { if case .voiceCall(let card) = $0 { card } else { nil } }
    }

    @Test func theSummaryReplacesThePendingCardWhereItStands() {
        var projection = CompanionChatProjector()
        projection.apply(cardEvent(seq: 1, state: "pending"))
        projection.apply(.object(["sessionId": .string("s"), "seq": .integer(2), "type": .string("agent_message"),
                                  "data": .object(["messageId": .string("after"), "text": .string("Anything else?")])]))
        #expect(cards(projection).map(\.text) == ["Summary pending."])
        projection.apply(cardEvent(seq: 3, state: "written", summary: "We moved the launch to Friday."))
        #expect(projection.items.count == 2, "One card per call, never a second")
        guard case .voiceCall(let card) = projection.items.first else { Issue.record("The card moved"); return }
        #expect(card.text == "We moved the launch to Friday.")
        #expect(card.title == "Voice call 2026-12-11 09:30 (4 min)")
        #expect(card.isWritten)
        #expect(projection.items.first?.id == "voice-call:call-1")
    }

    @Test func eachCallHasItsOwnCardAndAnUnavailableSummarySaysSo() {
        var projection = CompanionChatProjector()
        projection.apply(cardEvent(seq: 1, callID: "a", state: "pending"))
        projection.apply(cardEvent(seq: 2, callID: "b", state: "pending"))
        projection.apply(cardEvent(seq: 3, callID: "a", state: "unavailable"))
        #expect(cards(projection).map(\.callID) == ["a", "b"])
        #expect(cards(projection).map(\.text) == ["No summary could be written.", "Summary pending."])
        #expect(cards(projection).allSatisfy { !$0.isWritten })
    }

    @Test func replayingTheSameEventsLeavesOneCard() {
        var projection = CompanionChatProjector()
        let events = [cardEvent(seq: 1, state: "pending"), cardEvent(seq: 2, state: "written", summary: "Done.")]
        for event in events + events { projection.apply(event) }
        #expect(cards(projection).count == 1)
        #expect(cards(projection).first?.text == "Done.")
    }

    @Test func unknownFieldsAndStatesAreTolerated() {
        var projection = CompanionChatProjector()
        projection.apply(cardEvent(seq: 1, state: "archived", summary: "Not shown",
                                   extra: ["durationMs": .integer(240_000), "future": .object(["x": .bool(true)])]))
        #expect(cards(projection).map(\.text) == ["Summary pending."], "An unknown state reads as pending, as on the desktop")
        // A written state with no summary text also reads as pending.
        projection.apply(cardEvent(seq: 2, state: "written"))
        #expect(cards(projection).map(\.text) == ["Summary pending."])
    }

    @Test func aNoticeWithoutACardStaysAPlainNotice() {
        var projection = CompanionChatProjector()
        projection.apply(.object(["sessionId": .string("s"), "seq": .integer(1), "type": .string("notice"), "data": .object([
            "level": .string("info"), "code": .string("voice_call_summary"), "message": .string("Voice call: Summary pending.")])]))
        projection.apply(.object(["sessionId": .string("s"), "seq": .integer(2), "type": .string("notice"), "data": .object([
            "level": .string("info"), "code": .string("voice_call_summary"), "message": .string("Empty id"),
            "voiceCall": .object(["callId": .string(""), "title": .string("T"), "state": .string("pending")])])]))
        projection.apply(.object(["sessionId": .string("s"), "seq": .integer(3), "type": .string("notice"), "data": .object([
            "level": .string("info"), "code": .string("fallback"), "message": .string("Fell back")])]))
        #expect(cards(projection).isEmpty)
        #expect(projection.items == [.notice(id: "event-s-1", text: "Voice call: Summary pending."),
                                     .notice(id: "event-s-2", text: "Empty id"), .notice(id: "event-s-3", text: "Fell back")])
    }

    @Test func theCardIsItsOwnTimelineRow() {
        var projection = CompanionChatProjector()
        projection.apply(.object(["sessionId": .string("s"), "seq": .integer(1), "type": .string("tool_call"),
                                  "data": .object(["toolCallId": .string("t"), "status": .string("completed")])]))
        projection.apply(cardEvent(seq: 2, state: "pending"))
        let rows = CompanionTimelineFolding.rows(for: projection.items)
        #expect(rows.contains { if case .item(.voiceCall) = $0 { true } else { false } }, "Never folded into an activity group")
    }
}
