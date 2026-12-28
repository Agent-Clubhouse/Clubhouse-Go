import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import AnnexTestSupport
@testable import ClubhouseTransport

private actor RemoteControlSpecIO: AnnexIO {
    var epoch = "ep-16"
    var commands: [String] = ["chat.send", "chat.queue.remove"]
    var postBehavior: PostBehavior = .completed(messageID: "message-a")
    var lookups: [AnnexHTTPResponse] = []
    private(set) var requests: [URLRequest] = []

    enum PostBehavior: Sendable {
        case completed(messageID: String)
        case timeout
        case rejected(status: Int, code: String, epoch: String)
    }

    func set(epoch: String) { self.epoch = epoch }
    func set(commands: [String]) { self.commands = commands }
    func set(postBehavior: PostBehavior) { self.postBehavior = postBehavior }
    func set(lookups: [AnnexHTTPResponse]) { self.lookups = lookups }
    func posts() -> [URLRequest] { requests.filter { $0.httpMethod == "POST" } }
    func gets(_ suffix: String) -> [URLRequest] { requests.filter { $0.httpMethod == "GET" && $0.url?.path.hasSuffix(suffix) == true } }

    func perform(_ request: URLRequest) throws -> AnnexHTTPResponse {
        requests.append(request)
        if request.url?.path.hasSuffix("/capabilities") == true {
            let caps: AnnexJSON = .object([
                "version": .integer(1),
                "epoch": .string(epoch),
                "controlAuth": .string("mtls-pinned-client"),
                "client": .object(["version": .string("0.43.0")]),
                "controlAvailable": .bool(true),
                "commands": .array(commands.map(AnnexJSON.string)),
                "idempotency": .object([
                    "scope": .string("peer-and-epoch"),
                    "maxEntries": .integer(2048),
                    "ttlMs": .integer(3_600_000)
                ]),
                "commandReceipts": .object([
                    "version": .integer(1),
                    "path": .string("/api/v1/mobile/command-receipt?epoch={epoch}&commandId={commandId}"),
                    "submitPath": .string("/api/v1/mobile/commands?receiptVersion=1"),
                    "pendingStatus": .integer(202)
                ])
            ])
            return .init(status: 200, data: try JSONEncoder().encode(caps))
        }
        if request.httpMethod == "POST" {
            switch postBehavior {
            case .completed(let messageID):
                return .init(
                    status: 200,
                    data: Data(#"{"version":1,"commandId":"send-original","epoch":"\#(epoch)","status":"completed","result":{"messageId":"\#(messageID)"}}"#.utf8)
                )
            case .timeout:
                throw URLError(.timedOut)
            case .rejected(let status, let code, let replyEpoch):
                return .init(
                    status: status,
                    data: Data(#"{"version":1,"commandId":"send-original","epoch":"\#(replyEpoch)","status":"rejected","error":{"code":"\#(code)","message":"Refused"}}"#.utf8)
                )
            }
        }
        guard !lookups.isEmpty else { throw URLError(.resourceUnavailable) }
        return lookups.removeFirst()
    }

    func openWebSocket(_ request: URLRequest) throws -> any AnnexWebSocket { throw AnnexTransportError.disconnected }
}

/// Wave 1 binding for Domain 16 (`paired-remote-commands.feature`, `paired-command-receipts-and-reconciliation.feature`).
/// Fixture: `specs/fixtures/paired-remote-control.json` (verbatim from Desktop `origin/main`).
@Suite struct BehaviorSpec16PairedRemoteControlTests {
    private static let fixtureName = "paired-remote-control.json"

    private static func makeTransport(_ io: RemoteControlSpecIO, clock: AnnexClock = .live) async throws -> AnnexTransport {
        let host = try TrustedAnnexHost(
            endpoint: AnnexEndpoint(host: "127.0.0.1", port: 7432),
            verifiedHostID: "01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef",
            verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "ef", count: 32))
        )
        let credentials = MemoryAnnexCredentialStore()
        await credentials.save(try AnnexCredential(bearerToken: "spec-token"), for: host.hostID)
        let transport = AnnexTransport(host: host, credentials: credentials, io: io, clock: clock)
        _ = try await transport.read(.capabilities)
        return transport
    }

    @Test func onlyAdvertisedCommandsArePermittedPerHost() async throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let spec = try #require(fixture["supportedCommands"])
        let byHost = try #require(BehaviorSpecFixtures.array(spec["inputs"]?["commandsByHost"]))
        let firstCommands = try #require(BehaviorSpecFixtures.stringArray(byHost[0]))
        let secondCommands = try #require(BehaviorSpecFixtures.stringArray(byHost[1]))

        let io1 = RemoteControlSpecIO()
        await io1.set(commands: firstCommands)
        let host1 = try await Self.makeTransport(io1)
        #expect(await host1.negotiatedCapabilities()?.commands == firstCommands)

        let io2 = RemoteControlSpecIO()
        await io2.set(commands: secondCommands)
        let host2 = try await Self.makeTransport(io2)
        await #expect(throws: AnnexTransportError.unsupportedCapability("chat.queue.remove")) {
            try await host2.execute(AnnexCommand(
                commandID: "remove-1",
                epoch: "ep-16",
                kind: .removeQueued(agentID: "agent-a", sessionID: "sess-1", messageIDs: ["q1"])
            ))
        }
        #expect(await io2.posts().isEmpty, "Unsupported command must be refused before sending IO")
    }

    @Test func chatSendRequestShapeIncludesRequiredFieldsAndNoExtras() throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let spec = try #require(fixture["requestShape"])
        let inputs = try #require(spec["inputs"])
        let command = AnnexCommand(
            commandID: try #require(inputs["commandId"]?.string),
            epoch: "ep-16",
            kind: .send(
                agentID: try #require(inputs["agentId"]?.string),
                sessionID: try #require(inputs["sessionId"]?.string),
                text: try #require(inputs["text"]?.string)
            )
        )
        let decoded = try JSONDecoder().decode(AnnexJSON.self, from: command.encoded())
        #expect(decoded["version"] == .integer(1))
        #expect(decoded["type"] == .string("chat.send"))
        #expect(decoded["commandId"] == inputs["commandId"])
        #expect(decoded["agentId"] == inputs["agentId"])
        #expect(decoded["sessionId"] == inputs["sessionId"])
        #expect(decoded["text"] == inputs["text"])
        #expect(decoded["extraInstruction"] == nil)
        if case .object(let fields) = decoded {
            #expect(Set(fields.keys) == ["version", "commandId", "epoch", "type", "agentId", "sessionId", "text", "delivery"])
        } else {
            Issue.record("Expected JSON object")
        }
    }

    @Test func lostReplyAndChangedContentPreserveSingleOriginalReceipt() async throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let lost = try #require(fixture["lostReply"])
        let changed = try #require(fixture["changedContent"])
        let commandID = try #require(lost["inputs"]?["commandId"]?.string)
        let originalText = try #require(lost["inputs"]?["text"]?.string)
        let changedText = try #require(changed["inputs"]?["changedText"]?.string)
        let messageID = try #require(lost["expected"]?["messageId"]?.string)

        let io = RemoteControlSpecIO()
        await io.set(postBehavior: .timeout)
        await io.set(lookups: [
            .init(
                status: 200,
                data: Data(#"{"version":1,"commandId":"\#(commandID)","epoch":"ep-16","status":"completed","result":{"messageId":"\#(messageID)"}}"#.utf8)
            )
        ])
        let transport = try await Self.makeTransport(io)
        let original = AnnexCommand(
            commandID: commandID,
            epoch: "ep-16",
            kind: .send(agentID: "agent-a", sessionID: "sess-1", text: originalText)
        )
        let receipt = try await transport.execute(original)
        #expect(receipt.status == .completed)
        #expect(receipt.isDispatchAcknowledged)
        #expect(receipt.result?["messageId"]?.string == messageID)

        // Identical retry returns original receipt without another POST.
        #expect(try await transport.execute(original) == receipt)
        #expect(await io.posts().count == 1)

        // Changed content reusing the same commandId conflicts locally without overwriting the receipt.
        let mutated = AnnexCommand(
            commandID: commandID,
            epoch: "ep-16",
            kind: .send(agentID: "agent-a", sessionID: "sess-1", text: changedText)
        )
        await #expect(throws: AnnexTransportError.duplicateCommandConflict) {
            try await transport.execute(mutated)
        }
        #expect(try await transport.execute(original) == receipt)
        #expect(await io.posts().count == 1)
    }

    @Test func differentPairingAndExpiredReceiptLeaveOutcomeUnknownWithoutRePost() async throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let different = try #require(fixture["differentPairing"])
        let expired = try #require(fixture["expiredReceipt"])
        let commandID = try #require(expired["inputs"]?["commandId"]?.string)
        let elapsedMs = try #require(expired["inputs"]?["elapsedMs"]?.integer)
        let refusal = try #require(different["expected"]?["refusal"]?.string)

        let start = Date(timeIntervalSince1970: 1_767_600_000)
        let clock = AnnexManualClock(origin: start)
        let io = RemoteControlSpecIO()
        await io.set(postBehavior: .timeout)
        await io.set(lookups: [
            .init(status: 404, data: Data(#"{"error":"\#(refusal)"}"#.utf8))
        ])
        let transport = try await Self.makeTransport(io, clock: clock.clock)
        let command = AnnexCommand(
            commandID: commandID,
            epoch: "ep-16",
            kind: .send(agentID: "agent-a", sessionID: "sess-1", text: "Review the draft."),
            createdAt: start
        )

        // Host refusing receipt disclosure (`receipt_unknown`) leaves outcome unknown with only 1 POST.
        await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: commandID)) {
            try await transport.execute(command)
        }
        #expect(await io.posts().count == 1)

        // Advancing past retention TTL stops recovery locally without sending GET or POST.
        let getsBeforeExpiry = await io.gets("/command-receipt").count
        clock.advance(by: .milliseconds(elapsedMs))
        await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: commandID)) {
            try await transport.recoverCommandReceipt(command)
        }
        #expect(await io.posts().count == 1)
        #expect(await io.gets("/command-receipt").count == getsBeforeExpiry)
    }

    @Test func restartedHostRefusesOldReceiptRecoveryAndSurfacesEpochMismatch() async throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let restarted = try #require(fixture["restartedHost"])
        let commandID = try #require(restarted["inputs"]?["commandId"]?.string)
        let refusal = try #require(restarted["expected"]?["refusal"]?.string)

        let io = RemoteControlSpecIO()
        await io.set(postBehavior: .timeout)
        let transport = try await Self.makeTransport(io)
        let command = AnnexCommand(
            commandID: commandID,
            epoch: "ep-16",
            kind: .send(agentID: "agent-a", sessionID: "sess-1", text: "Review the draft.")
        )
        await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: commandID)) {
            try await transport.execute(command)
        }
        await io.set(epoch: "ep-16-restarted")
        _ = try await transport.read(.capabilities)
        await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: commandID)) {
            try await transport.recoverCommandReceipt(command)
        }
        await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: commandID)) {
            try await transport.execute(command)
        }
        #expect(await io.posts().count == 1, "No old command re-POSTed on replacement run")

        // A fresh command receiving `epoch_mismatch` from the host preserves the rejection code.
        let io2 = RemoteControlSpecIO()
        await io2.set(postBehavior: .rejected(status: 409, code: refusal, epoch: "ep-16-restarted"))
        let transport2 = try await Self.makeTransport(io2)
        let receipt = try await transport2.execute(command)
        #expect(receipt.status == .rejected)
        #expect(receipt.error?.code == refusal)
    }
}
