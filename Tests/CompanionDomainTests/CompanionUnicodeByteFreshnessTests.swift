import Foundation
import Observation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

// A slash-command name, a model id and an effort go back to the desktop as bytes, and a CLI or provider may read
// NFC "café" and NFD "café" as two names. Swift's `==` reads them as one, so a change from one spelling to the other
// has to get past every equality check between the wire and the composer (#1281).

private let nfc = "caf\u{00E9}", nfd = "cafe\u{0301}"
private func bytes(_ text: String?) -> [UInt8] { Array((text ?? "").utf8) }
/// The same bytes in separate storage, so an equal result isn't from sharing a buffer.
private func copy(_ text: String) -> String { String(decoding: Array(text.utf8), as: UTF8.self) }
private func json(_ text: String) -> AnnexJSON { try! JSONDecoder().decode(AnnexJSON.self, from: Data(text.utf8)) }
private func event(_ type: String, _ seq: Int64, _ data: String) -> AnnexJSON {
    json(#"{"sessionId":"s1","seq":\#(seq),"type":"\#(type)","data":\#(data)}"#)
}

private let open = CompanionTarget(hostID: "host", projectID: "project", agentID: "open")
private let bystander = CompanionTarget(hostID: "host", projectID: "project", agentID: "bystander")

private func agent(_ id: CompanionTarget) -> CompanionAgent {
    var agent = CompanionAgent(id: id, name: "Worker", subtitle: "Idle", status: .idle, capabilities: [.chat, .slashCommands])
    var controls = CompanionChatControls()
    controls.model = "opus"
    controls.models = [.init(id: "opus", label: "Opus")]
    controls.modelSwitch = .live
    agent.chatControls = controls
    return agent
}

private func host(_ agents: [CompanionAgent]) -> CompanionHost {
    var host = CompanionHost(id: "host", name: "Workstation", endpoint: "", connection: .connected,
                             projects: [.init(id: "project", name: "App", agents: agents)], hasLoadedCatalog: true)
    host.canControl = true
    return host
}

/// One identifier an agent carries that is sent back to the desktop: how to write it and how to read it.
private struct Identifier: Sendable, CustomTestStringConvertible {
    var testDescription: String
    var write: @Sendable (inout CompanionAgent, String) -> Void
    var read: @Sendable (CompanionAgent) -> String?
}

private let identifiers: [Identifier] = [
    .init(testDescription: "slash command name", write: { $0.slashCommands = [.init(name: $1, description: "Order a coffee")] },
          read: { $0.slashCommands?.first?.name }),
    .init(testDescription: "agent model", write: { $0.model = $1 }, read: { $0.model }),
    .init(testDescription: "saved model", write: { $0.savedModel = $1 }, read: { $0.savedModel }),
    .init(testDescription: "session model", write: { $0.chatControls?.model = $1 }, read: { $0.chatControls?.model }),
    .init(testDescription: "start model", write: { $0.chatControls?.startModel = $1 }, read: { $0.chatControls?.startModel }),
    .init(testDescription: "listed model", write: { $0.chatControls?.models = [.init(id: $1, label: "Coffee")] },
          read: { $0.chatControls?.models.first?.id }),
    .init(testDescription: "effort", write: { $0.chatControls?.effort = $1 }, read: { $0.chatControls?.effort }),
    .init(testDescription: "listed effort", write: { $0.chatControls?.efforts = ["low", $1] }, read: { $0.chatControls?.efforts.last }),
]

struct CompanionUnicodeByteFreshnessTests {
    @Test func theTwoSpellingsAreEqualToSwiftAndDifferentInBytes() {
        #expect(nfc == nfd && nfc.hashValue == nfd.hashValue)
        #expect(bytes(nfc) != bytes(nfd))
    }

    // MARK: Slash commands

    @Test func aSlashCommandIsEqualOnlyToTheSameNameBytes() {
        let composed = CompanionSlashCommand(name: nfc), decomposed = CompanionSlashCommand(name: nfd)
        let again = CompanionSlashCommand(name: copy(nfd))
        #expect(composed != decomposed && composed.id != decomposed.id)
        #expect(Set([composed, decomposed]).count == 2)
        #expect(again == decomposed && again.hashValue == decomposed.hashValue)
        #expect(again.id == decomposed.id && again.id.hashValue == decomposed.id.hashValue)
        #expect(Set([decomposed, again]).count == 1)
        #expect(bytes(decomposed.name) == bytes(nfd))
    }

    /// A description is only read, never sent, so the two spellings stay one value and stay quiet.
    @Test func textThatIsOnlyShownKeepsSwiftsEquality() {
        let cmdNFC = CompanionSlashCommand(name: "brew", description: nfc)
        let cmdNFD = CompanionSlashCommand(name: "brew", description: nfd)
        #expect(cmdNFC == cmdNFD && cmdNFC.hashValue == cmdNFD.hashValue)
        #expect(Set([cmdNFC, cmdNFD]).count == 1)
        let modelNFC = CompanionChatModel(id: "brew", label: nfc)
        let modelNFD = CompanionChatModel(id: "brew", label: nfd)
        #expect(modelNFC == modelNFD && modelNFC.hashValue == modelNFD.hashValue)
        #expect(Set([modelNFC, modelNFD]).count == 1)
    }

    @Test func slashTokenAndBridgedIdentifierHashingMatchExactBytes() {
        let tokenNFC = CompanionSlashToken(start: 0, end: 5, query: nfc)
        let tokenNFD = CompanionSlashToken(start: 0, end: 5, query: nfd)
        let tokenCopy = CompanionSlashToken(start: 0, end: 5, query: copy(nfd))
        #expect(tokenNFC != tokenNFD && tokenNFD == tokenCopy)

        let bridgedNFD = NSString(string: nfd) as String
        let nativeID = CompanionExactIdentifier(nfd)
        let bridgedID = CompanionExactIdentifier(bridgedNFD)
        #expect(nativeID == bridgedID && nativeID.hashValue == bridgedID.hashValue)
        #expect(Set([nativeID, bridgedID, CompanionExactIdentifier(nfc)]).count == 2)
    }

    @Test func aListKeepsNamesThatDifferInBytesAndDropsARepeat() {
        let list = CompanionSlashCommand.list(json(#"[{"name":"\#(nfc)"},{"name":"\#(nfd)"},{"name":"\#(nfd)","description":"again"},{"name":"brew"}]"#))
        #expect(list.map { bytes($0.name) } == [bytes(nfc), bytes(nfd), bytes("brew")])
        #expect(Set(list.map(\.id)).count == 3, "Each row needs its own identity")
    }

    @Test func pickingInsertsTheCommandsOwnBytesHoweverTheWordWasTyped() throws {
        let commands = [CompanionSlashCommand(name: nfd)]
        for typed in ["/caf", "/\(nfc)", "/\(nfd)"] {
            let token = try #require(CompanionSlashMenu.token(in: typed, caret: typed.count))
            let match = try #require(CompanionSlashMenu.matches(commands, text: typed, token: token).first)
            let picked = CompanionSlashMenu.pick(match, text: typed, token: token)
            #expect(bytes(picked.text) == bytes("/\(nfd) "), "Typed as \(bytes(typed))")
            #expect(picked.caret == picked.text.count)
        }
    }

    /// Return sends a name already typed in full. Typed in the other spelling it isn't the command's name yet, so
    /// Return picks first and the command's bytes are what's sent.
    @Test func returnPicksANameTypedInTheOtherSpelling() throws {
        let command = CompanionSlashCommand(name: nfd)
        let other = try #require(CompanionSlashMenu.token(in: "/\(nfc)", caret: 5))
        let same = try #require(CompanionSlashMenu.token(in: "/\(nfd)", caret: 5))
        #expect(CompanionSlashMenu.returnPicks(other, highlighted: command))
        #expect(!CompanionSlashMenu.returnPicks(same, highlighted: command))
    }

    // MARK: Models and efforts

    @Test func chatControlsAreEqualOnlyWithTheSameIdentifierBytes() {
        let edits: [(String, (inout CompanionChatControls, String) -> Void)] = [
            ("model", { $0.model = $1 }), ("startModel", { $0.startModel = $1 }), ("effort", { $0.effort = $1 }),
            ("efforts", { $0.efforts = ["low", $1] }), ("models", { $0.models = [.init(id: $1, label: "Coffee")] }),
        ]
        for (name, edit) in edits {
            var composed = CompanionChatControls(), decomposed = composed, again = composed
            edit(&composed, nfc); edit(&decomposed, nfd); edit(&again, copy(nfd))
            #expect(composed != decomposed, "\(name)")
            #expect(again == decomposed, "\(name)")
        }
        let modelNFC = CompanionChatModel(id: nfc, label: "Coffee")
        let modelNFD = CompanionChatModel(id: nfd, label: "Coffee")
        let modelCopy = CompanionChatModel(id: copy(nfd), label: "Coffee")
        #expect(modelNFC != modelNFD && modelNFD == modelCopy && modelNFD.hashValue == modelCopy.hashValue)
        #expect(Set([modelNFC, modelNFD, modelCopy]).count == 2)

        var controls = CompanionChatControls(model: nfd, effort: nfd, models: [modelNFD], efforts: [nfd])
        #expect(controls.modelLabel == "Coffee")
        #expect(controls.keptEffort == .set(nfd))
        controls.model = nfc
        controls.effort = nfc
        #expect(bytes(controls.modelLabel) == bytes(nfc))
        #expect(controls.keptEffort == nil)
    }

    @Test(arguments: identifiers)
    fileprivate func anAgentIsEqualOnlyWithTheSameIdentifierBytes(_ identifier: Identifier) {
        var composed = agent(open), decomposed = composed, again = composed
        identifier.write(&composed, nfc); identifier.write(&decomposed, nfd); identifier.write(&again, copy(nfd))
        #expect(composed != decomposed)
        #expect(again == decomposed)
        #expect(bytes(identifier.read(decomposed)) == bytes(nfd))
    }

    // MARK: Wire

    @Test func theProjectorKeepsTheBytesTheDesktopSent() {
        var projection = CompanionChatProjector()
        projection.apply(event("session_started", 1, #"{"model":"\#(nfc)","capabilities":{"slashCommands":true}}"#))
        projection.apply(event("commands_available", 2, #"{"commands":[{"name":"\#(nfc)"}]}"#))
        #expect(bytes(projection.slashCommands.first?.name) == bytes(nfc))
        #expect(bytes(projection.controls.model) == bytes(nfc) && bytes(projection.controls.startModel) == bytes(nfc))

        projection.apply(event("commands_available", 3, #"{"commands":[{"name":"\#(nfd)"}]}"#))
        projection.apply(event("model_changed", 4, #"{"modelId":"\#(nfd)","effort":"\#(nfd)"}"#))
        projection.apply(event("session_info", 5, #"{"models":[{"id":"\#(nfd)"}],"efforts":["\#(nfd)"]}"#))
        #expect(bytes(projection.slashCommands.first?.name) == bytes(nfd))
        #expect(bytes(projection.model) == bytes(nfd) && bytes(projection.controls.model) == bytes(nfd))
        #expect(bytes(projection.controls.effort) == bytes(nfd) && bytes(projection.controls.efforts.first) == bytes(nfd))
        #expect(bytes(projection.controls.models.first?.id) == bytes(nfd))
    }
}

/// How many times `read`'s observers are told of a change while `body` runs.
@MainActor private func notifications<T>(of read: () -> T, during body: () -> Void) -> Int {
    nonisolated(unsafe) var fired = 0
    withObservationTracking { _ = read() } onChange: { fired += 1 }
    body()
    return fired
}

@Suite @MainActor struct CompanionUnicodeByteObservationTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    @Test(arguments: identifiers)
    fileprivate func agentStateTellsObserversOfNewBytesAndStaysQuietForTheSame(_ identifier: Identifier) {
        var current = agent(open)
        identifier.write(&current, nfc)
        let state = CompanionAgentState(target: open, host: host([current]), now: now)
        func update(_ spelling: String) -> Int {
            identifier.write(&current, spelling)
            return notifications(of: { state.agent }) { state.update(target: open, host: host([current]), now: now) }
        }
        #expect(update(copy(nfc)) == 0, "The same NFC bytes")
        #expect(bytes(state.agent.flatMap(identifier.read)) == bytes(nfc))
        #expect(update(nfd) == 1, "NFC to NFD")
        #expect(bytes(state.agent.flatMap(identifier.read)) == bytes(nfd))
        #expect(update(copy(nfd)) == 0, "The same NFD bytes")
        #expect(update(nfc) == 1, "NFD back to NFC")
        #expect(bytes(state.agent.flatMap(identifier.read)) == bytes(nfc))
    }

    @Test(arguments: identifiers)
    fileprivate func theStoreTellsOnlyTheChangedAgentsObservers(_ identifier: Identifier) {
        let store = CompanionStore(service: CompanionPreviewService())
        var current = agent(open), other = agent(bystander)
        identifier.write(&current, nfc); identifier.write(&other, nfc)
        var snapshot = host([current, other])
        store.apply(.hosts([snapshot]))
        #expect(bytes(store.agent(for: open).flatMap(identifier.read)) == bytes(nfc))

        func apply(_ spelling: String) -> (open: Int, bystander: Int) {
            identifier.write(&current, spelling)
            snapshot.projects[0].agents = [current, other]
            // A revision the open chat never reads, so each snapshot is a real change to the store's hosts.
            snapshot.projectStateRevision = UUID()
            var bystanderFired = 0
            let openFired = notifications(of: { store.agent(for: open) }) {
                bystanderFired = notifications(of: { store.agent(for: bystander) }) { store.apply(.hosts([snapshot])) }
            }
            return (openFired, bystanderFired)
        }
        #expect(apply(copy(nfc)) == (0, 0), "The same NFC bytes")
        #expect(apply(nfd) == (1, 0), "NFC to NFD")
        #expect(bytes(store.agent(for: open).flatMap(identifier.read)) == bytes(nfd))
        #expect(bytes(store.agent(for: bystander).flatMap(identifier.read)) == bytes(nfc))
        #expect(apply(copy(nfd)) == (0, 0), "The same NFD bytes")
    }
}

/// The desktop's own events through the live service to the store, and back out as commands.
@Suite @MainActor struct CompanionUnicodeByteLiveTests {
    private func start() async throws -> LiveServiceHarness {
        let harness = try await LiveServiceHarness.start { transport in
            await transport.setCapability("chatControls", .object(["version": .integer(1)]))
            await transport.addCommands(["chat.setModel"])
            await transport.setAgents(.array([.object([
                "id": .string("agent"), "name": .string("Agent"), "status": .string("running"), "executionMode": .string("chat")
            ])]))
        }
        try await harness.loadSession(LiveServiceHarness.chatSnapshot(fields: [
            "capabilities": .object(["chat": .bool(true), "slashCommands": .bool(true), "modelSwitch": .string("live")]),
            "slashCommands": .array([.object(["name": .string(nfc)])]),
            "chatControls": .object([
                "model": .string("opus"), "startModel": .string("opus"), "modelSwitch": .string("live"),
                "models": .array([.object(["id": .string("opus"), "label": .string("Opus")]), .object(["id": .string(nfc), "label": .string("Coffee")])])
            ])
        ]))
        await harness.store.load(harness.target, force: true)
        try await harness.waitUntil { harness.store.agent(for: harness.target)?.slashCommands != nil }
        return harness
    }

    private func emit(_ type: String, _ sequence: Int64, _ data: [String: AnnexJSON], to harness: LiveServiceHarness) async {
        await harness.transport.emit(.message(.init(type: "chat:event", payload: .object([
            "agentId": .string("agent"), "event": LiveServiceHarness.chatEvent("s1", sequence: sequence, type: type, data: data)
        ]))))
    }

    @Test func aRespelledCommandReachesTheMenuAndTheSentMessage() async throws {
        let harness = try await start()
        defer { harness.stop() }
        let store = harness.store, target = harness.target
        #expect(bytes(store.agent(for: target)?.slashCommands?.first?.name) == bytes(nfc))

        await emit("commands_available", 2, ["commands": .array([.object(["name": .string(nfd)])])], to: harness)
        try await harness.waitUntil { bytes(store.agent(for: target)?.slashCommands?.first?.name) == bytes(nfd) }

        // As the composer does: the menu's match for the typed word, picked into the draft, then sent.
        let commands = try #require(store.agent(for: target)?.slashCommands)
        let token = try #require(CompanionSlashMenu.token(in: "/caf", caret: 4))
        let match = try #require(CompanionSlashMenu.matches(commands, text: "/caf", token: token).first)
        store.drafts[target] = CompanionSlashMenu.pick(match, text: "/caf", token: token).text
        await store.sendDraft(to: target)

        let sent = try #require(await harness.transport.executed.last)
        guard case .send(_, _, let text, _, _) = sent.kind else { Issue.record("Sent \(sent.type)"); return }
        #expect(bytes(text) == bytes("/\(nfd)"))
        let encoded = try sent.encoded()
        #expect(encoded.range(of: Data(nfd.utf8)) != nil && encoded.range(of: Data(nfc.utf8)) == nil)
    }

    @Test func aRespelledModelReachesTheMenuAndTheSentCommand() async throws {
        let harness = try await start()
        defer { harness.stop() }
        let store = harness.store, target = harness.target
        #expect(bytes(store.agent(for: target)?.chatControls?.models.last?.id) == bytes(nfc))

        await emit("session_info", 2, ["models": .array([
            .object(["id": .string("opus"), "label": .string("Opus")]), .object(["id": .string(nfd), "label": .string("Coffee")])
        ])], to: harness)
        try await harness.waitUntil { bytes(store.agent(for: target)?.chatControls?.models.last?.id) == bytes(nfd) }

        // As the model menu does: the listed model's own id.
        let listed = try #require(store.agent(for: target)?.chatControls?.models.last)
        await store.setModel(listed.id, effort: nil, target: target)
        let sent = try #require(await harness.transport.executed.last)
        guard case .setModel(_, _, let model, _) = sent.kind else { Issue.record("Sent \(sent.type)"); return }
        #expect(bytes(model) == bytes(nfd))
        let encoded = try sent.encoded()
        #expect(encoded.range(of: Data(nfd.utf8)) != nil && encoded.range(of: Data(nfc.utf8)) == nil)

        // The session's own model, respelled both ways.
        await emit("model_changed", 3, ["modelId": .string(nfd), "effort": .string(nfd)], to: harness)
        try await harness.waitUntil { bytes(store.agent(for: target)?.chatControls?.model) == bytes(nfd) }
        #expect(bytes(store.agent(for: target)?.model) == bytes(nfd))
        #expect(bytes(store.agent(for: target)?.chatControls?.effort) == bytes(nfd))
        await emit("model_changed", 4, ["modelId": .string(nfc), "effort": .string(nfc)], to: harness)
        try await harness.waitUntil { bytes(store.agent(for: target)?.chatControls?.model) == bytes(nfc) }
        #expect(bytes(store.agent(for: target)?.model) == bytes(nfc))
        #expect(bytes(store.agent(for: target)?.chatControls?.effort) == bytes(nfc))
    }
}
