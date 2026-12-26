import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

private typealias Route = CompanionShareTarget.Route

@MainActor private final class ShareDesktop: CompanionShareDelivery {
    var epoch = "epoch"
    var acceptsFiles = true
    var isSleeping = false
    var stopDuringUpload = false
    var lostReply = false
    var failure: AnnexTransportError?
    var receiptStatus = "completed"
    var wakes = 0
    var uploads = [String]()
    var commands = [AnnexCommand]()
    var recoveries = [Bool]()
    var routes = [Route]()
    var delivered = Set<String>()
    var sessionID = "session"

    func capabilities(for route: Route) async throws -> AnnexCapabilities {
        let files = acceptsFiles ? #","fileAttachments":{"version":1,"maxFileBytes":20971520}"# : ""
        let json = #"{"version":1,"epoch":"\#(epoch)","controlAuth":"mtls-pinned-client","controlAvailable":true,"commands":["chat.send","agent.start"],"idempotency":{"scope":"peer-and-epoch","maxEntries":2048,"ttlMs":3600000},"attachments":{"version":1,"imageTypes":["image/png","image/jpeg","image/gif","image/webp"],"maxImageBytes":3932160,"maxCount":10}\#(files)}"#
        return try JSONDecoder().decode(AnnexCapabilities.self, from: Data(json.utf8))
    }
    func session(for route: Route, refresh: Bool) async throws -> String? {
        isSleeping ? nil : sessionID
    }
    func wake(_ route: Route) async throws {
        wakes += 1
        isSleeping = false
    }
    func upload(_ attachment: CompanionShareAttachment, data: Data, image: Bool,
                to route: Route, epoch: String) async throws -> String {
        #expect(attachment.bytes == data.count)
        #expect(epoch == self.epoch)
        #expect(!isSleeping)
        if stopDuringUpload {
            stopDuringUpload = false
            isSleeping = true
            throw AnnexTransportError.rejected(status: 409, code: "not_chat")
        }
        if let failure { throw failure }
        uploads.append((image ? "image:" : "file:") + attachment.filename)
        return "attachment-\(uploads.count)"
    }
    func execute(_ command: AnnexCommand, to route: Route, recovering: Bool) async throws -> AnnexCommandReceipt {
        commands.append(command)
        recoveries.append(recovering)
        routes.append(route)
        await Task.yield()
        if let failure { throw failure }
        if receiptStatus == "completed" { delivered.insert(command.commandID) }
        if lostReply {
            lostReply = false
            throw AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID)
        }
        let json = #"{"version":1,"commandId":"\#(command.commandID)","epoch":"\#(epoch)","status":"\#(receiptStatus)"}"#
        return try JSONDecoder().decode(AnnexCommandReceipt.self, from: Data(json.utf8))
    }
}

@MainActor @Suite struct CompanionShareOutboxTests {
    private let mac = CompanionShareTarget(id: .init(hostID: "mac", dispatcherAgentID: "one"),
                                           computer: "Studio", dispatcher: "Navi", online: false)
    private let book = CompanionShareTarget(id: .init(hostID: "book", dispatcherAgentID: "two"),
                                            computer: "Laptop", dispatcher: "Sky", online: true)
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var disk: CompanionShareOutboxStore { .init(container: root) }
    private func setup() async throws -> CompanionShareOutboxStore {
        let store = disk
        try await store.publish([mac, book], paired: ["book", "mac"], resolved: [], preferred: "mac")
        return store
    }
    private func cleanup() { try? FileManager.default.removeItem(at: root) }
    private func file(_ name: String, _ type: String, size: Int = 12) throws -> CompanionShareDraft.File {
        let url = root.appendingPathComponent(UUID().uuidString)
        try Data(repeating: 55, count: size).write(to: url)
        return .init(attachment: try .init(filename: name, mimeType: type, bytes: size), source: url)
    }
    private func path(_ id: UUID) -> URL { disk.root.appendingPathComponent(id.uuidString) }

    @Test func offlineRestartMixedUploadsAndFIFO() async throws {
        defer { cleanup() }
        let writer = try await setup()
        let draft = try CompanionShareDraft(text: "https://example.com", files: [
            file("a.png", "image/png"), file("a.pdf", "application/pdf"), file("blob", "application/octet-stream", size: 0)
        ])
        let first = try await writer.enqueue(draft, note: " Review ", to: mac)
        let second = try await writer.enqueue(.init(text: "Next"), note: "", to: mac)
        let desktop = ShareDesktop()
        let flusher = CompanionShareOutboxFlusher(store: disk, delivery: desktop)
        try await flusher.flush(online: [])
        #expect(desktop.commands.isEmpty)
        #expect(try await disk.snapshot().items == [first, second])
        #expect(try await disk.message(first) == "Review\n\nhttps://example.com")
        #expect(FileManager.default.fileExists(atPath: path(first.id).path))
        desktop.isSleeping = true
        try await flusher.flush(online: [mac.id])
        #expect(desktop.wakes == 1)
        #expect(desktop.uploads == ["image:a.png", "file:a.pdf", "file:blob"])
        #expect(desktop.commands.map(\.commandID) == [first.id.uuidString, second.id.uuidString])
        #expect(desktop.commands.first?.kind == .send(agentID: "one", sessionID: "session",
            text: "Review\n\nhttps://example.com", attachmentIDs: ["attachment-1", "attachment-2", "attachment-3"]))
        #expect(try await disk.snapshot().items.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: path(first.id).path))
    }

    @Test func targetSelectionRetentionUnpairAndScope() async throws {
        defer { cleanup() }
        let store = try await setup()
        #expect(try await store.snapshot().directory.selection == book)
        var connected = mac
        connected.online = true
        try await store.publish([book, connected], paired: ["mac", "book"], resolved: ["book", "mac"], preferred: "mac")
        #expect(try await disk.snapshot().directory.selection == connected)
        let queued = try await store.enqueue(.init(text: "hello"), note: "", to: mac)
        try await store.publish([book], paired: ["mac", "book"], resolved: ["book"], preferred: "book")
        #expect(try await disk.snapshot().directory.selection == mac)
        let desktop = ShareDesktop()
        let flusher = CompanionShareOutboxFlusher(store: disk, delivery: desktop)
        try await flusher.flush(online: [.init(hostID: "mac", dispatcherAgentID: "one", permissionScope: "new"), book.id])
        #expect(desktop.commands.isEmpty)
        try await store.publish([book], paired: ["book"], resolved: ["book"], preferred: nil)
        let after = try await disk.snapshot()
        #expect(after.directory.targets == [book])
        #expect(after.directory.lastUsed == nil)
        #expect(after.items == [queued])
        await #expect(throws: CompanionShareIssue.destination) { try await store.enqueue(.init(text: "stale"), note: "", to: mac) }
    }

    @Test func readinessRequiresCurrentDispatcherControlAndNoVoiceCall() {
        let target = CompanionTarget(hostID: "mac", projectID: CompanionDispatcher.defaultProjectID, agentID: "one")
        let agent = CompanionAgent(id: target, name: "Navi", subtitle: "", status: .sleeping)
        var host = CompanionHost(id: "mac", name: "Studio", endpoint: "private", connection: .connected, projects: [],
                                 hasLoadedCatalog: true, dispatcher: .init(enabled: true, agent: agent))
        let store = CompanionStore(service: CompanionPreviewService())
        store.hosts = [host]
        #expect(store.shareCatalog.ready.isEmpty)
        host.canControl = true
        store.hosts = [host]
        #expect(store.shareCatalog.ready == [mac.id])
        #expect(store.shareCatalog.sleeping == [mac.id])
        host.dispatcher?.agent?.status = .starting
        store.hosts = [host]
        #expect(store.shareCatalog.ready.isEmpty)
        host.dispatcher?.agent?.status = .working
        store.hosts = [host]
        #expect(store.shareCatalog.ready.isEmpty)
        host.dispatcher?.agent?.capabilities = [.queue]
        store.hosts = [host]
        #expect(store.shareCatalog.ready == [mac.id])
        host.dispatcher?.agent?.status = .idle
        host.dispatcher?.agent?.capabilities = [.chat]
        store.hosts = [host]
        #expect(store.shareCatalog.ready == [mac.id])
        host.dispatcher?.voiceCallActive = true
        store.hosts = [host]
        #expect(store.shareCatalog.ready.isEmpty)
        host.dispatcher?.enabled = false
        store.hosts = [host]
        #expect(store.shareCatalog.targets.isEmpty)
        #expect(store.shareCatalog.resolved == ["mac"])
    }

    @Test func rejectBadInputsBeforePublishing() async throws {
        defer { cleanup() }
        let store = try await setup()
        let one = try file("dir/../x", "bogus\r\n", size: 0)
        #expect(one.attachment.filename == "x")
        #expect(one.attachment.mimeType == "application/octet-stream")
        #expect(throws: CompanionShareIssue.tooLarge) {
            try CompanionShareAttachment(filename: "big", mimeType: "image/png", bytes: 20_971_521)
        }
        #expect(try CompanionShareAttachment(filename: "big", mimeType: "image/png", bytes: 20_971_520).bytes == 20_971_520)
        let ten = try (1...10).map { try file("\($0)", "application/pdf") }
        #expect(try CompanionShareDraft(files: ten).message(note: "") == "")
        #expect(throws: CompanionShareIssue.tooMany) { try CompanionShareDraft(files: ten + [one]).message(note: "") }
        #expect(throws: CompanionShareIssue.empty) { try CompanionShareDraft().message(note: "  ") }
        #expect(throws: CompanionShareIssue.textTooLong) { try CompanionShareDraft().message(note: String(repeating: "🖌", count: 32769)) }
        #expect(throws: CompanionShareIssue.privateLink) { try CompanionShareDraft(text: "ClubhouseGo://pair?pin=0000").message(note: "") }
        let altered = try file("changed", "application/pdf")
        try Data([1]).write(to: altered.source)
        await #expect(throws: CompanionShareIssue.invalidFile) {
            try await store.enqueue(.init(files: [one, altered]), note: "", to: mac)
        }
        #expect(try await disk.snapshot().items.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: disk.root.path) == ["index.json"])
    }

    @Test func cancellationRetiresBlobsAndDoesNotRaceSending() async throws {
        defer { cleanup() }
        let store = try await setup()
        let item = try await store.enqueue(.init(files: [file("a.jpg", "image/jpeg")]), note: "", to: mac)
        _ = try await store.claim(online: [mac.id], excluding: [])
        try await disk.remove(item.id)
        try await disk.retry(item.id)
        #expect(try await disk.snapshot().items.first?.state == .sending)
        #expect(FileManager.default.fileExists(atPath: path(item.id).path))
        try await disk.recoverInterrupted()
        try await disk.remove(item.id)
        #expect(try await store.snapshot().items.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: path(item.id).path))
    }

    @Test func concurrentWritersAndCompetingFlushers() async throws {
        defer { cleanup() }
        let store = try await setup()
        let location = root, target = mac
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<16 {
                group.addTask {
                    let other = CompanionShareOutboxStore(container: location)
                    try await other.enqueue(.init(text: "\(i)"), note: "", to: target)
                }
            }
            try await group.waitForAll()
        }
        let before = try await store.snapshot().items
        #expect(before.count == 16)
        let desktop = ShareDesktop()
        let first = CompanionShareOutboxFlusher(store: store, delivery: desktop)
        let racing = CompanionShareOutboxFlusher(store: disk, delivery: desktop)
        var raced = false
        try await first.flush(online: [mac.id]) {
            guard !raced else { return }
            raced = true
            let deferred = try? await racing.flush(online: [mac.id])
            #expect(deferred == true)
            #expect(desktop.commands.isEmpty)
        }
        #expect(desktop.commands.map(\.commandID) == before.map(\.id.uuidString))
        #expect(desktop.delivered.count == 16)
    }

    @Test func lostReplyAndCrashUseOriginalFingerprint() async throws {
        defer { cleanup() }
        let store = try await setup()
        let item = try await store.enqueue(.init(files: [file("a.jpg", "image/jpeg")]), note: "Check", to: mac)
        let desktop = ShareDesktop()
        desktop.lostReply = true
        let retry = try await CompanionShareOutboxFlusher(store: store, delivery: desktop).flush(online: [mac.id])
        #expect(retry)
        #expect(try await disk.snapshot().items.first?.attempt?.attachmentIDs == ["attachment-1"])
        _ = try await disk.claim(online: [mac.id], excluding: []) // crash while .sending
        desktop.sessionID = "different"
        try await CompanionShareOutboxFlusher(store: disk, delivery: desktop).flush(online: [mac.id])
        #expect(desktop.uploads == ["image:a.jpg"])
        #expect(desktop.commands.count == 2)
        #expect(desktop.recoveries == [false, true])
        #expect(desktop.commands.first == desktop.commands.last)
        #expect(desktop.delivered == [item.id.uuidString])
        #expect(try await store.snapshot().items.isEmpty)
    }

    @Test func interruptedSendOutsideEpochOrWindowCannotPost() async throws {
        defer { cleanup() }
        let store = try await setup()
        let desktop = ShareDesktop()
        for (epoch, lifetime) in [("other", 3600.0), ("epoch", -1.0)] {
            let item = try await store.enqueue(.init(text: "hi"), note: "", to: mac)
            _ = try await store.claim(online: [mac.id], excluding: [])
            try await store.checkpoint(item.id, attempt: .init(epoch: epoch, sessionID: "old", attachmentIDs: [],
                startedAt: Date().addingTimeInterval(-10), expiresAt: Date().addingTimeInterval(lifetime)))
            try await CompanionShareOutboxFlusher(store: disk, delivery: desktop).flush(online: [mac.id])
            #expect(try await disk.snapshot().items.first?.state == .failed(.unknown))
            #expect(desktop.commands.isEmpty)
            try await store.remove(item.id)
        }
    }

    @Test func preflightFailureOnlyReleasesANeverDispatchedAttempt() async throws {
        defer { cleanup() }
        let store = try await setup()
        let item = try await store.enqueue(.init(text: "Keep my place"), note: "", to: mac)
        let desktop = ShareDesktop()
        let flusher = CompanionShareOutboxFlusher(store: store, delivery: desktop)
        desktop.failure = .commandNotSent
        try await flusher.flush(online: [mac.id])
        #expect(try await disk.snapshot().items == [item])
        desktop.epoch = "reconnected"
        desktop.sessionID = "new-session"
        desktop.failure = nil
        desktop.lostReply = true
        try await flusher.flush(online: [mac.id])
        let journal = try #require(try await disk.snapshot().items.first?.attempt)
        #expect(journal.epoch == "reconnected" && journal.sessionID == "new-session")
        desktop.failure = .commandNotSent
        try await flusher.flush(online: [mac.id])
        #expect(try await disk.snapshot().items.first?.attempt == journal)
        desktop.failure = nil
        try await flusher.flush(online: [mac.id])
        #expect(try await disk.snapshot().items.isEmpty)
        #expect(desktop.recoveries == [false, false, true, true])
        #expect(Set(desktop.commands.map(\.commandID)) == [item.id.uuidString])
        #expect(desktop.commands.dropFirst().first == desktop.commands.last)
        #expect(desktop.delivered.count == 1)
    }

    @Test func asleepRaceAndUnsupportedHostRetryWithoutReordering() async throws {
        defer { cleanup() }
        let store = try await setup()
        let first = try await store.enqueue(.init(files: [file("doc.pdf", "application/pdf")]), note: "", to: mac)
        let second = try await store.enqueue(.init(text: "Second"), note: "", to: mac)
        let other = try await store.enqueue(.init(text: "Other"), note: "", to: book)
        let desktop = ShareDesktop()
        let flusher = CompanionShareOutboxFlusher(store: disk, delivery: desktop)
        desktop.acceptsFiles = false
        try await flusher.flush(online: [mac.id, book.id])
        #expect(desktop.routes == [book.id])
        #expect(desktop.uploads.isEmpty)
        #expect(try await disk.snapshot().items.map(\.state) == [.failed(.unsupported), .queued])
        try await store.retry(first.id)
        desktop.acceptsFiles = true
        desktop.stopDuringUpload = true
        try await flusher.flush(online: [mac.id, book.id])
        #expect(desktop.wakes == 1)
        #expect(desktop.routes == [book.id, mac.id, mac.id])
        #expect(desktop.commands.map(\.commandID) == [other.id.uuidString, first.id.uuidString, second.id.uuidString])
        #expect(desktop.commands.first?.agentReference == "two")
    }

    @Test func rejectedReceiptAndDefiniteNonSendAreNotSuccess() async throws {
        defer { cleanup() }
        let store = try await setup()
        let item = try await store.enqueue(.init(text: "Keep"), note: "", to: mac)
        let desktop = ShareDesktop()
        desktop.failure = .commandNotSent
        let flusher = CompanionShareOutboxFlusher(store: store, delivery: desktop)
        try await flusher.flush(online: [mac.id])
        #expect(try await disk.snapshot().items == [item])
        desktop.failure = nil
        desktop.receiptStatus = "rejected"
        try await flusher.flush(online: [mac.id])
        #expect(try await disk.snapshot().items.first?.state == .failed(.refused))
        #expect(FileManager.default.fileExists(atPath: path(item.id).path))
        #expect(desktop.commands.map(\.commandID) == [item.id.uuidString, item.id.uuidString])
    }

    @Test func rasterBoundariesAndFallback() async throws {
        let desktop = ShareDesktop()
        let caps = try await desktop.capabilities(for: mac.id)
        let files = try [("image/png", 3_932_160), ("image/jpeg", 3_932_161), ("image/gif", 1), ("image/webp", 9),
                         ("image/heic", 4), ("application/pdf", 12), ("image/png", 0)]
            .map { try CompanionShareAttachment(filename: "x", mimeType: $0, bytes: $1) }
        #expect(try CompanionShareOutboxFlusher.imageRoutes(files, caps: caps) == [true, false, true, true, false, false, false])
    }

    @Test func badIndexIsNeverOverwrittenAndDiagnosticsCannotLeak() async throws {
        defer { cleanup() }
        let store = try await setup()
        let item = try await store.enqueue(.init(files: [file("a.pdf", "application/pdf")]), note: "hi", to: mac)
        let desktop = ShareDesktop()
        desktop.failure = .rejected(status: 400, code: "test", message: "Bearer secret-token")
        try await CompanionShareOutboxFlusher(store: store, delivery: desktop).flush(online: [mac.id])
        let index = store.root.appendingPathComponent("index.json")
        let body = try String(contentsOf: index, encoding: .utf8)
        #expect(!body.contains("secret-token") && !body.contains("Bearer") && !body.contains(root.path))
        let corrupt = Data("{broken".utf8)
        try corrupt.write(to: index)
        await #expect(throws: (any Error).self) { try await self.disk.retry(item.id) }
        #expect(try Data(contentsOf: index) == corrupt)
        #expect(FileManager.default.fileExists(atPath: path(item.id).path))
    }
}

private extension AnnexTransportRegistry {
    func installShareFixture(_ registration: Registration) { registrations[registration.host.hostID] = registration }
}

/// Drive the real CompanionStore, live wake, connection checks and command exclusion over a scripted wire.
private actor ShareLiveTransport: AnnexTransporting {
    let wire: ScriptedAnnexTransport
    init(_ wire: ScriptedAnnexTransport) { self.wire = wire }
    func connect() async throws { try await wire.connect() }
    func disconnect() async { await wire.disconnect() }
    func events() async -> AsyncThrowingStream<AnnexTransportEvent, Error> { await wire.events() }
    func read(_ route: AnnexReadRoute) async throws -> AnnexJSON { try await wire.read(route) }
    func negotiatedCapabilities() async -> AnnexCapabilities? {
        try? await wire.read(.capabilities).decode(AnnexCapabilities.self)
    }
    func execute(_ command: AnnexCommand) async throws -> AnnexCommandReceipt {
        let receipt = try await wire.execute(command)
        if case .start = command.kind {
            await wire.setRead("chat", LiveServiceHarness.chatSnapshot(session: "resumed"))
        }
        return receipt
    }
    func uploadFile(agentID: String, data: Data, filename: String) async throws -> AnnexFileAttachmentUpload {
        let history = await wire.executed
        guard case .start(let id, nil, true, _, _) = history.last?.kind, id == agentID else {
            throw AnnexTransportError.rejected(status: 409, code: "not_chat")
        }
        return .init(version: 1, attachmentId: "file-id", kind: "file", name: filename,
                     mimeType: "application/octet-stream", bytes: data.count)
    }
}

extension CompanionShareOutboxTests {
    @Test func liveServiceRevalidatesPairingWakesAndSendsToResumedSession() async throws {
        defer { cleanup() }
        let wire = await ScriptedAnnexTransport()
        await wire.setFeature("dispatcher", .object(["version": .integer(1), "enabled": .bool(true)]))
        await wire.setCapability("idempotency", .object(["scope": .string("peer-and-epoch"),
            "maxEntries": .integer(256), "ttlMs": .integer(60000)]))
        await wire.setCapability("fileAttachments", .object(["version": .integer(1), "maxFileBytes": .integer(20971520)]))
        let service = CompanionLiveService(iconStore: CompanionIconStore(directory: root.appendingPathComponent("icons")))
        let store = CompanionStore(service: service)
        let harness = LiveServiceHarness(transport: wire, service: service, store: store)
        let registry = AnnexTransportRegistry()
        let registration = AnnexTransportRegistry.Registration(host: try LiveServiceHarness.trustedHost(), alias: "Studio",
                                                               transport: ShareLiveTransport(wire))
        store.start()
        defer { harness.stop() }
        await service.register(registration)
        try await harness.waitUntil { harness.host?.connection == .connected }
        let info: AnnexJSON = .object(["enabled": .bool(true), "projectId": .string("__dispatcher__"), "agent": .object([
            "id": .string("shared-agent"), "name": .string("Dispatcher"), "projectId": .string("__dispatcher__"),
            "kind": .string("durable"), "status": .string("sleeping"), "isDispatcher": .bool(true)
        ])])
        await wire.emit(harness.snapshotEvent(["dispatcher": info]))
        try await harness.waitUntil { !store.shareCatalog.ready.isEmpty }
        let destination = try #require(store.shareCatalog.targets.first)
        await wire.setRead("chat", .object(["sessionId": .null, "state": .string("sleeping"),
            "readOnly": .bool(true), "canStart": .bool(true), "events": .array([])]))
        let outbox = disk
        try await outbox.publish([destination], paired: [destination.id.hostID], resolved: [], preferred: nil)
        let item = try await outbox.enqueue(.init(files: [file("a.pdf", "application/pdf")]), note: "Review", to: destination)
        let live = CompanionLiveShareDelivery(service: service, registry: registry, store: store)
        let drain = CompanionShareOutboxFlusher(store: outbox, delivery: live)
        try await drain.flush(online: [destination.id])
        #expect(await wire.executed.isEmpty, "A stale service row alone grants no authority")
        #expect(try await outbox.snapshot().items == [item])
        await registry.installShareFixture(registration)
        try await drain.flush(online: [destination.id])
        let commands = await wire.executed
        #expect(commands.map(\.type) == ["agent.start", "chat.send"])
        #expect(commands.last?.commandID == item.id.uuidString)
        #expect(commands.last?.kind == .send(agentID: "shared-agent", sessionID: "resumed", text: "Review", attachmentIDs: ["file-id"]))
        #expect(try await outbox.snapshot().items.isEmpty)
        #expect(store.pendingCommands.isEmpty)
        let stale = AnnexCommand(epoch: try #require(commands.last?.epoch),
            kind: .send(agentID: "shared-agent", sessionID: "previous", text: "Stale session"))
        await #expect(throws: AnnexTransportError.commandNotSent) {
            try await live.execute(stale, to: destination.id, recovering: false)
        }
        await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: stale.commandID)) {
            try await live.execute(stale, to: destination.id, recovering: true)
        }
        #expect(await wire.executed == commands)
    }
}

extension CompanionShareOutboxTests {
    @Test func boundedCopyRejectsLinksDirectoriesAndOversizeSources() throws {
        defer { cleanup() }
        try CompanionShareOutboxStore.makeDirectory(root)
        let original = root.appendingPathComponent("source")
        let link = root.appendingPathComponent("link")
        let copy = root.appendingPathComponent("staged")
        try Data([1, 2]).write(to: original)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        for bad in [link, root, root.appendingPathComponent("absent")] {
            #expect(throws: CompanionShareIssue.invalidFile) { try CompanionShareOutboxStore.copyFile(from: bad, to: copy) }
        }
        let writer = try FileHandle(forWritingTo: original)
        try writer.truncate(atOffset: 20_971_521)
        try writer.close()
        #expect(throws: CompanionShareIssue.tooLarge) { try CompanionShareOutboxStore.copyFile(from: original, to: copy) }
        #expect(!FileManager.default.fileExists(atPath: copy.path))
    }

    @Test func crashCleanupRemovesOnlyUnreferencedItemDirectories() async throws {
        defer { cleanup() }
        let store = try await setup()
        let item = try await store.enqueue(.init(text: "Retain"), note: "", to: mac)
        let orphan = path(UUID())
        try CompanionShareOutboxStore.makeDirectory(orphan)
        let unrelated = store.root.appendingPathComponent("other")
        try CompanionShareOutboxStore.makeDirectory(unrelated)
        try await disk.recoverInterrupted()
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
        #expect(try await disk.message(item) == "Retain")
    }
}
