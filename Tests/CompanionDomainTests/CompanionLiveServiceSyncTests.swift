import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// Connection state, catalog events and reads through `CompanionLiveService` against a scripted desktop.
@Suite @MainActor struct CompanionLiveServiceSyncTests {
    private typealias Harness = LiveServiceHarness

    @MainActor private final class Calls { var hosts: [String] = []; var routes: [AnnexCapabilities.Routes] = [] }

    // MARK: Connection

    @Test func aConnectRefusedOnRegisterOrReconnectMarksTheHostFailed() async throws {
        let harness = try await Harness.start(waitForConnection: false) { await $0.failNextConnect(.unauthorized) }
        defer { harness.stop() }
        try await harness.waitUntil { harness.host?.connection == .failed("Pair this computer again to restore access.") }

        await harness.service.reconnect(hostID: Harness.hostID)
        try await harness.waitUntil { harness.host?.connection == .connected }
        await harness.transport.failNextConnect(.forbidden)
        await harness.service.reconnect(hostID: Harness.hostID)
        try await harness.waitUntil { harness.host?.connection == .failed("This computer has not granted mobile control. Pair again using the secure invitation.") }
        #expect(await harness.transport.connectCount == 3)
    }

    @Test func reconnectingAndFailedTransportStatesAreShownAndReportedUnreachable() async throws {
        let calls = Calls()
        let harness = try await Harness.start(configure: { transport in
            await transport.setCapability("routes", .object(["hosts": .array([.string("10.0.0.2")]), "port": .integer(8443)]))
        }, prepare: { service in
            service.onUnreachable = { calls.hosts.append($0) }
            service.onRoutes = { _, routes in calls.routes.append(routes) }
        })
        defer { harness.stop() }
        #expect(calls.routes.first == .init(hosts: ["10.0.0.2"], port: 8443))

        await harness.transport.emit(.connection(.reconnecting(attempt: 1, delaySeconds: 0.5)))
        try await harness.waitUntil { harness.host?.connection == .reconnecting }
        await harness.transport.emit(.connection(.failed(.disconnected)))
        try await harness.waitUntil { harness.host?.connection == .failed("The computer is offline. Reconnect to continue.") }
        #expect(calls.hosts == [Harness.hostID, Harness.hostID])

        // An ordinary disconnect is not a reason to look for the desktop elsewhere.
        await harness.transport.emit(.connection(.suspended))
        try await harness.waitUntil { harness.host?.connection == .offline }
        #expect(calls.hosts.count == 2)
    }

    @Test(arguments: [AnnexTransportError?]([nil, .unauthorized, .identityMismatch]))
    func anEndedEventStreamFailsTheHostUntilReconnected(error: AnnexTransportError?) async throws {
        let harness = try await Harness.start()
        defer { harness.stop() }
        await harness.transport.finishEvents(throwing: error)
        let expected = error.map(CompanionLiveService.readableError) ?? "The computer is offline. Reconnect to continue."
        try await harness.waitUntil { harness.host?.connection == .failed(expected) }
        await harness.service.reconnect(hostID: Harness.hostID)
        try await harness.waitUntil { harness.host?.connection == .connected }
        #expect(await harness.transport.subscriptionCount == 2)
    }

    @Test func oversizedResponseExplainsTheHostIssueWithoutRediscoveryAndAllowsRetry() async throws {
        let calls = Calls()
        let harness = try await Harness.start(prepare: { service in
            service.onUnreachable = { calls.hosts.append($0) }
        })
        defer { harness.stop() }
        await harness.transport.emit(.connection(.retrying(attempt: 1, delaySeconds: 30, error: .responseTooLarge)))
        let message = "The computer sent more data than your device can accept. We'll try again shortly."
        try await harness.waitUntil { harness.host?.connection == .failed(message) }
        #expect(harness.host?.connection.detail == message, "The existing host row shows this detail beside Retry")
        #expect(calls.hosts.isEmpty, "Rediscovery must not bypass the size retry delay for a reachable host")
        await harness.service.reconnect(hostID: Harness.hostID)
        try await harness.waitUntil { harness.host?.connection == .connected }
        #expect(await harness.transport.connectCount == 2)
    }

    @Test func aDesktopThatIsTooOldAsksForAnUpdateWithoutRediscovery() async throws {
        let calls = Calls()
        let harness = try await Harness.start(prepare: { service in service.onUnreachable = { calls.hosts.append($0) } })
        defer { harness.stop() }
        await harness.transport.emit(.connection(.retrying(attempt: 1, delaySeconds: 30, error: .desktopTooOld)))
        try await harness.waitUntil { harness.host?.connection == .desktopTooOld }
        #expect(harness.host?.connection.label == "Needs update")
        #expect(calls.hosts.isEmpty)
        await harness.service.reconnect(hostID: Harness.hostID)
        try await harness.waitUntil { harness.host?.connection == .connected }
    }

    @Test func aFailedCatalogReadKeepsALoadedHostConnected() async throws {
        let harness = try await Harness.start()
        defer { harness.stop() }
        await harness.transport.failProjects(.rejected(status: 500, code: nil))
        await harness.transport.emit(.resyncRequired(.serverRestart))
        try await harness.waitUntil { harness.host?.connection == .connected && harness.host?.catalogRefreshFailed == true }
        await harness.transport.failProjects(nil)
        try await harness.refreshCatalog()
        #expect(harness.host?.catalogRefreshFailed == false)
    }

    @Test func resumeReconnectsHostsNotAlreadyMovedToABetterRoute() async throws {
        let harness = try await Harness.start()
        defer { harness.stop() }
        await harness.service.suspend()
        try await harness.waitUntil { harness.host?.connection == .offline }

        // The resume hook already reconnected this host on another route: it is left alone.
        harness.service.prepareResume = { [Harness.hostID] }
        await harness.service.resume()
        #expect(await harness.transport.subscriptionCount == 1)
        #expect(harness.host?.connection == .offline)

        harness.service.prepareResume = nil
        await harness.service.suspend()
        await harness.service.resume()
        try await harness.waitUntil { harness.host?.connection == .connected }
        #expect(await harness.transport.subscriptionCount == 2)
    }

    // MARK: Catalog events

    @Test func catalogSavedModelRemainsSeparateFromTheLiveProjectionAndInvalidatesOnlyOnSettingsChanges() async throws {
        let harness = try await Harness.start { transport in
            await transport.setAgents(.array([.object([
                "id": .string("agent"), "name": .string("Agent"), "status": .string("idle"),
                "model": .string("sonnet"),
            ])]))
        }
        defer { harness.stop() }
        try await harness.loadSession(Harness.chatSnapshot(events: [
            Harness.chatEvent("s1", sequence: 2, type: "session_started", data: ["model": .string("opus")]),
        ]))
        try await harness.waitUntil { harness.store.agent(for: harness.target)?.model == "opus" }
        #expect(harness.store.agent(for: harness.target)?.savedModel == "sonnet")
        let previousRevision = harness.store.settingsRevisions[harness.target]
        func catalog(_ savedModel: String, status: String) -> [String: AnnexJSON] {
            ["agents": .object(["project": .array([.object([
                "id": .string("agent"), "name": .string("Agent \(status)"), "status": .string(status),
                "model": .string(savedModel),
            ])])])]
        }
        await harness.transport.emit(harness.snapshotEvent(catalog("sonnet", status: "working")))
        try await harness.waitUntil { harness.store.agent(for: harness.target)?.name == "Agent working" }
        #expect(harness.store.settingsRevisions[harness.target] == previousRevision, "Routine status updates must not refetch settings")
        await harness.transport.emit(harness.snapshotEvent(catalog("opus", status: "idle")))
        try await harness.waitUntil { harness.store.agent(for: harness.target)?.savedModel == "opus" }
        #expect(harness.store.settingsRevisions[harness.target] != previousRevision)
        #expect(harness.store.agent(for: harness.target)?.model == "opus", "The live model projection must remain authoritative")
    }

    @Test func themeChangesApplyFromTheSnapshotAndLater() async throws {
        let harness = try await Harness.start()
        defer { harness.stop() }
        #expect(harness.host?.theme == nil)
        let colors: AnnexJSON = .object(["base": .string("#101010"), "text": .string("#fafafa"), "accent": .string("#7c3aed"),
                                         "terminalColors": .object(["background": .string("#000000")])])
        await harness.transport.emit(.message(.init(type: "theme:changed", payload: colors)))
        try await harness.waitUntil { harness.host?.theme != nil }
        #expect(harness.host?.theme == CompanionLiveService.theme(from: colors, terminal: colors["terminalColors"]))

        // A payload that isn't a color set leaves the theme as it was.
        await harness.transport.emit(.message(.init(type: "theme:changed", payload: .string("dark"))))
        await harness.transport.emit(.message(.init(type: "theme:changed", payload: nil)))
        await harness.transport.emit(.connection(.connecting))
        try await harness.waitUntil { harness.host?.connection == .connecting }
        #expect(harness.host?.theme == CompanionLiveService.theme(from: colors, terminal: colors["terminalColors"]))
    }

    @Test(arguments: [true, false])
    func snapshotRemovalClearsIdentityAndQuickCachesAcrossCatalogRefresh(includesEmptyIconMaps: Bool) async throws {
        let harness = try await Harness.start()
        defer { harness.stop() }
        let sender = CompanionRoutedMessagePart.Sender(agentID: "agent", name: "Agent")
        await harness.transport.emit(harness.snapshotEvent([
            "agents": .object(["project": .array([.object(["id": .string("agent"), "name": .string("Custom"),
                "emoji": .string("🧭"), "icon": .string("agent.png")])])]),
            "quickAgents": .object(["project": .array([.object(["id": .string("q"), "name": .string("flash-fox"), "kind": .string("quick")])])]),
            "iconRefs": .object(["agents": .object(["agent": .object(["version": .string("invalid")])])])
        ]))
        try await harness.waitUntil { harness.host?.allAgents.count == 2 }
        let before = CompanionSenderResolver(agents: harness.host!.allAgents)
        #expect(before.avatarIdentity(for: sender)?.face == .emoji("🧭"))
        #expect(before.avatarIdentity(for: .init(agentID: "q", name: "flash-fox"))?.face == .quick)
        var removal: [String: AnnexJSON] = [
            "agents": .object(["project": .array([.object(["id": .string("agent"), "name": .string("Updated"), "emoji": .null, "icon": .null])])]),
            "quickAgents": .object([:])
        ]
        if includesEmptyIconMaps { removal["iconRefs"] = .object(["agents": .object([:]), "projects": .object([:])]) }
        await harness.transport.emit(harness.snapshotEvent(removal))
        try await harness.waitUntil { harness.host?.allAgents.first?.name == "Updated" }
        let after = CompanionSenderResolver(agents: harness.host!.allAgents)
        #expect(before != after)
        #expect(after.avatarIdentity(for: sender)?.face == .initials("U"))
        #expect(after.resolve(.init(agentID: "q", name: "flash-fox")) == nil)
        #expect(harness.host?.allAgents.first?.icon == nil && harness.host?.allAgents.first?.emoji == nil)
        try await harness.refreshCatalog()
        let refreshed = CompanionSenderResolver(agents: harness.host!.allAgents)
        #expect(refreshed.avatarIdentity(for: sender)?.face == .initials("A"))
        #expect(refreshed.resolve(.init(agentID: "q", name: "flash-fox")) == nil)
        #expect(harness.host?.allAgents.first?.icon == nil && harness.host?.allAgents.first?.emoji == nil)
    }

    @Test func iconsFromTheSnapshotSurviveCatalogRefreshes() async throws {
        let harness = try await Harness.start()
        defer { harness.stop() }
        let image = try CompanionIconRefsTests.fixture("icon-images.json")["images"].arrayValue[0]
        let metadata = try #require(CompanionIconMetadata(image))
        let version = try #require(image["version"]?.string)
        let projectIcon = CompanionIconReference(host: Harness.hostID, kind: .project, id: "project", version: version, metadata: metadata)
        let agentIcon = CompanionIconReference(host: Harness.hostID, kind: .agent, id: "agent", version: version, metadata: metadata)
        await harness.transport.emit(harness.snapshotEvent([
            "iconRefs": .object(["projects": .object(["project": image]), "agents": .object(["agent": image])])
        ]))
        try await harness.waitUntil { harness.host?.projects.first?.icon != nil }
        #expect(harness.host?.projects.first?.icon == projectIcon)
        #expect(harness.host?.projects.first?.agents.first?.icon == agentIcon)

        // The REST catalog has no icons; the snapshot's are kept.
        try await harness.refreshCatalog()
        #expect(harness.host?.projects.first?.icon == projectIcon)
        #expect(harness.host?.projects.first?.agents.first?.icon == agentIcon)
    }

    @Test func providersComeFromTheSnapshotsOrchestrators() async throws {
        let harness = try await Harness.start()
        defer { harness.stop() }
        await harness.transport.emit(harness.snapshotEvent(["orchestrators": .object([
            "zed": .object(["displayName": .string("Zed CLI")]),
            "alpha": .object(["shortName": .string("Alpha")]),
            "codex": .object([:]),
        ])]))
        try await harness.waitUntil { harness.host?.providers.isEmpty == false }
        #expect(harness.host?.providers.map(\.id) == ["alpha", "codex", "zed"])
        #expect(harness.host?.providers.map(\.name) == ["Alpha", "codex", "Zed CLI"])
    }

    @Test func aQuickAgentSpawnedOnTheDesktopIsListed() async throws {
        let harness = try await Harness.start()
        defer { harness.stop() }
        // Only quick agents are remembered between snapshots; a durable spawn waits for the catalog.
        await harness.transport.emit(.message(.init(type: "agent:spawned", payload: .object([
            "id": .string("durable-2"), "kind": .string("durable"), "projectId": .string("project")]))))
        await harness.transport.emit(.message(.init(type: "agent:spawned", payload: .object([
            "id": .string("q5"), "kind": .string("quick"), "projectId": .string("project"), "name": .string("swift-heron"),
            "status": .string("running"), "prompt": .string("Write the docs")]))))
        try await harness.waitUntil { harness.host?.projects.first?.agents.contains { $0.id.agentID == "q5" } == true }
        let agents = try #require(harness.host?.projects.first?.agents)
        #expect(!agents.contains { $0.id.agentID == "durable-2" })
        let quick = try #require(agents.first { $0.id.agentID == "q5" })
        #expect(quick.isQuick && quick.status == .idle && quick.subtitle == "Write the docs")

        // Spawned again (the desktop re-announces it): one entry, the latest.
        await harness.transport.emit(.message(.init(type: "agent:spawned", payload: .object([
            "id": .string("q5"), "kind": .string("quick"), "projectId": .string("project"), "name": .string("swift-heron"),
            "status": .string("completed"), "prompt": .string("Write the docs")]))))
        try await harness.waitUntil { harness.host?.projects.first?.agents.first { $0.id.agentID == "q5" }?.hasExited == true }
        #expect(harness.host?.projects.first?.agents.filter { $0.id.agentID == "q5" }.count == 1)
    }

    @Test func pendingRequestsOlderThanTheLastEventStillShow() async throws {
        let harness = try await Harness.start()
        defer { harness.stop() }
        let later = Harness.chatEvent("s1", sequence: 5, type: "agent_message", data: ["messageId": .string("later"), "text": .string("Later")])
        let permission = Harness.chatEvent("s1", sequence: 3, type: "permission_request", data: [
            "requestId": .string("perm-1"), "toolName": .string("Bash"), "rawInput": .object(["command": .string("ls")]),
            "options": .array([.object(["optionId": .string("allow"), "label": .string("Allow"), "kind": .string("allow_once")])])])
        let controls: AnnexJSON = .object(["model": .string("opus")])
        let snapshot = Harness.chatSnapshot(events: [later], fields: ["state": .string("waiting_permission"),
                                                                     "pendingPermissions": .array([permission]), "chatControls": controls])
        try await harness.loadSession(snapshot)
        // The same session again: the desktop's controls replace the phone's fold.
        let history = try await harness.service.history(for: harness.target)
        let approval = history.items.compactMap { item -> CompanionApproval? in if case .approval(let a) = item { a } else { nil } }.first
        #expect(approval?.id == "perm-1")
        #expect(approval?.detail == "$ ls")
        #expect(harness.host?.projects.first?.agents.first?.status == .approval)
    }

    // MARK: Archive

    @Test func pastSessionsAreListedNewestFirst() async throws {
        let harness = try await Harness.start()
        defer { harness.stop() }
        await harness.transport.setRead("chatSessions", .object(["sessions": .array([
            .object(["sessionId": .string("old"), "title": .string("Old"), "lastActiveAt": .integer(1_700_000_000_000)]),
            .object(["title": .string("No id")]),
            .object(["sessionId": .string("undated")]),
            .object(["sessionId": .string("new"), "title": .string("New"), "lastActiveAt": .integer(1_800_000_000_000), "provider": .string("codex")]),
        ])]))
        let sessions = try await harness.service.sessions(for: harness.target)
        #expect(sessions.map(\.id) == ["new", "old", "undated"])
        #expect(sessions.first?.provider == "codex" && sessions.last?.title == "Conversation")
        #expect(sessions.first?.lastActiveAt == Date(timeIntervalSince1970: 1_800_000_000))

        await harness.transport.setRead("chatHistory", .object(["sessionId": .string("old"), "events": .array([
            Harness.chatEvent("old", sequence: 1, type: "agent_message", data: ["messageId": .string("m"), "text": .string("Archived")])])]))
        let page = try await harness.service.archive(for: harness.target, sessionID: "old").load(before: nil)
        #expect(page.items.map(\.id) == ["message:m"])
        #expect(await harness.transport.readRoutes.last?.sessionID == "old")

        // Failures reach the archive as phone wording, never as a raw transport error.
        let failures: [(AnnexTransportError, String)] = [
            (.disconnected, "The computer is offline. Reconnect to continue."),
            (.rejected(status: 404, code: "agent_not_found"), "This agent is no longer on the computer."),
            (.rejected(status: 500, code: "chat_sessions_failed"), "The computer couldn't read this agent's past conversations. Try again later."),
        ]
        for (failure, text) in failures {
            await harness.transport.failRead("chatSessions", failure)
            #expect(await serviceErrorKind { _ = try await harness.service.sessions(for: harness.target) } == .unavailable)
            #expect(await serviceErrorText { _ = try await harness.service.sessions(for: harness.target) } == text)
        }
        let unpaired = CompanionTarget(hostID: "other", projectID: "project", agentID: "agent")
        #expect(throws: CompanionServiceError.self) { _ = try harness.service.archive(for: unpaired, sessionID: "old") }
    }

    // MARK: Rich content

    private static let mediaRef = String(repeating: "ab", count: 32) + ".png"

    private func richContentHarness() async throws -> Harness {
        try await Harness.start { await $0.setCapability("richContent", .object(["enabled": .bool(true)])) }
    }

    @Test func previewsStayClosedWithoutAnExplicitlyEnabledCapability() async throws {
        let variants: [(AnnexJSON?, Bool?)] = [
            (nil, nil), (.null, nil), (.object([:]), nil),
            (.object(["enabled": .string("true")]), nil),
            (.object(["enabled": .integer(1)]), nil),
            (.object(["enabled": .bool(false)]), false)
        ]
        for (capability, reported) in variants {
            let harness = try await Harness.start {
                if let capability { await $0.setCapability("richContent", capability) }
            }
            defer { harness.stop() }
            #expect(harness.host?.richContentAvailable == reported)
            #expect(!harness.store.richContentAvailable(for: harness.target))
            let messages = [
                await serviceErrorText { _ = try await harness.service.content(.file("README.md"), target: harness.target) },
                await serviceErrorText { _ = try await harness.service.resolveLink("README.md", target: harness.target) },
                await serviceErrorText { _ = try await harness.store.content(.file("README.md"), target: harness.target) },
                await serviceErrorText { _ = try await harness.store.linkContent("README.md", target: harness.target) },
                harness.store.richContentUnavailableMessage(for: harness.target)
            ]
            for message in messages {
                #expect(message?.contains("Fixture") == true)
                #expect(message?.contains("Settings > Agents & providers > Rich chat content") == true)
                #expect(message?.contains("Rich chat content is off") == (reported == false))
                #expect(message?.contains("Experimental") == false)
            }
            #expect(await !harness.transport.readRoutes.contains { ["chatContent", "chatLink"].contains($0.name) })
        }
    }

    @Test func boundedThumbnailReadsKeepOversizeRefusalsPermanentAndOrdinaryReadsUnchanged() async throws {
        let harness = try await richContentHarness()
        defer { harness.stop() }
        await harness.transport.failNextRead("chatContent", .responseTooLarge)
        let refused = try await harness.service.content(.file("large.html"), target: harness.target, maximumBytes: 512)
        #expect(refused.tooLarge && refused.text == nil && refused.bytes == nil)
        await harness.transport.setRead("chatContent", .object(["kind": .string("text"), "name": .string("small.html"), "text": .string("<p>ok</p>")]))
        let small = try await harness.service.content(.file("small.html"), target: harness.target, maximumBytes: 512)
        #expect(small.text == "<p>ok</p>" && !small.tooLarge)
        _ = try await harness.service.content(.file("small.html"), target: harness.target)
        #expect(await harness.transport.contentReadLimits == [512, 512])
    }

    @Test func imagesAndFilesArePreviewedFromTheirRoutes() async throws {
        let harness = try await richContentHarness()
        defer { harness.stop() }
        #expect(harness.host?.richContentAvailable == true)
        await harness.transport.setRead("chatContent", .object(["kind": .string("image"), "name": .string("shot.png"), "mimeType": .string("image/png"),
                                                                 "base64": .string(Data([9, 8, 7]).base64EncodedString())]))
        let image = try await harness.service.content(.image(Self.mediaRef), target: harness.target)
        #expect(image.kind == "image" && image.bytes == Data([9, 8, 7]) && image.mimeType == "image/png")

        await harness.transport.setRead("chatContent", .object(["kind": .string("text"), "name": .string("README.md"), "text": .string("# Hi"),
                                                                 "truncated": .bool(true)]))
        let file = try await harness.service.content(.file("README.md"), target: harness.target)
        #expect(file.text == "# Hi" && file.truncated && file.bytes == nil && !file.tooLarge)
        let routes = await harness.transport.readRoutes.filter { $0.name == "chatContent" }
        #expect(routes.map(\.mediaRef) == [Self.mediaRef, nil])
        #expect(routes.map(\.filePath) == [nil, "README.md"])
    }

    @Test func referencesThatCantBeFetchedNeverReachTheDesktop() async throws {
        let harness = try await richContentHarness()
        defer { harness.stop() }
        for reference in [CompanionContentReference.image("../../etc/passwd"), .image("abc.png"), .localImage("local-1")] {
            #expect(await serviceErrorKind { _ = try await harness.service.content(reference, target: harness.target) } == .unavailable)
            // Read like the desktop's own 404 content_unavailable, never as an address problem.
            #expect(await serviceErrorText { _ = try await harness.service.content(reference, target: harness.target) }
                    == "This image can't be previewed from Fixture. Open it on your computer to check.")
        }
        #expect(await !harness.transport.readRoutes.contains { $0.name == "chatContent" })
    }

    @Test func unreadableOrOversizedPreviewsSayWhy() async throws {
        let harness = try await richContentHarness()
        defer { harness.stop() }
        let unreadable = "Fixture sent a preview this device can't read. Updating the computer may help."
        func preview(_ value: AnnexJSON) async -> String? {
            await harness.transport.setRead("chatContent", value)
            return await serviceErrorText { _ = try await harness.service.content(.file("a.bin"), target: harness.target) }
        }
        #expect(await preview(.object(["kind": .string("hologram"), "name": .string("a.bin")])) == nil, "Unknown kinds keep a generic file preview")
        #expect(await preview(.object(["kind": .string("other")])) == unreadable)
        #expect(await preview(.object(["kind": .string("other"), "name": .string("a.bin"), "base64": .string("not base64!")])) == unreadable)
        func encodedPreview(_ encoded: String) async -> String? {
            await preview(.object(["kind": .string("other"), "name": .string("a.bin"), "base64": .string(encoded)]))
        }
        // Exactly 12 MiB decodes to 9 MiB, so only the decoded-size check rejects it.
        #expect(await encodedPreview(previewBase64AtLimit()) == unreadable)
        // One excess byte is invalid Base64. Size must win before decoding, as with a whole extra quartet.
        let tooLarge = "This file is too large to preview on your device. Open it on Fixture."
        #expect(await encodedPreview(previewBase64AtLimit(appending: "A")) == tooLarge)
        #expect(await encodedPreview(previewBase64AtLimit(appending: "AAAA")) == tooLarge)
        let decodedTooLarge = Data(count: 8 * 1024 * 1024 + 3).base64EncodedString()
        #expect(await encodedPreview(decodedTooLarge) == unreadable)
        // The desktop's own "too large" flag is a preview, not an error.
        await harness.transport.setRead("chatContent", .object(["kind": .string("video"), "name": .string("a.mov"), "tooLarge": .bool(true)]))
        let flagged = try await harness.service.content(.file("a.mov"), target: harness.target)
        #expect(flagged.tooLarge && flagged.bytes == nil)
    }

    @Test func refusedPreviewsNameTheLikelyReason() async throws {
        let harness = try await richContentHarness()
        defer { harness.stop() }
        func refused(_ error: AnnexTransportError, _ reference: CompanionContentReference) async -> String? {
            await harness.transport.failRead("chatContent", error)
            return await serviceErrorText { _ = try await harness.service.content(reference, target: harness.target) }
        }
        #expect(await refused(.rejected(status: 404, code: "agent_not_found"), .file("a.txt")) == "This agent is no longer on Fixture.")
        #expect(await refused(.rejected(status: 404, code: "not_found"), .image(Self.mediaRef)) == "This image can't be previewed from Fixture. Open it on your computer to check.")
        #expect(await refused(.rejected(status: 404, code: nil), .file("a.txt"))
                == CompanionContentReference.unavailableLinkMessage(hostName: "Fixture"))
        #expect(await refused(.responseTooLarge, .file("a.txt")) == "This file is too large to preview on your device. Open it on Fixture.")
        #expect(await refused(.rateLimited(code: nil, retryAfterSeconds: 3), .file("a.txt")) == "The computer is busy. Try again in a moment.")
    }
}
