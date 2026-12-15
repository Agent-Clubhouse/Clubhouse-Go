import Foundation
import Observation
import Testing
@testable import CompanionDomain

/// Verifies #1252: `CompanionConversationState.transcriptSnapshot` stays quiet across in-place
/// streaming text updates (while `liveRevision` / `snapshot` still fire immediately) and always
/// fires on structural transitions (append, start/finish streaming, tools, approvals, loads, clears).
@Suite @MainActor struct CompanionStreamStructuralRevisionTests {
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false
        func set() { lock.withLock { fired = true } }
        var value: Bool { lock.withLock { fired } }
    }

    private func track(_ read: @MainActor () -> Void, during mutate: @MainActor () -> Void) -> Bool {
        let flag = Flag()
        withObservationTracking {
            read()
        } onChange: {
            flag.set()
        }
        mutate()
        return flag.value
    }

    @Test func inPlaceStreamingUpdatesNotifyLiveRevisionWithoutWakingTranscriptSnapshot() {
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let target = CompanionTarget(hostID: "h", projectID: "p", agentID: "a")
        let initialTime = Date(timeIntervalSince1970: 1_765_000_000)
        let streaming = CompanionMessage(id: "m-stream", role: .assistant, text: "Hello", timestamp: initialTime, isStreaming: true)
        store.apply(.timeline(target, items: [.message(streaming)], sequence: 10, reset: true, sessionID: "s1"))

        // 1. In-place textDelta on an already-streaming message notifies liveRevision, NOT transcriptSnapshot.
        let deltaWokeTranscript = track({ _ = store.transcriptConversation(for: target) }) {
            store.apply(.textDelta(target, messageID: "m-stream", text: " world", sequence: 11))
        }
        #expect(!deltaWokeTranscript, "In-place streaming delta must not wake transcriptSnapshot")

        let deltaWokeLive = track({ _ = store.liveConversationRevision(for: target) }) {
            store.apply(.textDelta(target, messageID: "m-stream", text: "!", sequence: 12))
        }
        #expect(deltaWokeLive, "In-place streaming delta must wake liveConversationRevision")
        #expect(store.transcriptConversation(for: target).lastMessage(withID: "m-stream")?.text == "Hello world!")

        // 2. Same-lineage streaming append upsert (preserving streamRevision.generation) stays quiet.
        var sameLineageAppend = store.conversation(for: target).lastMessage(withID: "m-stream")!
        sameLineageAppend.appendStreamingText(" More")
        let sameLineageWoke = track({ _ = store.transcriptConversation(for: target) }) {
            store.apply(.upsert(target, .message(sameLineageAppend), sequence: 13))
        }
        #expect(!sameLineageWoke, "Same-lineage text-only streaming append must not wake transcriptSnapshot")

        // 2b. Replacement with a brand-new streamRevision.generation MUST wake transcriptSnapshot,
        // even when id, timestamp, isStreaming, and prefix text match.
        let replacementLineage = CompanionMessage(id: "m-stream", role: .assistant, text: "Hello world! More replaced", timestamp: initialTime, isStreaming: true)
        let replacementWoke = track({ _ = store.transcriptConversation(for: target) }) {
            store.apply(.upsert(target, .message(replacementLineage), sequence: 14))
        }
        #expect(replacementWoke, "New-lineage streaming replacement must wake transcriptSnapshot")

        // 3. Finishing streaming (isStreaming: true -> false) MUST wake transcriptSnapshot.
        let finished = CompanionMessage(id: "m-stream", role: .assistant, text: "Hello world! Final", timestamp: initialTime, isStreaming: false)
        let finishWokeTranscript = track({ _ = store.transcriptConversation(for: target) }) {
            store.apply(.upsert(target, .message(finished), sequence: 15))
        }
        #expect(finishWokeTranscript, "Finishing a streaming message must wake transcriptSnapshot")

        // 4. Appending a brand-new streaming message MUST wake transcriptSnapshot.
        let nextStream = CompanionMessage(id: "m-stream-2", role: .assistant, text: "Second", timestamp: initialTime.addingTimeInterval(5), isStreaming: true)
        let appendWokeTranscript = track({ _ = store.transcriptConversation(for: target) }) {
            store.apply(.upsert(target, .message(nextStream), sequence: 16))
        }
        #expect(appendWokeTranscript, "Appending a new streaming message must wake transcriptSnapshot")

        // 5. Tool upsert MUST wake transcriptSnapshot.
        let tool = CompanionTool(id: "t-1", name: "Bash", summary: "run", output: "ok", state: .running)
        let toolWokeTranscript = track({ _ = store.transcriptConversation(for: target) }) {
            store.apply(.upsert(target, .tool(tool), sequence: 17))
        }
        #expect(toolWokeTranscript, "Tool upsert must wake transcriptSnapshot")

        // 6. Approval upsert MUST wake transcriptSnapshot.
        let approval = CompanionApproval(id: "ap-1", toolName: "Bash", summary: "Run tests", title: "Run tests", detail: nil, resolution: .pending, options: [])
        let approvalWokeTranscript = track({ _ = store.transcriptConversation(for: target) }) {
            store.apply(.upsert(target, .approval(approval), sequence: 18))
        }
        #expect(approvalWokeTranscript, "Approval upsert must wake transcriptSnapshot")
    }

    /// Regression test for #1252 review P1: replacing an in-flight streaming message with changed
    /// non-text fields (images, subagentID, routing/routed parts, delivery, timestamp) while keeping
    /// text/isStreaming unchanged MUST bump `structuralRevision` so transcript rows never stay stale.
    @Test func streamingReplacementWithNonTextChangesAlwaysWakesTranscriptSnapshot() {
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let target = CompanionTarget(hostID: "h", projectID: "p", agentID: "a")
        let t0 = Date(timeIntervalSince1970: 1_765_000_000)
        var seq = 100

        func seedBase() -> CompanionMessage {
            let base = CompanionMessage(id: "m-p1", role: .assistant, text: "Same text", timestamp: t0, isStreaming: true)
            seq += 1
            store.apply(.timeline(target, items: [.message(base)], sequence: seq, reset: true, sessionID: "s-p1"))
            return base
        }

        // 1. Different images with unchanged text, isStreaming, and timestamp.
        do {
            var updated = seedBase()
            updated.images = [.init(id: "img-1", mediaRef: "media-1", name: "chart.png")]
            seq += 1
            let woke = track({ _ = store.transcriptConversation(for: target) }) {
                store.apply(.upsert(target, .message(updated), sequence: seq))
            }
            #expect(woke, "Changing images on a streaming message with identical text must wake transcriptSnapshot")
            #expect(store.transcriptConversation(for: target).lastMessage(withID: "m-p1")?.images.count == 1)
        }

        // 2. Different images even when text ALSO changes.
        do {
            var updated = seedBase()
            updated.text = "Same text + delta"
            updated.images = [.init(id: "img-2", mediaRef: "media-2", name: "chart2.png")]
            seq += 1
            let woke = track({ _ = store.transcriptConversation(for: target) }) {
                store.apply(.upsert(target, .message(updated), sequence: seq))
            }
            #expect(woke, "Changing images alongside streaming text must still wake transcriptSnapshot")
        }

        // 3. Different subagentID with unchanged text, isStreaming, and timestamp.
        do {
            var updated = seedBase()
            updated.subagentID = "helper-subagent"
            seq += 1
            let woke = track({ _ = store.transcriptConversation(for: target) }) {
                store.apply(.upsert(target, .message(updated), sequence: seq))
            }
            #expect(woke, "Changing subagentID on a streaming message must wake transcriptSnapshot")
            #expect(store.transcriptConversation(for: target).lastMessage(withID: "m-p1")?.subagentID == "helper-subagent")
        }

        // 4. Different routed parts with unchanged text, isStreaming, and timestamp.
        do {
            var updated = seedBase()
            updated.routed = [.init(sender: .init(agentID: "peer-1", name: "Peer"), fromClubhouse: false, text: "Routed body")]
            seq += 1
            let woke = track({ _ = store.transcriptConversation(for: target) }) {
                store.apply(.upsert(target, .message(updated), sequence: seq))
            }
            #expect(woke, "Changing routed parts on a streaming message must wake transcriptSnapshot")
            #expect(store.transcriptConversation(for: target).lastMessage(withID: "m-p1")?.routed.count == 1)
        }

        // 5. Different delivery state with unchanged text, isStreaming, and timestamp.
        do {
            var updated = seedBase()
            updated.delivery = .uncertain("Timeout")
            seq += 1
            let woke = track({ _ = store.transcriptConversation(for: target) }) {
                store.apply(.upsert(target, .message(updated), sequence: seq))
            }
            #expect(woke, "Changing delivery on a streaming message must wake transcriptSnapshot")
            #expect(store.transcriptConversation(for: target).lastMessage(withID: "m-p1")?.delivery == .uncertain("Timeout"))
        }

        // 6. Different timestamp with unchanged text and isStreaming.
        do {
            var updated = seedBase()
            updated.timestamp = t0.addingTimeInterval(3)
            seq += 1
            let woke = track({ _ = store.transcriptConversation(for: target) }) {
                store.apply(.upsert(target, .message(updated), sequence: seq))
            }
            #expect(woke, "Changing timestamp on a streaming message must wake transcriptSnapshot")
        }

        // 7. Identical text and non-text fields (duplicate upsert) also stays fail-safe.
        do {
            let updated = seedBase()
            seq += 1
            let woke = track({ _ = store.transcriptConversation(for: target) }) {
                store.apply(.upsert(target, .message(updated), sequence: seq))
            }
            #expect(woke, "Unchanged-text replacement must not assume CompanionStreamingDeltaFeeder will emit a receipt")
        }

        // 8. State-scoped negative control affects only its own CompanionStore/target, never another store.
        do {
            let otherStore = CompanionStore(service: CompanionPreviewService())
            defer {
                store.setStructuralStreamingBypassDisabled(false, for: target)
                otherStore.stop()
            }
            let base = seedBase()
            otherStore.apply(.timeline(target, items: [.message(base)], sequence: 1, reset: true, sessionID: "s-other"))
            store.setStructuralStreamingBypassDisabled(true, for: target)
            let disabledWoke = track({ _ = store.transcriptConversation(for: target) }) {
                store.apply(.textDelta(target, messageID: "m-p1", text: " x", sequence: seq + 1))
            }
            let otherWoke = track({ _ = otherStore.transcriptConversation(for: target) }) {
                otherStore.apply(.textDelta(target, messageID: "m-p1", text: " x", sequence: 2))
            }
            #expect(disabledWoke, "Disabled state must wake transcriptSnapshot on delta")
            #expect(!otherWoke, "Disabling bypass on one conversation state must never affect another store/state")
        }
    }

    /// Fail-safe schema guard: fails if a new stored property is added to `CompanionMessage` without
    /// participating in `CompanionMessage.==` (and therefore `isTextOnlyStreamingUpdate(to:)`).
    @Test func companionMessageSchemaIsExhaustivelyCoveredByTextOnlyStreamingCheck() {
        let sample = CompanionMessage(id: "m", role: .assistant, text: "Hello", isStreaming: true)
        let labels = Set(Mirror(reflecting: sample).children.compactMap(\.label))
        let expected: Set<String> = [
            "id", "role", "subagentID", "text", "streamRevision", "appendingStreamText",
            "timestamp", "isStreaming", "delivery", "clientCommandID", "queueState",
            "source", "isSteered", "routed", "display", "images",
        ]
        #expect(labels == expected,
                "Update CompanionMessage.== and verify isTextOnlyStreamingUpdate(to:) treats any newly added field as structural")
    }

    /// Verifies #1149: untracked mount-seed reads never subscribe to conversation changes, while
    /// `transcriptEntriesConversation` stays quiet across both text deltas and new-lineage text-only
    /// streaming snapshot upserts and wakes on every real structural or non-text row change.
    @Test func untrackedReadsAndEntriesStructureRevisionSeparateStreamingTextFromRowStructure() {
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let target = CompanionTarget(hostID: "h", projectID: "p", agentID: "a")
        let initialTime = Date(timeIntervalSince1970: 1_765_000_000)
        let settled = CompanionMessage(id: "m-settled", role: .assistant, text: "Settled", timestamp: initialTime)
        let streaming = CompanionMessage(id: "m-stream", role: .assistant, text: "Hello", timestamp: initialTime, isStreaming: true)
        store.apply(.timeline(target, items: [.message(settled), .message(streaming)], sequence: 100, reset: true, sessionID: "s-entries"))

        // 1. Untracked mount-seed helpers must never subscribe to deltas, upserts, or timeline resets.
        let untrackedDelta = track({ _ = store.untrackedTimelineRows(for: target) }) {
            store.apply(.textDelta(target, messageID: "m-stream", text: " world", sequence: 101))
        }
        #expect(!untrackedDelta, "untrackedTimelineRows must never observe textDelta")

        let untrackedTimeline = track({ _ = store.untrackedConversation(for: target) }) {
            store.apply(.timeline(target, items: [.message(settled), .message(streaming)], sequence: 102, reset: true, sessionID: "s-entries"))
        }
        #expect(!untrackedTimeline, "untrackedConversation must never observe timeline resets")

        // 2. textDelta and new-lineage text-only streaming upsert both keep entriesStructureRevision quiet.
        let deltaWokeEntries = track({ _ = store.transcriptEntriesConversation(for: target) }) {
            store.apply(.textDelta(target, messageID: "m-stream", text: "!", sequence: 103))
        }
        #expect(!deltaWokeEntries, "In-place textDelta must not wake transcriptEntriesConversation")

        let snapshotReplacement = CompanionMessage(id: "m-stream", role: .assistant, text: "Hello! snapshot", timestamp: initialTime, isStreaming: true)
        let snapshotWokeEntries = track({ _ = store.transcriptEntriesConversation(for: target) }) {
            store.apply(.upsert(target, .message(snapshotReplacement), sequence: 104))
        }
        #expect(!snapshotWokeEntries, "Text-only streaming snapshot upsert must not wake transcriptEntriesConversation")
        #expect(store.transcriptEntriesConversation(for: target).lastMessage(withID: "m-stream")?.text == "Hello! snapshot")

        // 3. Non-text change on the streaming row MUST wake entriesStructureRevision.
        let withImage = CompanionMessage(id: "m-stream", role: .assistant, text: "Hello! snapshot", timestamp: initialTime, isStreaming: true,
                                         images: [.init(id: "img-1", mediaRef: "m1", name: "a.png")])
        let imageWokeEntries = track({ _ = store.transcriptEntriesConversation(for: target) }) {
            store.apply(.upsert(target, .message(withImage), sequence: 105))
        }
        #expect(imageWokeEntries, "Adding images to a streaming message must wake transcriptEntriesConversation")

        // 4. Approval arriving mid-stream, finishing, removing, and reordering MUST wake entriesStructureRevision.
        let approval = CompanionApproval(id: "ap-mid", toolName: "Bash", summary: "Run", title: "Run", detail: nil, resolution: .pending, options: [])
        let approvalWokeEntries = track({ _ = store.transcriptEntriesConversation(for: target) }) {
            store.apply(.upsert(target, .approval(approval), sequence: 106))
        }
        #expect(approvalWokeEntries, "Approval arriving mid-stream must wake transcriptEntriesConversation")

        let finishWokeEntries = track({ _ = store.transcriptEntriesConversation(for: target) }) {
            store.apply(.streamFinished(target, messageID: "m-stream", sequence: 107))
        }
        #expect(finishWokeEntries, "Finishing a streaming row must wake transcriptEntriesConversation")

        let reorderWokeEntries = track({ _ = store.transcriptEntriesConversation(for: target) }) {
            store.apply(.timeline(target, items: [.approval(approval), .message(settled)], sequence: 108, reset: true, sessionID: "s-entries"))
        }
        #expect(reorderWokeEntries, "Reordering or removing rows must wake transcriptEntriesConversation")
    }
}
