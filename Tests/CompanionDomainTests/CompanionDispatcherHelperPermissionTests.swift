import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

// Dispatcher helper permission prompts (desktop #5685): helper rows in `agentState` with `pendingPermissionEvent`,
// shown only in Needs you and answered with `permission-response`, when the desktop advertises
// `agentState.dispatcherHelpers`.

private func helperRow(_ id: String, requestID: String, title: String, tool: String = "Bash", label: String = "Dispatcher helper",
                       truncated: Bool = false) -> AnnexJSON {
    var rawInput: [String: AnnexJSON] = ["command": .string("npm test")]
    if truncated { rawInput["toolInputTruncated"] = .object(["originalBytes": .integer(2_000_000)]) }
    let event: AnnexJSON = .object([
        "type": .string("permission_request"), "agentId": .string(id), "sessionId": .null, "ts": .integer(1_765_000_000_000),
        "data": .object([
            "requestId": .string(requestID), "title": .string(title), "toolName": .string(tool), "rawInput": .object(rawInput),
            "options": .array([
                .object(["optionId": .string("allow"), "label": .string("Allow"), "kind": .string("allow_once")]),
                .object(["optionId": .string("deny"), "label": .string("Deny"), "kind": .string("reject_once")]),
            ]),
        ]),
    ])
    return .object([
        "agentId": .string(id), "projectId": .string("__dispatcher__"), "kind": .string("durable"), "status": .string("running"),
        "controllerHelper": .bool(true), "agentLabel": .string(label),
        "detailedStatus": .object(["state": .string("needs_permission"), "toolName": .string(tool)]),
        "pendingPermission": .bool(true), "pendingQuestion": .bool(false), "lastActivityAt": .integer(1_765_000_000_000),
        "pendingPermissionEvent": event,
    ])
}

/// The bulk read: the fixture's ordinary agent plus any helper rows.
private func state(_ helpers: [AnnexJSON]) -> AnnexJSON {
    .object(["agents": .array([.object(["agentId": .string("agent"), "status": .string("running"),
                                         "pendingPermission": .bool(false), "pendingQuestion": .bool(false)])] + helpers)])
}

@MainActor private func start(_ value: AnnexJSON, advertisesHelpers: Bool = true) async throws -> LiveServiceHarness {
    try await LiveServiceHarness.start(configure: { transport in
        var feature: [String: AnnexJSON] = ["version": .integer(1)]
        if advertisesHelpers { feature["dispatcherHelpers"] = .object(["version": .integer(1)]) }
        await transport.setFeature("agentState", .object(feature))
        await transport.setRead("agentState", value)
    })
}

@MainActor private func helperItems(_ h: LiveServiceHarness) -> [CompanionDispatcherHelperPermission] {
    h.store.attentionItems().compactMap(\.dispatcherHelperPermission)
}

@MainActor private func agentStateReads(_ h: LiveServiceHarness) async -> Int {
    await h.transport.readRoutes.filter { $0.name == "agentState" }.count
}

@MainActor struct CompanionDispatcherHelperPermissionTests {
    /// #1195, #1196: from the desktop's own row to what the voice approval card names, with no title sent.
    @Test func anUntitledMCPHelperRequestNamesTheHelperAndAReadableToolOnTheVoiceCard() throws {
        let tool = "mcp__clubhouse__message_parent"
        let rows = CompanionDispatcherHelperPermission.list(from: state([
            helperRow("durable_helper_1", requestID: "req-1", title: "", tool: tool, label: ""),
        ]), hostID: "mac")
        let permission = try #require(rows.first)
        #expect(permission.approval.title == nil && permission.approval.toolName == tool)
        #expect(permission.approval.displayTitle == "Clubhouse · message parent")
        #expect(permission.canAllow && permission.allowLabel == "Allow" && permission.denyLabel == "Deny")
        var host = CompanionHost(id: "mac", name: "Studio", endpoint: "", connection: .connected, projects: [])
        host.dispatcherHelperPermissions = rows
        let resolved = CompanionVoiceAttention(hostID: "mac", agentID: "durable_helper_1").resolve(on: host)
        #expect(resolved.helperPermission == permission && resolved.target == nil)
        #expect(resolved.agentName == "Dispatcher helper")
        let titled = CompanionDispatcherHelperPermission.list(from: state([
            helperRow("durable_helper_1", requestID: "req-1", title: "Ask parent", tool: tool),
        ]), hostID: "mac")
        #expect(titled.first?.approval.displayTitle == "Ask parent")
    }

    @Test func decodesAHelperRowWithItsPendingRequestAndKeepsTheLabelAsIs() throws {
        let rows = CompanionDispatcherHelperPermission.list(from: state([
            helperRow("helper-1", requestID: "req-1", title: "Run npm test", label: "Dispatcher helper"),
            helperRow("helper-2", requestID: "req-2", title: "Edit README", tool: "Edit", label: "Scout (helper)"),
        ]), hostID: "mac")
        try #require(rows.count == 2, "The ordinary agent row is not a helper")
        let first = rows[0]
        #expect(first.label == "Dispatcher helper" && rows[1].label == "Scout (helper)")
        #expect(first.agent.name == "Dispatcher helper", "Named exactly as the desktop labels it")
        #expect(first.agentTarget == .init(hostID: "mac", projectID: "__dispatcher__", agentID: "helper-1"))
        #expect(first.requestID == "req-1" && first.approval.title == "Run npm test" && first.approval.toolName == "Bash")
        #expect(first.approval.detail == "$ npm test")
        #expect(first.approval.options.map(\.kind) == [.allowOnce, .rejectOnce])
        #expect(first.approval.requestedAt == Date(timeIntervalSince1970: 1_765_000_000))
        #expect(first.canAllow && first.allowLabel == "Allow" && first.denyLabel == "Deny")
        #expect(rows[1].approval.title == "Edit README" && rows[1].approval.toolName == "Edit")
    }

    @Test func needsYouShowsAndCountsHelperRequestsReadOnTheEventsThatSayTheyChanged() async throws {
        let h = try await start(state([]))
        defer { h.stop() }
        #expect(helperItems(h).isEmpty)
        await h.transport.setRead("agentState", state([helperRow("helper-1", requestID: "req-1", title: "Run npm test", label: "Dispatcher helper")]))
        await h.transport.emit(.message(.init(type: "permission:request", payload: .object(["agentId": .string("helper-1")]))))
        try await h.waitUntil { !helperItems(h).isEmpty }
        let item = try #require(h.store.attentionItems().first { $0.dispatcherHelperPermission != nil })
        #expect(item.agent.name == "Dispatcher helper", "No suffix is added to the desktop's label")
        #expect(item.cardHeadline == "Run npm test" && item.cardToolName == "Bash")
        #expect(h.store.needsYouCount == 1)

        await h.transport.setRead("agentState", state([]))
        await h.transport.emit(.message(.init(type: "permission:response", payload: .object(["agentId": .string("helper-1")]))))
        try await h.waitUntil { helperItems(h).isEmpty }
        #expect(h.store.needsYouCount == 0)
    }

    @Test func helperRowsNeverListAsAgents() async throws {
        let h = try await start(state([helperRow("helper-1", requestID: "req-1", title: "Run npm test")]))
        defer { h.stop() }
        try await h.waitUntil { helperItems(h).count == 1 }
        let permission = try #require(helperItems(h).first)
        #expect(!h.store.allAgents.contains { $0.id.agentID == "helper-1" })
        #expect(!h.store.agentsNeedsYouFirst().contains { $0.id.agentID == "helper-1" })
        #expect(h.store.agent(for: permission.agentTarget) == nil)
        #expect(h.host?.projects.flatMap(\.agents).contains { $0.id.agentID == "helper-1" } == false)
        #expect(h.store.homeAttentionItems().allSatisfy { $0.dispatcherHelperPermission == nil }, "Home lists agents only")
        #expect(h.store.needsYouCount == 1, "The badge still counts it")
        #expect(await h.transport.chatReads.isEmpty, "Helpers have no chat to read")
    }

    @Test func withoutTheCapabilityHelperRowsAreIgnoredEntirely() async throws {
        let h = try await start(state([helperRow("helper-1", requestID: "req-1", title: "Run npm test")]), advertisesHelpers: false)
        defer { h.stop() }
        await h.transport.emit(.message(.init(type: "permission:request", payload: .object(["agentId": .string("helper-1")]))))
        try await h.refreshCatalog()
        #expect(h.host?.dispatcherHelperPermissions.isEmpty == true)
        #expect(helperItems(h).isEmpty)
        #expect(h.store.needsYouCount == 0)
        #expect(await agentStateReads(h) == 0, "Nothing reads helper rows")
        let row = try #require(CompanionDispatcherHelperPermission.list(from: state([helperRow("helper-1", requestID: "req-1", title: "x")]), hostID: h.target.hostID).first)
        #expect(await serviceErrorKind { try await h.service.answerDispatcherHelperPermission(row, allow: false) } == .unavailable)
        #expect(await h.transport.helperPermissionPosts.isEmpty)
    }

    @Test func aTruncatedRequestIsDenyOnly() async throws {
        let h = try await start(state([helperRow("helper-1", requestID: "req-1", title: "Write a big file", truncated: true)]))
        defer { h.stop() }
        try await h.waitUntil { helperItems(h).count == 1 }
        let permission = try #require(helperItems(h).first)
        #expect(!permission.canAllow && permission.approval.isIncomplete)
        await h.store.answer(permission, allow: true)
        #expect(await serviceErrorKind { try await h.service.answerDispatcherHelperPermission(permission, allow: true) } == .rejected)
        #expect(await h.transport.helperPermissionPosts.isEmpty, "Allow is refused before anything is sent")
        await h.store.answer(permission, allow: false)
        #expect(await h.transport.helperPermissionPosts == [.init(agentID: "helper-1", requestID: "req-1", allow: false)])
    }

    @Test func allowAndDenyAnswerTheHelperAndRequestTheyNamed() async throws {
        let h = try await start(state([helperRow("helper-1", requestID: "req-1", title: "Run npm test"),
                                       helperRow("helper-2", requestID: "req-2", title: "Edit README", tool: "Edit")]))
        defer { h.stop() }
        try await h.waitUntil { helperItems(h).count == 2 }
        let permissions = helperItems(h)
        let first = try #require(permissions.first { $0.agentID == "helper-1" })
        let second = try #require(permissions.first { $0.agentID == "helper-2" })
        await h.store.answer(first, allow: true)
        await h.store.answer(second, allow: false)
        #expect(await h.transport.helperPermissionPosts == [.init(agentID: "helper-1", requestID: "req-1", allow: true),
                                                            .init(agentID: "helper-2", requestID: "req-2", allow: false)])
        #expect(h.store.notices[.helperAnswer(slot: first.slot)] == nil && h.store.notices[.helperAnswer(slot: second.slot)] == nil)
    }

    @Test func aRequestTheDesktopNoLongerHasDropsTheCardAndReadsAgain() async throws {
        let h = try await start(state([helperRow("helper-1", requestID: "req-1", title: "Run npm test")]))
        defer { h.stop() }
        try await h.waitUntil { helperItems(h).count == 1 }
        let permission = try #require(helperItems(h).first)
        let reads = await agentStateReads(h)
        await h.transport.setRead("agentState", state([]))
        await h.transport.failNextHelperPermissionPost(.rejected(status: 404, code: "request_not_found"))
        await h.store.answer(permission, allow: false)
        #expect(helperItems(h).isEmpty, "The card drops at once")
        #expect(h.store.notices[.grantRequestGone] != nil)
        try await h.waitUntil { await agentStateReads(h) > reads }
        #expect(helperItems(h).isEmpty)
    }
}
