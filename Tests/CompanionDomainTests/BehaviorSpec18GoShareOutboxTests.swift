import Foundation
import Testing
import AnnexTestSupport
@testable import ClubhouseTransport
@testable import CompanionDomain

private typealias Route = CompanionShareTarget.Route

@MainActor private final class Spec18Desktop: CompanionShareDelivery {
    var epoch = "studio-epoch-1"
    var sessionID = "studio-chat-1"
    var ttlMs = 3_600_000
    var acceptsFiles = true
    var receiptStatus = "completed"
    var losesReply = false
    var rateLimited: [String: Int] = [:]
    var commands: [AnnexCommand] = []
    var recoveries: [Bool] = []
    var routes: [Route] = []
    var uploads: [Data] = []
    /// What the computer's chat received: one entry per distinct command id.
    var messages: [String: String] = [:]

    func capabilities(for route: Route) async throws -> AnnexCapabilities {
        let files = acceptsFiles ? #","fileAttachments":{"version":1,"maxFileBytes":20971520}"# : ""
        let json = #"{"version":1,"epoch":"\#(epoch)","controlAuth":"mtls-pinned-client","controlAvailable":true,"commands":["chat.send"],"idempotency":{"scope":"peer-and-epoch","maxEntries":256,"ttlMs":\#(ttlMs)}\#(files)}"#
        return try JSONDecoder().decode(AnnexCapabilities.self, from: Data(json.utf8))
    }
    func session(for route: Route, refresh: Bool) async throws -> CompanionShareSession? {
        .init(id: sessionID, supportsImages: false)
    }
    func wake(_ route: Route) async throws {}
    func upload(_ attachment: CompanionShareAttachment, data: Data, image: Bool,
                to route: Route, epoch: String) async throws -> String {
        uploads.append(data)
        return "report-upload-1"
    }
    func execute(_ command: AnnexCommand, to route: Route, recovering: Bool) async throws -> AnnexCommandReceipt {
        commands.append(command)
        recoveries.append(recovering)
        routes.append(route)
        if let seconds = rateLimited[route.hostID] {
            throw AnnexTransportError.rateLimited(code: "limited", retryAfterSeconds: seconds)
        }
        if receiptStatus == "completed", case .send(_, _, let text, _, _) = command.kind { messages[command.commandID] = text }
        if losesReply {
            losesReply = false
            throw AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID)
        }
        let json = #"{"version":1,"commandId":"\#(command.commandID)","epoch":"\#(command.epoch)","status":"\#(receiptStatus)"}"#
        return try JSONDecoder().decode(AnnexCommandReceipt.self, from: Data(json.utf8))
    }
}

/// The scripted wire with the capability and receipt-recovery calls the live share adapter makes.
private actor Spec18Wire: AnnexTransporting {
    let wire: ScriptedAnnexTransport
    init(_ wire: ScriptedAnnexTransport) { self.wire = wire }
    func connect() async throws { try await wire.connect() }
    func disconnect() async { await wire.disconnect() }
    func events() async -> AsyncThrowingStream<AnnexTransportEvent, Error> { await wire.events() }
    func read(_ route: AnnexReadRoute) async throws -> AnnexJSON { try await wire.read(route) }
    func negotiatedCapabilities() async -> AnnexCapabilities? {
        try? await wire.read(.capabilities).decode(AnnexCapabilities.self)
    }
    func execute(_ command: AnnexCommand) async throws -> AnnexCommandReceipt { try await wire.execute(command) }
    func recoverCommandReceipt(_ command: AnnexCommand) async throws -> AnnexCommandReceipt {
        try await wire.recoverCommandReceipt(command)
    }
}

private extension AnnexTransportRegistry {
    func installSpec18(_ registration: Registration) { registrations[registration.host.hostID] = registration }
}

/// Wave 2 binding for Domain 18 (`go-share-extension-intake.feature`, `go-share-offline-outbox.feature`), Go-only,
/// over the real on-disk outbox and flusher.
///
/// The extension's sheet (`ShareViewController`) is not compiled by SwiftPM: its error text, Cancel button and the
/// removal confirmation alert are outside these bindings. It reports any non-`CompanionShareIssue` failure as storage.
@Suite @MainActor struct BehaviorSpec18GoShareOutboxTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("spec18-\(UUID().uuidString)")
    private var disk: CompanionShareOutboxStore { .init(container: root) }

    private func cleanup() { try? FileManager.default.removeItem(at: root) }

    private func scenario(_ group: String, _ name: String) throws -> AnnexJSON {
        try #require(try BehaviorSpecFixtures.json("go-share-extension-and-outbox.json")[group]?[name])
    }

    private func integer(_ value: AnnexJSON?) throws -> Int { Int(try #require(value?.integer)) }
    private func string(_ value: AnnexJSON?) throws -> String { try #require(value?.string) }
    private func date(_ value: AnnexJSON?) throws -> Date {
        Date(timeIntervalSince1970: Double(try integer(value)) / 1000)
    }

    private func target(_ computer: String, online: Bool = false) -> CompanionShareTarget {
        .init(id: .init(hostID: computer, dispatcherAgentID: "dispatcher-\(computer)"),
              computer: computer, dispatcher: "Dispatcher", online: online)
    }

    private func publish(_ targets: [CompanionShareTarget]) async throws {
        try await disk.publish(targets, paired: Set(targets.map(\.id.hostID)), resolved: [], preferred: nil)
    }

    private func file(_ spec: AnnexJSON?) throws -> CompanionShareDraft.File {
        let spec = try #require(spec)
        let size = try integer(spec["bytes"])
        try CompanionShareOutboxStore.makeDirectory(root)
        let source = root.appendingPathComponent("source-\(UUID().uuidString)")
        try Data(repeating: 7, count: size).write(to: source)
        return .init(attachment: try .init(filename: try string(spec["filename"]), mimeType: try string(spec["mimeType"]),
                                           bytes: size), source: source)
    }

    private func queuedCount() async throws -> Int { try await disk.snapshot().items.count }

    // MARK: Intake

    @Test func offlineLinkQueuesForTheLastUsedDispatcher() async throws {
        defer { cleanup() }
        let spec = try scenario("intake", "offlineLink")
        let targets = try #require(BehaviorSpecFixtures.array(spec["destinations"])).map {
            target(try string($0["computer"]), online: BehaviorSpecFixtures.bool($0["online"]) == true)
        }
        try await publish(targets)
        let last = try #require(targets.first { $0.computer == spec["lastUsed"]?.string })
        _ = try await disk.enqueue(.init(text: "Earlier"), note: "", to: last)

        let selected = try #require(try await disk.snapshot().directory.selection)
        #expect(selected.computer == spec["expectedDestination"]?.string && !selected.online)
        let item = try await disk.enqueue(.init(text: try string(spec["link"])), note: try string(spec["note"]), to: selected)
        #expect(try await disk.message(item) == (try string(spec["expectedMessage"])))
        #expect(item.target.computer == spec["expectedDestination"]?.string)
        #expect(item.state == .queued && spec["expectedState"]?.string == "queued")
    }

    @Test func selectedFilesSurviveTheSourceAppClosing() async throws {
        defer { cleanup() }
        let spec = try scenario("intake", "fileCopies")
        let studio = target("Studio")
        try await publish([studio])
        let files = try #require(BehaviorSpecFixtures.array(spec["attachments"])).map { try file($0) }
        let item = try await disk.enqueue(.init(files: files), note: "", to: studio)
        for file in files { try FileManager.default.removeItem(at: file.source) }

        let saved = try #require(try await disk.snapshot().items.first)
        #expect(saved.attachments.map(\.filename) == BehaviorSpecFixtures.stringArray(spec["expectedLocalFiles"]))
        for (attachment, source) in zip(saved.attachments, files) {
            #expect(try await disk.bytes(attachment, of: item) == Data(repeating: 7, count: source.attachment.bytes))
        }
    }

    @Test func noKnownDispatcherCannotBeQueued() async throws {
        defer { cleanup() }
        let spec = try scenario("intake", "noDestination")
        try await publish(try #require(BehaviorSpecFixtures.array(spec["knownDestinations"])).map { target(try string($0["computer"])) })
        #expect(try await disk.snapshot().directory.selection == nil)
        var confirmed = false
        await #expect(throws: CompanionShareIssue.destination) {
            _ = try await disk.enqueue(.init(text: try string(spec["link"])), note: "", to: target("Studio"))
            confirmed = true
        }
        #expect(confirmed == BehaviorSpecFixtures.bool(spec["expectedCanQueue"]))
        #expect(try await queuedCount() == 0)
    }

    @Test func privatePairingLinkIsRejected() async throws {
        defer { cleanup() }
        let spec = try scenario("intake", "privateLink")
        let studio = target("Studio")
        try await publish([studio])
        let issue = try #require(CompanionShareIssue(rawValue: try string(spec["expectedIssue"])))
        await #expect(throws: issue) {
            try await disk.enqueue(.init(text: try string(spec["sharedText"])), note: "", to: studio)
        }
        #expect(try await queuedCount() == (try integer(spec["expectedQueueCount"])))
    }

    @Test func selectionsAboveTheIntakeLimitsAreRejected() async throws {
        defer { cleanup() }
        let spec = try scenario("intake", "intakeLimits")
        let studio = target("Studio")
        try await publish([studio])
        let small: AnnexJSON = .object(["filename": .string("a.txt"), "mimeType": .string("text/plain"), "bytes": .integer(1)])
        let many = try (0..<(try integer(spec["rejectedItemCount"]))).map { _ in try file(small) }
        #expect(throws: Never.self) {
            try CompanionShareDraft(files: Array(many.prefix(try integer(spec["acceptedItemCount"])))).message(note: "")
        }
        await #expect(throws: CompanionShareIssue.tooMany) {
            try await disk.enqueue(.init(files: many), note: "", to: studio)
        }
        let accepted = try integer(spec["acceptedFileBytes"]), rejected = try integer(spec["rejectedFileBytes"])
        #expect(try CompanionShareAttachment(filename: "big", mimeType: "image/png", bytes: accepted).bytes == accepted)
        #expect(throws: CompanionShareIssue.tooLarge) {
            try CompanionShareAttachment(filename: "big", mimeType: "image/png", bytes: rejected)
        }
        let oversized = root.appendingPathComponent("oversized")
        try Data(count: rejected).write(to: oversized)
        #expect(throws: CompanionShareIssue.tooLarge) {
            try CompanionShareOutboxStore.copyFile(from: oversized, to: root.appendingPathComponent("staged"))
        }
        #expect(try await queuedCount() == (try integer(spec["expectedQueueCount"])))
    }

    @Test func localSaveFailureIsNeverConfirmed() async throws {
        defer { cleanup() }
        let spec = try scenario("intake", "saveFailure")
        let studio = target("Studio")
        try await publish([studio])
        // Make the outbox unwritable: a plain file stands where the folder must be.
        if BehaviorSpecFixtures.bool(spec["storageWritable"]) == false {
            try FileManager.default.removeItem(at: disk.root)
            try Data().write(to: disk.root)
        }

        var confirmed = false
        do {
            _ = try await disk.enqueue(.init(text: "Review"), note: "", to: studio)
            confirmed = true
        } catch {
            #expect(((error as? CompanionShareIssue) ?? .storage).rawValue == spec["expectedIssue"]?.string)
        }
        #expect(confirmed == BehaviorSpecFixtures.bool(spec["expectedConfirmed"]))
    }

    @Test func preparingWithoutConfirmingPublishesNothing() async throws {
        defer { cleanup() }
        let spec = try scenario("intake", "cancelIntake")
        let studio = target(try string(spec["computer"]))
        try await publish([studio])
        let draft = CompanionShareDraft(text: "Review", files: [try file(.object([
            "filename": .string("a.txt"), "mimeType": .string("text/plain"), "bytes": .integer(4)]))])
        _ = try draft.message(note: "")
        #expect(try await queuedCount() == (try integer(spec["expectedQueueCount"])))
    }

    @Test func sharedHTMLBecomesPlainTextWithoutCommentsOrScripts() throws {
        let spec = try scenario("intake", "offlineLink")
        let note = try string(spec["note"]), link = try string(spec["link"])
        let html = "<head><title>Hidden</title></head><p>\(note)<!-- private > note --></p>"
            + "<script>let secret = 1</script><style>p{}</style><p>\(link)</p><!-- never closed > hidden"
        #expect(CompanionShareHTMLSnippet.plainText(from: html) == "\(note)\n\(link)\n")
    }

    // MARK: Outbox

    @Test func offlineShareSurvivesRelaunchThenDeliversOnce() async throws {
        defer { cleanup() }
        let spec = try scenario("outbox", "relaunch")
        let studio = target(try string(spec["computer"]))
        try await publish([studio])
        _ = try await disk.enqueue(.init(files: [try file(spec["attachment"])]), note: "", to: studio)

        let desktop = Spec18Desktop()
        let flusher = CompanionShareOutboxFlusher(store: disk, delivery: desktop)
        try await flusher.flush(online: [])
        let restored = try #require(try await disk.snapshot().items.first)
        #expect(restored.state == .queued && spec["expectedRelaunchState"]?.string == "queued")
        #expect(restored.target.computer == studio.computer)
        #expect(restored.attachments.map(\.filename) == [try string(spec["attachment"]?["filename"])])
        #expect(desktop.commands.isEmpty)

        try await flusher.flush(online: [studio.id])
        #expect(desktop.commands.count == 1 && desktop.routes == [studio.id])
        let size = try integer(spec["attachment"]?["bytes"])
        #expect(desktop.uploads == [Data(repeating: 7, count: size)])
        let uploadIDs = try #require(BehaviorSpecFixtures.stringArray(
            try scenario("outbox", "lostReply")["attempt"]?["attachmentIds"]))
        guard case .send(_, _, _, _, let attached) = desktop.commands.first?.kind else {
            Issue.record("Expected a send"); return
        }
        #expect(attached == uploadIDs)
        #expect(try await queuedCount() == (try integer(spec["expectedQueueCountAfterReceipt"])))
    }

    /// Sends once at the attempt's start with the reply lost, leaving the durable attempt behind.
    private func loseReply(_ desktop: Spec18Desktop, to target: CompanionShareTarget, at start: Date) async throws {
        try await publish([target])
        _ = try await disk.enqueue(.init(text: "Please review"), note: "", to: target)
        desktop.losesReply = true
        try await CompanionShareOutboxFlusher(store: disk, delivery: desktop, now: { start }).flush(online: [target.id])
    }

    @Test func lostReplyReconcilesWithTheOriginalAttempt() async throws {
        defer { cleanup() }
        let spec = try scenario("outbox", "lostReply")
        let attempt = try #require(spec["attempt"])
        let desktop = Spec18Desktop()
        desktop.epoch = try string(attempt["epoch"])
        desktop.sessionID = try string(attempt["session"])
        let start = try date(attempt["startedAtMs"])
        desktop.ttlMs = try integer(attempt["expiresAtMs"]) - integer(attempt["startedAtMs"])
        desktop.receiptStatus = try string(spec["expectedReceipt"]?["status"])
        let studio = target(try string(spec["target"]))
        try await loseReply(desktop, to: studio, at: start)

        let saved = try #require(try await disk.snapshot().items.first?.attempt)
        #expect(saved.epoch == desktop.epoch && saved.sessionID == desktop.sessionID)
        #expect(saved.startedAt == start)
        #expect(saved.expiresAt == (try date(attempt["expiresAtMs"])))

        let reconnect = try date(spec["reconnectAtMs"])
        desktop.sessionID = "a-newer-chat"
        try await CompanionShareOutboxFlusher(store: disk, delivery: desktop, now: { reconnect }).flush(online: [studio.id])
        #expect(desktop.commands.count == 2 && desktop.commands[0] == desktop.commands[1])
        #expect(desktop.recoveries == [false, true])
        #expect(desktop.messages.count == (try integer(spec["expectedMessages"])))
        #expect(try await queuedCount() == 0)
    }

    /// The same scenario through the app's delivery adapter: after the chat changes, recovery only asks for the
    /// receipt and posts nothing.
    @Test func recoveryAfterTheChatChangedReadsTheReceiptWithoutPostingAgain() async throws {
        defer { cleanup() }
        let spec = try scenario("outbox", "lostReply")
        let attempt = try #require(spec["attempt"])
        let session = try string(attempt["session"])
        let wire = await ScriptedAnnexTransport()
        await wire.setEpoch(try string(attempt["epoch"]))
        await wire.setFeature("dispatcher", .object(["version": .integer(1), "enabled": .bool(true)]))
        await wire.setCapability("idempotency", .object(["scope": .string("peer-and-epoch"), "maxEntries": .integer(256),
            "ttlMs": .integer(Int64(try integer(attempt["expiresAtMs"]) - integer(attempt["startedAtMs"])))]))
        let service = CompanionLiveService(iconStore: CompanionIconStore(directory: root.appendingPathComponent("icons")))
        let store = CompanionStore(service: service)
        let harness = LiveServiceHarness(transport: wire, service: service, store: store)
        let registry = AnnexTransportRegistry()
        let registration = AnnexTransportRegistry.Registration(host: try LiveServiceHarness.trustedHost(),
                                                               alias: "Studio", transport: Spec18Wire(wire))
        store.start()
        defer { harness.stop() }
        await service.register(registration)
        await registry.installSpec18(registration)
        try await harness.waitUntil { harness.host?.connection == .connected }
        await wire.emit(harness.snapshotEvent(["dispatcher": .object([
            "enabled": .bool(true), "projectId": .string("__dispatcher__"), "agent": .object([
                "id": .string("shared-agent"), "name": .string("Dispatcher"), "projectId": .string("__dispatcher__"),
                "kind": .string("durable"), "status": .string("idle"), "isDispatcher": .bool(true)])])]))
        try await harness.waitUntil { !store.shareCatalog.ready.isEmpty }
        let destination = try #require(store.shareCatalog.targets.first)
        let dispatcher = try #require(harness.host?.dispatcherAgent?.id)
        await wire.setRead("chat", LiveServiceHarness.chatSnapshot(session: session))
        try await disk.publish([destination], paired: [destination.id.hostID], resolved: [], preferred: nil)
        let item = try await disk.enqueue(.init(text: try string(spec["text"])), note: "", to: destination)

        let start = try date(attempt["startedAtMs"]), reconnect = try date(spec["reconnectAtMs"])
        let live = CompanionLiveShareDelivery(service: service, registry: registry, store: store)
        await wire.enqueue(.thrown(.commandOutcomeUnknown(commandID: item.id.uuidString)))
        try await CompanionShareOutboxFlusher(store: disk, delivery: live, now: { start }).flush(online: [destination.id])
        let original = await wire.executed
        #expect(original.map(\.type) == ["chat.send"])
        #expect(try await queuedCount() == 1)

        await wire.setRead("chat", LiveServiceHarness.chatSnapshot(session: "a-newer-chat"))
        await store.load(dispatcher, force: true)
        #expect(store.conversation(for: dispatcher).sessionID == "a-newer-chat")
        await wire.enqueueRecovery(.completed())
        try await CompanionShareOutboxFlusher(store: disk, delivery: live, now: { reconnect }).flush(online: [destination.id])
        #expect(await wire.recovered == original)
        #expect(await wire.executed == original, "No second post into any chat")
        #expect(try await queuedCount() == 0)
    }

    @Test func expiredUncertainDeliveryIsLeftForReview() async throws {
        defer { cleanup() }
        let spec = try scenario("outbox", "expiredAttempt")
        let expires = try date(spec["expiresAtMs"])
        let desktop = Spec18Desktop()
        desktop.ttlMs = 60_000
        let studio = target("Studio")
        try await loseReply(desktop, to: studio, at: expires.addingTimeInterval(-60))

        let reconnect = try date(spec["reconnectAtMs"])
        try await CompanionShareOutboxFlusher(store: disk, delivery: desktop, now: { reconnect }).flush(online: [studio.id])
        let item = try #require(try await disk.snapshot().items.first)
        let issue = try #require(CompanionShareIssue(rawValue: try string(spec["expectedIssue"])))
        #expect(item.state == .failed(issue))
        #expect(desktop.commands.count - 1 == (try integer(spec["expectedFreshAttempts"])))
        #expect(item.requiresRemovalConfirmation == BehaviorSpecFixtures.bool(spec["expectedRemovalConfirmation"]))
    }

    @Test func verifiedRejectionRetriesOnlyOnRequestWithANewCommand() async throws {
        defer { cleanup() }
        let spec = try scenario("outbox", "verifiedRejection")
        let desktop = Spec18Desktop()
        desktop.receiptStatus = try string(spec["originalReceipt"]?["status"])
        let studio = target("Studio")
        try await publish([studio])
        _ = try await disk.enqueue(.init(text: "Please review"), note: "", to: studio)
        let flusher = CompanionShareOutboxFlusher(store: disk, delivery: desktop)
        try await flusher.flush(online: [studio.id])
        let refused = try #require(try await disk.snapshot().items.first)
        #expect(refused.state == .failed(.refused))
        try await flusher.flush(online: [studio.id])
        #expect(desktop.commands.count - 1 == (try integer(spec["expectedAutomaticAttempts"])))

        desktop.receiptStatus = "completed"
        try await disk.retry(refused.id)
        try await flusher.flush(online: [studio.id])
        #expect(desktop.commands.count - 1 == (try integer(spec["expectedExplicitAttempts"])))
        #expect((desktop.commands.last?.commandID != desktop.commands.first?.commandID)
                == BehaviorSpecFixtures.bool(spec["expectedNewCommand"]))
        #expect(desktop.messages.values.map { $0 } == ["Please review"])
        #expect(try await queuedCount() == (try integer(spec["expectedQueueCountAfterReceipt"])))
    }

    @Test func rateLimitedDestinationKeepsItsOrderAcrossRelaunch() async throws {
        defer { cleanup() }
        let spec = try scenario("outbox", "rateLimit")
        let queued = try #require(BehaviorSpecFixtures.array(spec["queued"]))
        let studio = target("Studio"), travel = target("Travel")
        try await publish([studio, travel])
        for entry in queued {
            let destination = entry["computer"]?.string == studio.computer ? studio : travel
            _ = try await disk.enqueue(.init(text: try string(entry["id"])), note: "", to: destination)
        }
        let deadline = try date(spec["retryAfterMs"])
        let desktop = Spec18Desktop()
        desktop.rateLimited = [studio.id.hostID: 60]
        try await CompanionShareOutboxFlusher(store: disk, delivery: desktop, now: { deadline.addingTimeInterval(-60) })
            .flush(online: [studio.id])
        #expect(try await disk.snapshot().items.first?.retryAfter == deadline)

        desktop.rateLimited = [:]
        let relaunched = try date(spec["relaunchedAtMs"])
        try await CompanionShareOutboxFlusher(store: disk, delivery: desktop, now: { relaunched })
            .flush(online: [studio.id, travel.id])
        #expect(Array(desktop.messages.values) == BehaviorSpecFixtures.stringArray(spec["expectedBeforeDeadline"]))
        #expect(try await queuedCount() == 2)

        let attempts = desktop.commands.count
        try await CompanionShareOutboxFlusher(store: disk, delivery: desktop, now: { deadline.addingTimeInterval(1) })
            .flush(online: [studio.id, travel.id])
        let order = desktop.commands.dropFirst(attempts).compactMap { command -> String? in
            if case .send(_, _, let text, _, _) = command.kind { text } else { nil }
        }
        #expect(order == BehaviorSpecFixtures.stringArray(spec["expectedAfterDeadline"]))
        #expect(try await queuedCount() == 0)
    }

    @Test func unsupportedFilesAreRetainedWithoutAPartialMessage() async throws {
        defer { cleanup() }
        let spec = try scenario("outbox", "unsupportedFiles")
        let desktop = Spec18Desktop()
        desktop.acceptsFiles = BehaviorSpecFixtures.bool(spec["supportsFiles"]) == true
        let studio = target("Studio")
        try await publish([studio])
        _ = try await disk.enqueue(.init(files: [try file(spec["attachment"])]), note: "Review", to: studio)
        try await CompanionShareOutboxFlusher(store: disk, delivery: desktop).flush(online: [studio.id])
        let item = try #require(try await disk.snapshot().items.first)
        let issue = try #require(CompanionShareIssue(rawValue: try string(spec["expectedIssue"])))
        #expect(item.state == .failed(issue))
        #expect(desktop.commands.count == (try integer(spec["expectedMessageCount"])))
    }

    @Test func cancellingAnUntouchedShareSendsNothing() async throws {
        defer { cleanup() }
        let spec = try scenario("outbox", "cancelOutbox")
        let studio = target(try string(spec["computer"]))
        try await publish([studio])
        let item = try await disk.enqueue(.init(text: "Please review"), note: "", to: studio)
        #expect((item.attempt == nil ? 0 : 1) == (try integer(spec["previousAttempts"])))
        #expect(!item.requiresRemovalConfirmation)
        try await disk.remove(item.id)
        let desktop = Spec18Desktop()
        try await CompanionShareOutboxFlusher(store: disk, delivery: desktop).flush(online: [studio.id])
        #expect(desktop.commands.count == (try integer(spec["expectedMessageCount"])))
        #expect(try await queuedCount() == (try integer(spec["expectedQueueCount"])))
        #expect(!FileManager.default.fileExists(atPath: disk.root.appendingPathComponent(item.id.uuidString).path))
    }
}
