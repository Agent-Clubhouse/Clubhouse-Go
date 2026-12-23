import Foundation
import Testing
@testable import ClubhouseTransport

/// The phone's transport against the desktop's recorded protocol (`Tests/Fixtures/AnnexContract/`).
@Suite struct AnnexContractTests {
    private static let commandFiles = [
        "commands/chat.send.json", "commands/chat.interrupt.json", "commands/chat.permission.json", "commands/chat.question.json",
        "commands/chat.queue.remove.json", "commands/agent.start.json", "commands/agent.stop.json", "commands/agent.spawn.json",
        "commands/agent.create.json", "commands/agent.update.json", "commands/project.setPinned.json", "commands/project.setInactive.json",
        "commands/helper.approve.json", "commands/helper.decline.json", "commands/chat.setModel.json", "commands/chat.setLevel.json",
        "commands/quick.dismiss.json", "commands/quick.clear.json", "commands/dispatcher.setEnabled.json",
        "commands/agent.providerPreview.json", "commands/agent.providerChange.json", "commands/grant.answer.json",
        "commands/dispatcher.update.json", "commands/dispatcher.setModels.json", "commands/dispatcher.clearChat.json",
        "commands/dispatcher.forgetEverything.json", "commands/app.update.request.json", "commands/app.update.cancel.json",
        "commands/app.update.check.json"
    ]
    // Desktop commands the phone intentionally does not implement (deferred or cut from mobile).
    private static let deferredCommandTypes: Set<String> = [
        "agent.restart", "dispatcher.restart", "helperRouting.update"
    ]
    // Dedicated encoders and original-GET routes are asserted by RemoteWorkflowContractTests.
    private static let workflowCommandTypes: Set<String> = ["group.create", "handoff.offer", "handoff.respond", "handoff.cancel"]
    private static var commandTypes: [String] {
        commandFiles.map { String($0.dropFirst("commands/".count).dropLast(".json".count)) }
    }
    private func capabilities() throws -> AnnexCapabilities {
        try #require(try AnnexContract.json("capabilities.json")["response"]?["body"]).decode(AnnexCapabilities.self)
    }

    @Test func vendoredFixturesAreCompleteAndRecordTheirDesktopCommit() throws {
        let files = try AnnexContract.files()
        #expect(files.count >= 40)
        for file in files { #expect(throws: Never.self, "\(file)") { _ = try AnnexContract.json(file) } }
        let source = try AnnexContract.json("SOURCE.json")
        #expect(source["repository"]?.string == "Agent-Clubhouse/Clubhouse")
        let commit = try #require(source["commit"]?.string)
        #expect(commit.count == 40 && commit.allSatisfy(\.isHexDigit))
        for type in Self.commandTypes { #expect(files.contains("commands/\(type).json"), "\(type)") }
        #expect(files.contains("snapshot-grant-requests.json") && files.contains("grant-request-events.json"))
    }

    // MARK: Capabilities

    @Test func capabilitiesDecodeWithEveryFeatureTheDesktopAdvertises() throws {
        let caps = try capabilities()
        #expect(caps.version == 1 && caps.controlAuth == "mtls-pinned-client" && caps.controlAvailable == true)
        #expect(Set(caps.commands) == Set(Self.commandTypes).union(Self.workflowCommandTypes).union(Self.deferredCommandTypes))
        #expect(caps.supportsProviderApplyV2 && caps.supportsProviderStartV2)
        #expect(caps.supportsTerminal && caps.supportsShellReattach && caps.shellReattach?.graceSeconds == 300)
        #expect(caps.attachments == .init(imageTypes: ["image/png", "image/jpeg", "image/gif", "image/webp"], maxImageBytes: 3_932_160, maxCount: 10))
        #expect(caps.terminal == .init(projectShell: true, agentShell: true, agentAttach: true, maxShellsPerConnection: 8, maxInputLength: 65_536))
        #expect(caps.idempotency.maxEntries == 2048 && caps.idempotency.ttlMs == 3_600_000 && caps.idempotency.scope == "peer-and-epoch")
        #expect(caps.pairing?.sessionRevokePath == "/api/v1/mobile/pairing")
        #expect(caps.routes == .init(hosts: ["127.0.0.1"], port: 7432))
    }

    /// Every desktop this app opens (0.43 or later) offers all of this, so the app doesn't check for it.
    /// A desktop that drops or renumbers one fails here, when its fixtures are copied in.
    @Test func everyDesktopThisAppOpensOffersWhatItNoLongerChecks() throws {
        let body = try #require(try AnnexContract.json("capabilities.json")["response"]?["body"])
        for block in ["access", "agentSettings", "agentState", "appUpdate", "chatControls", "chatLinks", "chatStat", "contextWindow", "createOptions",
                      "dispatcher", "finishedQuickAgents", "grantRequests", "groupCreate", "groupRoles", "handoffs", "helperRequests",
                      "linkedProjectState", "managedCreate", "orchestration", "permissions", "projectLinks", "projectState", "slashCommands", "snapshotTruncation"] {
            #expect(body[block]?["version"] == .integer(1), "\(block)")
        }
        let details: [(AnnexJSON?, String)] = [
            (body["agentSettings"]?["path"], "/api/v1/mobile/agents/{agentId}/settings"),
            (body["agentState"]?["path"], "/api/v1/mobile/agents/state"),
            (body["chatLinks"]?["path"], "/api/v1/mobile/agents/{agentId}/link?href={href}"),
            (body["chatStat"]?["path"], "/api/v1/mobile/agents/{agentId}/stat"),
            (body["createOptions"]?["path"], "/api/v1/mobile/projects/{projectId}/create-options"),
            (body["dispatcher"]?["settings"]?["path"], "/api/v1/mobile/dispatcher/settings"),
            (body["groupRoles"]?["path"], "/api/v1/group-projects/{groupProjectId}/roles"),
            (body["groupRoles"]?["outcomePath"], "/api/v1/group-projects/{groupProjectId}/roles/operations/{operation}"),
            (body["handoffs"]?["listPath"], "/api/v1/mobile/agents/{agentId}/handoffs"),
            (body["handoffs"]?["targetsPath"], "/api/v1/mobile/agents/{agentId}/handoff-targets"),
            (body["appUpdate"]?["snapshotField"], "appUpdate"), (body["appUpdate"]?["event"], "app_update:changed"),
            (body["grantRequests"]?["snapshotField"], "grantRequests"), (body["helperRequests"]?["snapshotField"], "helperRequests"),
            (body["projectLinks"]?["snapshotField"], "projectLinks"), (body["projectLinks"]?["event"], "project-links:changed"),
            (body["dispatcher"]?["presence"]?["snapshotField"], "dispatcherPresence"), (body["dispatcher"]?["presence"]?["event"], "dispatcher:presence")
        ]
        for (value, expected) in details { #expect(value == .string(expected)) }
        #expect(body["agentState"]?["dispatcherHelpers"]?["version"] == .integer(1))
        #expect(body["permissions"]?["persistentApprovals"] == .bool(true) && body["handoffs"]?["enabled"] == .bool(true))
        #expect(Set((body["grantRequests"]?["answers"].list ?? []).compactMap(\.string)) == Set(AnnexCommand.GrantAnswer.allCases.map(\.rawValue)))
    }

    /// The checks that are left, each with the reason it can still be off on a desktop this app opens.
    @Test func everyRemainingCapabilityCheckHasAReason() throws {
        guard case .object(let body)? = try AnnexContract.json("capabilities.json")["response"]?["body"] else { throw AnnexTransportError.malformedResponse }
        let checks: [(block: String, reason: String, isOn: @Sendable (AnnexCapabilities) -> Bool)] = [
            ("chatDelta", "newer than 0.43.0", { $0.supportsChatDelta }),
            ("wsResume", "newer than 0.43.0", { $0.supportsSocketResume }),
            ("backgroundLease", "newer than 0.43.0", { $0.supportsBackgroundLease }),
            ("progressiveSnapshot", "newer than 0.43.0", { $0.supportsProgressiveSnapshot }),
            ("network", "a setting on the desktop", { $0.supportsNetwork }),
            ("richContent", "a setting on the desktop, with the limits for ZIP listings", { $0.supportsZIPListing }),
            ("terminal", "what may be opened, and the limits", { $0.supportsTerminal }),
            ("shellReattach", "how long shells wait", { $0.supportsShellReattach }),
            ("helperRouting", "the modes and scopes offered now", { $0.supportsHelperRouting }),
            ("fullEvents", "the size limit; approving needs its exact contract", { $0.supportsFullEvents }),
            ("agentAddress", "a snapshot must then name its machine", { $0.supportsAgentAddress }),
            ("commandReceipts", "commands are recovered only under its exact contract", { $0.supportsCommandReceipts }),
            ("providerControlV2", "provider changes need its exact contract", { $0.supportsProviderApplyV2 }),
            ("providerStartV2", "provider starts need its exact contract", { $0.supportsProviderStartV2 })
        ]
        for check in checks where body[check.block] != nil {
            var without = body; without[check.block] = nil
            #expect(try !check.isOn(AnnexJSON.object(without).decode(AnnexCapabilities.self)), "\(check.block): \(check.reason)")
        }
    }

    /// The desktop's field list for every command is what the phone checks its encoder against.
    @Test func everySupportedCommandHasAPhoneEncodingWithinTheDesktopsFields() throws {
        let schema = try AnnexContract.json("commands/_fields.json")
        #expect(Optional(schema["commands"] ?? .null).keys == Set(Self.commandTypes).union(Self.workflowCommandTypes).union(Self.deferredCommandTypes).union(["agent.deleteWithPatch"]))
        for command in Self.maximalCommands() {
            let encoded = try JSONDecoder().decode(AnnexJSON.self, from: command.encoded())
            let entry = schema["commands"]?[command.type]
            let allowed = Set(schema["base"].list.compactMap(\.string) + (entry?["fields"]).list.compactMap(\.string))
            #expect(encoded.optionalKeys.isSubset(of: allowed), "\(command.type) sends \(encoded.optionalKeys.subtracting(allowed).sorted()), which the desktop refuses")
            let required = Set((entry?["required"]).list.compactMap(\.string))
            #expect(required.isSubset(of: encoded.optionalKeys), "\(command.type) misses a required field")
        }
        #expect(Set(Self.maximalCommands().map(\.type)) == Set(Self.commandTypes))
    }

    /// Every accepted request the desktop recorded is one the phone builds identically (`AnnexCommand.encoded()`).
    @Test func phoneCommandsEncodeExactlyAsTheDesktopAcceptsThem() throws {
        var checked = 0
        for file in Self.commandFiles {
            let type = String(file.dropFirst("commands/".count).dropLast(".json".count))
            for item in try AnnexContract.cases(file) where item["response"]?["body"]?["status"]?.string == "completed" {
                let request = try #require(item["request"])
                // Personas and Clubhouse Mode were retired (Clubhouse #2901). The desktop still accepts `persona: null` as a
                // no-op for older phones, but this phone never sends either field.
                if request["freeAgentMode"] != nil || Self.retiredUpdateFields.contains(where: { request[$0] != nil }) { continue }
                // These compatibility recordings are for older phones. Current v2
                // provider envelopes are pinned by ProviderControlV2CommandTests.
                if ["agent.providerPreview", "agent.providerChange"].contains(type), request["contractVersion"] != .integer(2) { continue }
                guard let kind = Self.kind(from: request) else { Issue.record("No phone command for \(type) \(item["name"]?.string ?? "")"); continue }
                let command = AnnexCommand(commandID: try #require(request["commandId"]?.string), epoch: try #require(request["epoch"]?.string), kind: kind)
                var expected = request
                // The phone always names delivery; `auto` is the desktop's default when it's left out.
                if type == "chat.send", case .object(var fields) = expected, fields["delivery"] == nil { fields["delivery"] = .string("auto"); expected = .object(fields) }
                do {
                    #expect(try JSONDecoder().decode(AnnexJSON.self, from: command.encoded()) == expected, "\(type): \(item["name"]?.string ?? "")")
                } catch { Issue.record("Cannot encode \(type): \(item["name"]?.string ?? ""): \(error)") }
                checked += 1
            }
        }
        #expect(checked >= 30)
    }

    // MARK: Receipts

    /// Every recorded receipt, at its recorded HTTP status, through the real `execute`: the phone must read the
    /// desktop's definitive answer, never mistake it for a lost reply.
    @Test func everyRecordedReceiptIsReadThroughTheTransport() async throws {
        let caps = try AnnexContract.json("capabilities.json")["response"]
        let epoch = try #require(caps?["body"]?["epoch"]?.string)
        var checked = 0
        for file in try AnnexContract.files() where file.hasPrefix("commands/") && file != "commands/_fields.json" {
            for item in try AnnexContract.cases(file) {
                let request = try #require(item["request"]), body = try #require(item["response"]?["body"])
                guard request["epoch"]?.string == epoch, let id = request["commandId"]?.string, body["status"] != nil else { continue }
                let io = AnnexContractIO([try AnnexContract.response(caps), try AnnexContract.response(item["response"])])
                let transport = try await annexContractTransport(io)
                _ = try await transport.read(.capabilities)
                let name = "\(file) \(item["name"]?.string ?? "")"
                if body["status"]?.string == "pending" {
                    // This is an acknowledgement, not a final outcome. Receipt recovery lands in #760.
                    await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: id)) {
                        try await transport.execute(AnnexCommand(commandID: id, epoch: epoch, kind: .stop(agentID: "durable_term")))
                    }
                    continue
                }
                do {
                    let receipt = try await transport.execute(AnnexCommand(commandID: id, epoch: epoch, kind: .stop(agentID: "durable_term")))
                    #expect(receipt.status.rawValue == body["status"]?.string, "\(name)")
                    #expect(receipt.error?.code == body["error"]?["code"]?.string, "\(name)")
                    #expect(receipt.result == body["result"], "\(name)")
                } catch { Issue.record("\(name): \(error)") }
                checked += 1
            }
        }
        #expect(checked >= 100)
    }

    @Test func everyRecordedReceiptDecodes() throws {
        for file in try AnnexContract.files() where file.hasPrefix("commands/") && file != "commands/_fields.json" {
            for item in try AnnexContract.cases(file) {
                guard let body = item["response"]?["body"], body["status"] != nil else { continue }
                if body["status"]?.string == "pending" {
                    #expect(throws: DecodingError.self) { try body.decode(AnnexCommandReceipt.self) }
                    continue // An acknowledgement must not decode as a completed receipt.
                }
                let receipt = try body.decode(AnnexCommandReceipt.self)
                #expect(receipt.version == 1)
                #expect((receipt.status == .completed) == (receipt.error == nil), "\(file) \(item["name"]?.string ?? "")")
            }
        }
    }

    // MARK: Attachments

    @Test func everyRecordedUploadAnswerIsReadThroughTheTransport() async throws {
        let caps = try AnnexContract.json("capabilities.json")["response"]
        for item in try AnnexContract.cases("attachments.json") {
            let name = item["name"]?.string ?? ""
            let response = item["response"]
            let retry = response?["headers"]?["retry-after"] != nil ? 30 : nil
            let io = AnnexContractIO([try AnnexContract.response(caps), try AnnexContract.response(response, retryAfter: retry)])
            let transport = try await annexContractTransport(io)
            _ = try await transport.read(.capabilities)
            let status = Int(response?["status"]?.integer ?? 0), code = response?["body"]?["error"]?.string
            do {
                let upload = try await transport.upload(agentID: "durable_chat", data: Data([0x89, 0x50, 0x4E, 0x47]), mimeType: "image/png")
                #expect(status == 200, "\(name)")
                #expect(try response?["body"]?.decode(AnnexAttachmentUpload.self) == upload, "\(name)")
            } catch let error as AnnexTransportError {
                switch status {
                case 401: #expect(error == .unauthorized, "\(name)")
                case 403: #expect(error == .forbidden, "\(name)")
                case 429: #expect(error == .rateLimited(code: code, retryAfterSeconds: 30), "\(name)")
                default: #expect(error == .rejected(status: status, code: code), "\(name)")
                }
            }
        }
    }

    // MARK: WebSocket frames

    @Test func everyRecordedWebSocketFrameDecodesAsAnEnvelope() throws {
        let snapshot = try JSONDecoder().decode(AnnexEnvelope.self, from: AnnexContract.encode(try #require(AnnexContract.json("snapshot.json")["frame"])))
        #expect(snapshot.type == "snapshot" && snapshot.snapshotSequence != nil)
        let events = try AnnexContract.json("chat-events.json")["frames"].list
        #expect(events.count >= 30)
        let userMessages = events.filter { $0["payload"]?["event"]?["type"]?.string == "user_message" }
        #expect(userMessages.count == 5)
        #expect(Set(userMessages.compactMap { $0["payload"]?["event"]?["data"]?["messageId"]?.string }) ==
                Set(["msg_10", "msg_routed_one", "msg_routed_burst", "msg_routed_clubhouse", "msg_routed_no_sender"]))
        for frame in events {
            let envelope = try JSONDecoder().decode(AnnexEnvelope.self, from: AnnexContract.encode(frame))
            #expect(envelope.type == "chat:event" && envelope.seq != nil && envelope.payload?["event"]?["sessionId"]?.string == "sess_live")
        }
        let replay = try AnnexContract.cases("replay.json")
        let frames = try replay.flatMap { $0["replies"].list }.map { try JSONDecoder().decode(AnnexEnvelope.self, from: AnnexContract.encode($0)) }
        let start = try #require(frames.first { $0.type == "replay:start" })
        #expect(start.epoch != nil && start.fromSeq != nil && start.replayUpperBound != nil && start.count == 1)
        #expect(frames.contains { $0.type == "chat:event" && $0.replayed == true && $0.seq != nil })
        #expect(frames.contains { $0.type == "replay:end" && $0.epoch != nil })
        #expect(frames.filter { $0.type == "replay:gap" }.allSatisfy { $0.epoch != nil && $0.lastSeq != nil && $0.oldestAvailable != nil })
    }

    /// The phone's `pty:*` frames are the desktop's, and every answer carries the id the phone routes it by.
    @Test func terminalFramesMatchTheDesktop() throws {
        var built = 0
        for item in try AnnexContract.cases("pty.json") {
            let name = item["name"]?.string ?? ""
            if let request = item["request"], let frame = Self.terminalFrame(from: request) {
                #expect(try JSONDecoder().decode(AnnexJSON.self, from: frame.encoded()) == request, "\(name)")
                built += 1
            }
            for reply in item["replies"].list {
                let envelope = try JSONDecoder().decode(AnnexEnvelope.self, from: AnnexContract.encode(reply))
                // A durable agent's exit also says it sleeps, for the agent list rather than the terminal.
                if envelope.type == "agent:status", name.hasPrefix("agent output") {
                    #expect(!AnnexTransport.isTerminalFrame(envelope) && envelope.payload?["status"]?.string == "sleeping")
                    continue
                }
                #expect(envelope.type.hasPrefix("pty:") || envelope.type == "error", "\(name)")
                if envelope.payload?["sessionId"] != nil || envelope.payload?["agentId"] != nil {
                    #expect(AnnexTerminalFrame.id(of: envelope) != nil, "\(name)")
                }
                // Shell output is never kept for replay; agent output is.
                if name.hasPrefix("shell output") { #expect(envelope.seq == nil) }
                if name.hasPrefix("agent output") { #expect(envelope.seq != nil) }
            }
        }
        #expect(built >= 12)
        let ack = try #require(try AnnexContract.cases("pty.json").first { $0["name"]?.string == "attach" }?["replies"].list.first)
        #expect(ack["payload"]?["outputSeq"]?.integer == 42)
        #expect(AnnexTerminalOutput.unseen("abc", outputSeq: 42, snapshotSeq: ack["payload"]?["outputSeq"]?.integer) == nil)
    }

    // MARK: Fixture → phone command

    /// The phone command a desktop request corresponds to. Nil for a request the phone can't build.
    static func kind(from r: AnnexJSON) -> AnnexCommand.Kind? {
        func s(_ key: String) -> String? { r[key]?.string }
        func b(_ key: String) -> Bool? { if case .bool(let v)? = r[key] { v } else { nil } }
        func strings(_ key: String) -> [String]? { r[key].map { Optional($0).list.compactMap(\.string) } }
        guard let type = s("type") else { return nil }
        switch type {
        case "chat.send":
            guard let agent = s("agentId"), let session = s("sessionId"), let text = s("text") else { return nil }
            return .send(agentID: agent, sessionID: session, text: text, delivery: s("delivery").flatMap(AnnexCommand.Delivery.init(rawValue:)) ?? .auto,
                         attachmentIDs: strings("attachmentIds") ?? [])
        case "chat.interrupt": return s("agentId").flatMap { a in s("sessionId").map { .interrupt(agentID: a, sessionID: $0) } }
        case "chat.queue.remove":
            guard let a = s("agentId"), let session = s("sessionId"), let ids = strings("messageIds") else { return nil }
            return .removeQueued(agentID: a, sessionID: session, messageIDs: ids)
        case "chat.permission":
            guard let a = s("agentId"), let session = s("sessionId"), let request = s("requestId"), let option = s("optionId") else { return nil }
            return .permission(agentID: a, sessionID: session, requestID: request, optionID: option)
        case "chat.question":
            guard let a = s("agentId"), let session = s("sessionId"), let request = s("requestId"), case .object(let answers)? = r["answers"] else { return nil }
            return .question(agentID: a, sessionID: session, requestID: request, answers: answers)
        case "chat.setModel":
            guard let a = s("agentId"), let session = s("sessionId"), let model = s("model") else { return nil }
            let effort: AnnexCommand.Effort? = switch r["effort"] { case .string(let v)?: .set(v); case .null?: .providerDefault; default: nil }
            return .setModel(agentID: a, sessionID: session, model: model, effort: effort)
        case "chat.setLevel":
            guard let a = s("agentId"), let session = s("sessionId"), let level = s("level") else { return nil }
            return .setLevel(agentID: a, sessionID: session, level: level)
        case "agent.start": return s("agentId").map { .start(agentID: $0, message: s("message"), resume: b("resume"), expectedProvider: s("expectedProvider"), expectedSessionID: s("expectedSessionId")) }
        case "agent.stop": return s("agentId").map { .stop(agentID: $0, waitForStopped: b("waitForStopped")) }
        case "agent.providerPreview":
            guard let agent = s("agentId"), let provider = s("provider") else { return nil }
            return .providerPreviewV2(agentID: agent, provider: provider, selection: .init())
        case "agent.providerChange":
            guard let agent = s("agentId"), let provider = s("provider"), let expectedState = s("expectedState") else { return nil }
            return .providerChangeV2(agentID: agent, provider: provider, selection: .init(), expectedState: expectedState)
        case "agent.spawn":
            guard let p = s("projectId"), let prompt = s("prompt") else { return nil }
            return .spawn(projectID: p, prompt: prompt, model: s("model"), orchestrator: s("orchestrator"))
        case "agent.create":
            guard let p = s("projectId"), let name = s("name"), let color = s("color") else { return nil }
            return .create(.init(projectID: p, name: name, color: color, orchestrator: s("orchestrator"), model: s("model"),
                                 useWorktree: b("useWorktree"), mcpIDs: strings("mcpIds"),
                                 branchName: s("branchName"), branchFrom: s("branchFrom"), folderName: s("folderName"),
                                 orchestration: orchestration(r["orchestration"]), access: s("access"),
                                 managedSelection: b("managed") == true ? (b("blank") == true ? .blank : s("templateId").map(AnnexAgentCreate.ManagedSelection.template)) : (b("managed") == false ? .plain : nil)))
        case "agent.update":
            guard let a = s("agentId") else { return nil }
            func clearable(_ key: String) -> AnnexAgentUpdate.Clearable? { switch r[key] { case .string(let v)?: .set(v); case .null?: .clear; default: nil } }
            let idle: AnnexAgentUpdate.IdleSleep? = switch r["idleSleep"] {
            case .string("inherit")?: .inherit
            case .string("never")?: .never
            case .integer(let m)?: .minutes(Int(m))
            default: nil
            }
            return .update(.init(agentID: a, name: s("name"), color: s("color"), emoji: clearable("emoji"), orchestrator: s("orchestrator"), model: s("model"),
                                 contextWindow: clearable("contextWindow"),
                                 runtime: s("runtime").flatMap(AnnexAgentUpdate.Runtime.init(rawValue:)),
                                 idleSleep: idle,
                                 orchestration: orchestration(r["orchestration"]), access: s("access")))
        case "project.setPinned": return s("projectId").flatMap { p in b("pinned").map { .setProjectPinned(projectID: p, pinned: $0) } }
        case "project.setInactive": return s("projectId").flatMap { p in b("inactive").map { .setProjectInactive(projectID: p, inactive: $0) } }
        case "helper.approve": return s("requestId").map { .helperApprove(requestID: $0, force: b("force") ?? false) }
        case "helper.decline": return s("requestId").map { .helperDecline(requestID: $0) }
        case "quick.dismiss": return s("projectId").flatMap { p in s("agentId").map { .dismissFinishedQuick(projectID: p, agentID: $0) } }
        case "quick.clear": return s("projectId").map { .clearFinishedQuick(projectID: $0) }
        case "dispatcher.setEnabled": return b("enabled").map { .setDispatcherEnabled($0) }
        case "dispatcher.update":
            let emoji: AnnexAgentUpdate.Clearable? = switch r["emoji"] { case .string(let v)?: .set(v); case .null?: .clear; default: nil }
            let personality = r["personality"].map { AnnexDispatcherUpdate.Personality(preset: $0["preset"]?.string, text: $0["text"]?.string) }
            return .updateDispatcher(.init(behavior: s("behavior"), name: s("name"), color: s("color"), emoji: emoji, personality: personality))
        case "dispatcher.setModels":
            if let on = b("byHand") { return .setDispatcherModels(.byHand(on)) }
            guard let role = s("role") else { return nil }
            func field(_ key: String) -> AnnexDispatcherModels.Field? { switch r[key] { case .string(let v)?: .set(v); case .null?: .cliDefault; default: nil } }
            return .setDispatcherModels(.pick(role: role, provider: s("provider"), model: s("model"), effort: field("effort"), contextWindow: field("contextWindow")))
        case "dispatcher.clearChat": return s("expectedState").map { .clearDispatcherChat(expectedState: $0) }
        case "dispatcher.forgetEverything": return s("expectedState").map { .forgetDispatcherEverything(expectedState: $0) }
        case "grant.answer": return s("requestId").flatMap { id in s("answer").flatMap(AnnexCommand.GrantAnswer.init(rawValue:)).map {
            .answerGrant(requestID: id, answer: $0, updateMode: s("updateMode").flatMap(AnnexUpdateMode.init(rawValue:)))
        } }
        case "app.update.request": return .requestAppUpdate
        case "app.update.check": return .checkAppUpdate
        case "app.update.cancel": return s("requestId").map { .cancelAppUpdate(requestID: $0) }
        default: return nil
        }
    }

    /// The phone's patch for a recorded `orchestration` object, or `null` for clear all.
    static func orchestration(_ value: AnnexJSON?) -> AnnexOrchestrationPatch? {
        guard let value else { return nil }
        if value == .null { return .clearAll }
        func field<T>(_ key: String, _ read: (AnnexJSON) -> T?) -> AnnexOrchestrationPatch.Field<T>? {
            guard let raw = value[key] else { return nil }
            return raw == .null ? .clear : read(raw).map { .set($0) }
        }
        return .init(orchestrate: field("orchestrate") { if case .bool(let v) = $0 { v } else { nil } }, access: field("access") { $0.string },
                     control: field("control") { $0.string }, maxHelpers: field("maxHelpers") { $0.int },
                     crossProjectHelpers: field("crossProjectHelpers") { if case .bool(let v) = $0 { v } else { nil } },
                     connectToDispatcher: field("connectToDispatcher") { if case .bool(let v) = $0 { v } else { nil } },
                     autoHelpers: field("autoHelpers") { if case .bool(let v) = $0 { v } else { nil } })
    }

    /// `agent.update` and `agent.create` fields the desktop retired and the phone no longer sends.
    static let retiredUpdateFields = ["persona", "clubhouseMode"]

    /// Every command with optional fields, including both managed-create selections.
    static func maximalCommands() -> [AnnexCommand] {
        let kinds: [AnnexCommand.Kind] = [
            .send(agentID: "a", sessionID: "s", text: "t", delivery: .queued, attachmentIDs: ["i"]),
            .interrupt(agentID: "a", sessionID: "s"),
            .removeQueued(agentID: "a", sessionID: "s", messageIDs: ["m"]),
            .permission(agentID: "a", sessionID: "s", requestID: "r", optionID: "o"),
            .question(agentID: "a", sessionID: "s", requestID: "r", answers: ["q": .array([.string("x")])]),
            .start(agentID: "a", message: "m", resume: true, expectedProvider: "o", expectedSessionID: "native"),
            .stop(agentID: "a", waitForStopped: true),
            .providerPreviewV2(agentID: "a", provider: "o", selection: .init()),
            .providerChangeV2(agentID: "a", provider: "o", selection: .init(), expectedState: "opaque"),
            .spawn(projectID: "p", prompt: "p", model: "m", orchestrator: "o"),
            .create(.init(projectID: "p", name: "n", color: "c", orchestrator: "o", model: "m", useWorktree: true,
                          mcpIDs: ["x"], branchName: "b", branchFrom: "main", folderName: "f", orchestration: .init(orchestrate: .set(true)))),
            .create(.init(projectID: "p", name: "n", color: "c", orchestrator: "o", model: "default", managedSelection: .blank)),
            .create(.init(projectID: "p", name: "n", color: "c", orchestrator: "o", model: "default", managedSelection: .template("t"))),
            .update(.init(agentID: "a", name: "n", color: "c", emoji: .clear, orchestrator: "o", model: "m", contextWindow: .clear, runtime: .chat,
                          idleSleep: .minutes(30), orchestration: .init(maxHelpers: .clear))),
            .setProjectPinned(projectID: "p", pinned: true),
            .setProjectInactive(projectID: "p", inactive: true),
            .dismissFinishedQuick(projectID: "p", agentID: "a"),
            .clearFinishedQuick(projectID: "p"),
            .helperApprove(requestID: "r", force: true),
            .helperDecline(requestID: "r"),
            .setModel(agentID: "a", sessionID: "s", model: "m", effort: .providerDefault),
            .setLevel(agentID: "a", sessionID: "s", level: "plan"),
            .setDispatcherEnabled(true),
            .updateDispatcher(.init(behavior: "light", name: "n", color: "c", emoji: .clear, personality: .init(preset: "custom", text: "t"))),
            .setDispatcherModels(.pick(role: "work", provider: "o", model: "m", effort: .cliDefault, contextWindow: .set("1m"))),
            .clearDispatcherChat(expectedState: "opaque"),
            .forgetDispatcherEverything(expectedState: "opaque"),
            .answerGrant(requestID: "grant_r", answer: .allowLasting),
            .requestAppUpdate,
            .checkAppUpdate,
            .cancelAppUpdate(requestID: "grant_r"),
        ]
        return kinds.map { AnnexCommand(commandID: "c", epoch: "e", kind: $0) }
    }

    static func terminalFrame(from r: AnnexJSON) -> AnnexTerminalFrame? {
        let p = r["payload"]
        func s(_ key: String) -> String? { p?[key]?.string }
        switch r["type"]?.string {
        case "pty:spawn-shell": return s("sessionId").flatMap { id in s("projectId").map { .spawnShell(sessionID: id, projectID: $0, agentID: s("agentId")) } }
        case "pty:input":
            guard let id = s("agentId"), let data = s("data"), !data.hasPrefix("<") else { return nil }
            return .input(id: id, data: data)
        case "pty:resize":
            guard let id = s("agentId"), let cols = p?["cols"]?.integer, let rows = p?["rows"]?.integer else { return nil }
            return .resize(id: id, cols: Int(cols), rows: Int(rows))
        case "pty:close": return s("sessionId").map { .close(sessionID: $0) }
        case "pty:attach": return s("agentId").map { .attach(agentID: $0) }
        default: return nil
        }
    }
}

extension AnnexJSON {
    var optionalKeys: Set<String> { Optional(self).keys }
}
