import Foundation
import Testing
@testable import ClubhouseTransport

private actor ReceiptDesktop {
    enum Post: Sendable { case timeout, pending, completed, cancelled, cancelledCompleted, crossEpochMalformed, firstPostFailure(URLError.Code) }
    var epoch = "fixture-epoch"
    let post: Post
    var receiptCapability: AnnexJSON? = nil
    var omitReceiptCapability = false
    private var postCount = 0
    private var lookups: [AnnexHTTPResponse]
    private(set) var requests: [URLRequest] = []
    init(post: Post, lookups: [AnnexHTTPResponse]) { self.post = post; self.lookups = lookups }
    func changeEpoch() { epoch = "replacement-epoch" }
    func changeReceiptCapability(_ value: AnnexJSON?) { receiptCapability = value; omitReceiptCapability = value == nil }
    func perform(_ request: URLRequest) throws -> AnnexHTTPResponse {
        requests.append(request)
        if request.url?.path.hasSuffix("capabilities") == true {
            guard case .object(var caps)? = try AnnexContract.json("capabilities.json")["response"]?["body"] else {
                throw AnnexTransportError.malformedResponse
            }
            caps["epoch"] = .string(epoch)
            if omitReceiptCapability { caps["commandReceipts"] = nil }
            else if let receiptCapability { caps["commandReceipts"] = receiptCapability }
            return .init(status: 200, data: try AnnexContract.encode(.object(caps)))
        }
        if request.httpMethod == "POST" {
            postCount += 1
            switch post {
            case .firstPostFailure(let code):
                if postCount == 1 { throw URLError(code) }
                return try receiptResponse("completedLookup")
            case .timeout: throw URLError(.timedOut)
            case .pending: return try receiptResponse("pending")
            case .completed: return try receiptResponse("completedLookup")
            case .crossEpochMalformed:
                guard case .object(var body)? = try AnnexContract.json("command-receipts-v1.json")["rejectedLookup"]?["body"] else {
                    throw AnnexTransportError.malformedResponse
                }
                body["epoch"] = .string("replacement-epoch")
                return .init(status: 400, data: try AnnexContract.encode(.object(body)))
            case .cancelledCompleted:
                withUnsafeCurrentTask { $0?.cancel() }
                return try receiptResponse("completedLookup")
            case .cancelled:
                withUnsafeCurrentTask { $0?.cancel() }
                throw CancellationError()
            }
        }
        guard request.url?.path == "/api/v1/mobile/command-receipt", !lookups.isEmpty else { throw URLError(.resourceUnavailable) }
        return lookups.removeFirst()
    }
    func openWebSocket(_ request: URLRequest) throws -> any AnnexWebSocket { throw AnnexTransportError.disconnected }
}

private struct ReceiptDesktopIO: AnnexIO {
    let fixture: ReceiptDesktop
    func perform(_ request: URLRequest) async throws -> AnnexHTTPResponse { try await fixture.perform(request) }
    func openWebSocket(_ request: URLRequest) async throws -> any AnnexWebSocket { try await fixture.openWebSocket(request) }
}

private func receiptResponse(_ name: String) throws -> AnnexHTTPResponse {
    let value = try #require(try AnnexContract.json("command-receipts-v1.json")[name])
    return .init(status: Int(value["statusCode"]?.integer ?? 0), data: try AnnexContract.encode(value["body"] ?? .null))
}
private func receiptTransport(_ io: ReceiptDesktop, clock: AnnexClock = .live) async throws -> AnnexTransport {
    let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 7432),
        verifiedHostID: "01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef",
        verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "ab", count: 32)))
    let credentials = MemoryAnnexCredentialStore()
    await credentials.save(try AnnexCredential(bearerToken: "fixture-only"), for: host.hostID)
    let transport = AnnexTransport(host: host, credentials: credentials, io: ReceiptDesktopIO(fixture: io), telemetry: AnnexTelemetry(), clock: clock)
    _ = try await transport.read(.capabilities)
    return transport
}
private func receiptCommand(kind: AnnexCommand.Kind = .stop(agentID: "fixture-agent")) -> AnnexCommand {
    AnnexCommand(commandID: "fixture-command", epoch: "fixture-epoch", kind: kind)
}

@Suite struct CommandReceiptRecoveryTests {
    @Test func aTimedOutCommandUsesTheOriginalReceiptWithoutAnotherPost() async throws {
        let io = ReceiptDesktop(post: .timeout, lookups: [try receiptResponse("completedLookup")])
        let transport = try await receiptTransport(io)
        let command = receiptCommand()
        #expect(try await transport.execute(command).status == .completed)
        #expect(try await transport.execute(command).status == .completed)
        let requests = await io.requests
        let posts = requests.filter { $0.httpMethod == "POST" }
        #expect(posts.count == 1)
        #expect(URLComponents(url: try #require(posts.first?.url), resolvingAgainstBaseURL: false)?.queryItems == [.init(name: "receiptVersion", value: "1")])
        let lookup = try #require(requests.first { $0.url?.path == "/api/v1/mobile/command-receipt" })
        #expect(lookup.httpMethod == "GET" && lookup.httpBody == nil)
        #expect(Set(URLComponents(url: try #require(lookup.url), resolvingAgainstBaseURL: false)?.queryItems ?? []) ==
                Set([URLQueryItem(name: "epoch", value: command.epoch), URLQueryItem(name: "commandId", value: command.commandID)]))
    }

    @Test(arguments: ["completedLookup", "failedLookup", "rejectedLookup"])
    func lookupDispositionsAreFinalAtHTTP200(name: String) async throws {
        let io = ReceiptDesktop(post: .pending, lookups: [try receiptResponse(name)])
        let transport = try await receiptTransport(io)
        let receipt = try await transport.execute(receiptCommand())
        #expect(receipt.status.rawValue == name.replacingOccurrences(of: "Lookup", with: ""))
        #expect(await io.requests.filter { $0.httpMethod == "POST" }.count == 1)
    }

    @Test func pendingLookupWaitsOnTheFakeClockThenCompletes() async throws {
        let clock = AnnexManualClock()
        // No wall-clock delay: only this test's virtual time advances between polls.
        let advancing = AnnexClock(now: { clock.now }, sleep: { duration in try Task.checkCancellation(); clock.advance(by: duration) })
        let io = ReceiptDesktop(post: .pending, lookups: [try receiptResponse("pending"), try receiptResponse("completedLookup")])
        let transport = try await receiptTransport(io, clock: advancing)
        let before = clock.now
        #expect(try await transport.execute(receiptCommand()).status == .completed)
        #expect(clock.now > before)
        #expect(await io.requests.filter { $0.httpMethod == "POST" }.count == 1)
    }

    @Test func lookupDoesNotAcceptAnotherCommandsOutcome() async throws {
        var body = try #require(try AnnexContract.json("command-receipts-v1.json")["completedLookup"]?["body"])
        if case .object(var fields) = body { fields["commandId"] = .string("someone-else"); body = .object(fields) }
        let io = ReceiptDesktop(post: .timeout, lookups: [.init(status: 200, data: try AnnexContract.encode(body))])
        let transport = try await receiptTransport(io)
        await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: "fixture-command")) {
            try await transport.execute(receiptCommand())
        }
        #expect(await io.requests.filter { $0.httpMethod == "POST" }.count == 1)
    }

    @Test func anExplicitOutcomeCheckOnlyLooksUpTheSameCommand() async throws {
        let io = ReceiptDesktop(post: .timeout, lookups: [try receiptResponse("pending"), try receiptResponse("completedLookup")])
        let clock = AnnexManualClock()
        let advancing = AnnexClock(now: { clock.now }, sleep: { clock.advance(by: $0) })
        let transport = try await receiptTransport(io, clock: advancing)
        let command = receiptCommand()
        // A completed lookup may arrive during the first bounded recovery or this explicit check.
        do { _ = try await transport.execute(command) }
        catch { #expect(error as? AnnexTransportError == .commandOutcomeUnknown(commandID: command.commandID)) }
        #expect(try await transport.recoverCommandReceipt(command).status == .completed)
        #expect(await io.requests.filter { $0.httpMethod == "POST" }.count == 1)
    }

    @Test func epochReplacementAndExpiryNeverReplayAPost() async throws {
        let command = receiptCommand()
        let clock = AnnexManualClock(origin: command.createdAt)
        let io = ReceiptDesktop(post: .timeout, lookups: [])
        let transport = try await receiptTransport(io, clock: clock.clock)
        await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID)) { try await transport.execute(command) }
        await io.changeEpoch(); _ = try await transport.read(.capabilities)
        await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID)) { try await transport.execute(command) }
        clock.advance(by: .seconds(3601))
        await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID)) { try await transport.execute(command) }
        await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID)) { try await transport.recoverCommandReceipt(command) }
        let requests = await io.requests
        let steps = requests.map { "\($0.httpMethod ?? "GET") \($0.url?.path ?? "")\($0.url?.query.map { "?" + $0 } ?? "")" }
        #expect(steps == ["GET /api/v1/mobile/capabilities", "POST /api/v1/mobile/commands?receiptVersion=1",
            "GET /api/v1/mobile/command-receipt?epoch=fixture-epoch&commandId=fixture-command", "GET /api/v1/mobile/capabilities"])
        #expect(requests.filter { $0.httpMethod == "POST" }.count == 1)
        let onlyPairedHost = requests.allSatisfy { $0.url?.host == "127.0.0.1" && $0.url?.port == 7432 && $0.url?.scheme == "https" }
        #expect(onlyPairedHost)
    }

    @Test func cancellationAfterDispatchDoesNotPostOrLookUpAgain() async throws {
        let io = ReceiptDesktop(post: .cancelled, lookups: [try receiptResponse("completedLookup")])
        let transport = try await receiptTransport(io)
        let task = Task { try await transport.execute(receiptCommand()) }
        await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: "fixture-command")) { try await task.value }
        #expect(await io.requests.filter { $0.httpMethod == "POST" }.count == 1)
        #expect(await io.requests.filter { $0.url?.path == "/api/v1/mobile/command-receipt" }.isEmpty)
    }
}


extension CommandReceiptRecoveryTests {
    @Test func anExplicitReceiptLookupCanNeverSubmitACommand() async throws {
        let io = ReceiptDesktop(post: .completed, lookups: [try receiptResponse("completedLookup")])
        let transport = try await receiptTransport(io)
        #expect(try await transport.recoverCommandReceipt(receiptCommand()).status == .completed)
        #expect(await io.requests.filter { $0.httpMethod == "POST" }.isEmpty)
        #expect(await io.requests.filter { $0.url?.path == "/api/v1/mobile/command-receipt" }.count == 1)
    }

    @Test func aFinalDispositionNeedsTheLookupHTTPStatus() async throws {
        let completed = try receiptResponse("completedLookup")
        let io = ReceiptDesktop(post: .timeout, lookups: [.init(status: 202, data: completed.data)])
        let transport = try await receiptTransport(io)
        await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: "fixture-command")) {
            try await transport.execute(receiptCommand())
        }
    }

    @Test func aReceivedDefinitiveReceiptWinsACancellationRace() async throws {
        let io = ReceiptDesktop(post: .cancelledCompleted, lookups: [])
        let transport = try await receiptTransport(io)
        let task = Task { try await transport.execute(receiptCommand()) }
        #expect(try await task.value.status == .completed)
        #expect(await io.requests.filter { $0.url?.path == "/api/v1/mobile/command-receipt" }.isEmpty)
    }

    @Test(arguments: [false, true]) func receiptLookupRequiresTheDeclaredFixedContract(malformed: Bool) async throws {
        let io = ReceiptDesktop(post: .completed, lookups: [try receiptResponse("completedLookup")])
        if malformed {
            await io.changeReceiptCapability(.object(["version": .integer(1), "pendingStatus": .integer(202),
                "path": .string("https://untrusted.invalid/receipt"), "submitPath": .string("https://untrusted.invalid/commands")]))
        } else { await io.changeReceiptCapability(nil) }
        let transport = try await receiptTransport(io)
        await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: "fixture-command")) {
            try await transport.recoverCommandReceipt(receiptCommand())
        }
        #expect(await io.requests.count == 1, "No lookup or POST without declared authority")
    }

    @Test func expiryCannotTurnAnOutcomeCheckIntoANewPost() async throws {
        let command = receiptCommand()
        let clock = AnnexManualClock(origin: command.createdAt)
        let io = ReceiptDesktop(post: .timeout, lookups: [])
        let transport = try await receiptTransport(io, clock: clock.clock)
        await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID)) { try await transport.execute(command) }
        let count = await io.requests.count
        clock.advance(by: .seconds(3601))
        await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID)) { try await transport.recoverCommandReceipt(command) }
        #expect(await io.requests.count == count)
    }
}

extension CommandReceiptRecoveryTests {
    @Test func pendingRecoveryRemainsUnknownUntilARealFinalReceiptArrives() async throws {
        let clock = AnnexManualClock()
        let advancing = AnnexClock(now: { clock.now }, sleep: { duration in try Task.checkCancellation(); clock.advance(by: duration) })
        let pending = try receiptResponse("pending")
        let io = ReceiptDesktop(post: .pending, lookups: Array(repeating: pending, count: 5) + [try receiptResponse("completedLookup")])
        let transport = try await receiptTransport(io, clock: advancing)
        let command = receiptCommand()
        await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID)) {
            try await transport.execute(command)
        }
        #expect(await io.requests.filter { $0.httpMethod == "POST" }.count == 1)
        #expect(try await transport.recoverCommandReceipt(command).status == .completed)
        #expect(await io.requests.filter { $0.httpMethod == "POST" }.count == 1)
    }
}


extension CommandReceiptRecoveryTests {
    @Test func crossEpochPostReplyCannotRecoverAnOldSuccess() async throws {
        let io = ReceiptDesktop(post: .crossEpochMalformed, lookups: [try receiptResponse("completedLookup")])
        let transport = try await receiptTransport(io)
        let command = receiptCommand()
        for _ in 0..<2 {
            await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID)) {
                try await transport.execute(command)
            }
        }
        await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID)) {
            try await transport.recoverCommandReceipt(command)
        }
        let requests = await io.requests
        let steps = requests.map { request in
            "\(request.httpMethod ?? "GET") \(request.url?.path ?? "")\(request.url?.query.map { "?" + $0 } ?? "")"
        }
        #expect(steps == ["GET /api/v1/mobile/capabilities", "POST /api/v1/mobile/commands?receiptVersion=1"])
        #expect(requests.filter { $0.httpMethod == "POST" }.count == 1)
        let receiptReads = requests.filter { $0.url?.path == "/api/v1/mobile/command-receipt" }
        #expect(receiptReads.isEmpty)
    }
}


extension CommandReceiptRecoveryTests {
    @Test func aSecondExecuteRecoversALostReplyUsingTheOriginalGetOnly() async throws {
        let io = ReceiptDesktop(post: .timeout, lookups: [
            .init(status: 503, data: Data()), try receiptResponse("completedLookup")
        ])
        let transport = try await receiptTransport(io)
        let command = receiptCommand()
        await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID)) {
            try await transport.execute(command)
        }
        await #expect(throws: AnnexTransportError.duplicateCommandConflict) {
            try await transport.execute(receiptCommand(kind: .start(agentID: "fixture-agent")))
        }
        #expect(try await transport.execute(command).status == .completed)
        let requests = await io.requests
        #expect(requests.map { "\($0.httpMethod ?? "GET") \($0.url?.path ?? "")\($0.url?.query.map { "?" + $0 } ?? "")" } == [
            "GET /api/v1/mobile/capabilities",
            "POST /api/v1/mobile/commands?receiptVersion=1",
            "GET /api/v1/mobile/command-receipt?epoch=fixture-epoch&commandId=fixture-command",
            "GET /api/v1/mobile/command-receipt?epoch=fixture-epoch&commandId=fixture-command"
        ])
    }

    @Test(arguments: [URLError.Code.cannotFindHost, .cannotConnectToHost, .notConnectedToInternet])
    func aPreConnectionFailureIsNotSentAndCanRetryWithoutALedgerTombstone(code: URLError.Code) async throws {
        let io = ReceiptDesktop(post: .firstPostFailure(code), lookups: [])
        let transport = try await receiptTransport(io)
        let command = receiptCommand()
        do {
            _ = try await transport.execute(command)
            Issue.record("The pre-connection failure must be surfaced")
        } catch {
            #expect(error as? AnnexTransportError != .commandOutcomeUnknown(commandID: command.commandID),
                "A failure before connecting proves the command was not sent")
        }
        #expect(await io.requests.map { $0.httpMethod ?? "GET" } == ["GET", "POST"],
            "Do not query a receipt for a command that was not sent")
        #expect(try await transport.execute(command).status == .completed)
        let requests = await io.requests
        #expect(requests.map { $0.httpMethod ?? "GET" } == ["GET", "POST", "POST"])
        #expect(requests.filter { $0.httpMethod == "POST" }.map(\.httpBody) == [try command.encoded(), try command.encoded()])
    }

    @Test(arguments: [URLError.Code.timedOut, .networkConnectionLost, .cancelled, .secureConnectionFailed])
    func ambiguousNetworkFailuresKeepTheOriginalLedgerAndNeverPostAgain(code: URLError.Code) async throws {
        let io = ReceiptDesktop(post: .firstPostFailure(code), lookups: [
            .init(status: 503, data: Data()), try receiptResponse("completedLookup")
        ])
        let transport = try await receiptTransport(io)
        let command = receiptCommand()
        await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID)) {
            try await transport.execute(command)
        }
        #expect(try await transport.execute(command).status == .completed)
        #expect(await io.requests.filter { $0.httpMethod == "POST" }.count == 1)
    }
}
