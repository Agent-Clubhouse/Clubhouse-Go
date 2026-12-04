import Foundation
import Testing
@testable import CompanionDomain
@testable import ClubhouseTransport

@Suite @MainActor struct ExecutionPolicyLiveTests {
    private func document(sandbox: String = "read-only", handle: String = "1") throws -> AnnexJSON {
        guard case .object(var raw)? = try ContractFixtures.json("execution-policy-v1.json")["view"]?["response"]?["body"],
              case .object(var metadata)? = raw["executionPolicy"],
              case .object(var settings)? = raw["settings"] else { throw AnnexTransportError.malformedResponse }
        raw["epoch"] = .string("epoch"); raw["agentId"] = .string("agent"); raw["projectId"] = .string("project")
        metadata["expectedState"] = .string(String(repeating: "0", count: 47) + handle)
        settings["sandbox"] = .object(["value": .string(sandbox), "editable": .string("sleeping")])
        raw["executionPolicy"] = .object(metadata); raw["settings"] = .object(settings)
        return .object(raw)
    }
    private func harness(receipts: Bool = true) async throws -> LiveServiceHarness {
        let raw = try document()
        let capability = try #require(ContractFixtures.json("command-receipts-v1.json")["capability"])
        return try await LiveServiceHarness.start { transport in
            await transport.addCommands(["agent.update"])
            await transport.setFeature("agentSettings", .object(["version": .integer(1)]))
            if receipts { await transport.setFeature("commandReceipts", capability) }
            await transport.setRead("agentSettings", raw)
        }
    }

    @Test func completedPolicyUpdateIsConfirmedByAFreshSettingsRead() async throws {
        let h = try await harness(); defer { h.stop() }
        let before = try await h.service.settings(for: h.target)
        let policy = try #require(before.executionPolicy)
        let current = try document(sandbox: "workspace-write", handle: "2")
        await h.transport.setRead("agentSettings", current)
        // The receipt is disposition/evidence, not a replacement for the fresh GET.
        let oldResult = try #require(try ContractFixtures.json("execution-policy-v1.json")["clear"]?["response"]?["body"]?["result"])
        await h.transport.enqueue(.completed(oldResult))
        let saved = try await h.service.updateSettings(.init(sandbox: .set("workspace-write"), expectedState: policy.expectedState,
            executionPolicyEpoch: policy.epoch), target: h.target, clientCommandID: "phone-policy")
        #expect(saved.executionPolicy?.sandbox.value == .workspaceWrite)
        #expect(saved.executionPolicy?.expectedState.hasSuffix("2") == true)
        let sent = try #require(await h.transport.executed.last)
        let fields = try JSONDecoder().decode(AnnexJSON.self, from: sent.encoded())
        #expect(sent.epoch == policy.epoch && fields["expectedState"] == .string(policy.expectedState))
        #expect(fields["sandbox"] == .string("workspace-write") && fields["approvalPolicy"] == nil)
    }

    @Test func capabilityAndOriginalFreshReadAreRequiredBeforeSendingAnAxis() async throws {
        for readFirst in [false, true] {
            let h = try await harness(receipts: false); defer { h.stop() }
            if readFirst { _ = try await h.service.settings(for: h.target) }
            await #expect(throws: CompanionServiceError.self) {
                try await h.service.updateSettings(.init(sandbox: .clear, expectedState: String(repeating: "0", count: 47) + "1",
                    executionPolicyEpoch: "epoch"), target: h.target, clientCommandID: "no-authority")
            }
            #expect(await h.transport.executed.isEmpty)
        }
        let h = try await harness(); defer { h.stop() }
        await #expect(throws: CompanionServiceError.self) {
            try await h.service.updateSettings(.init(sandbox: .clear, expectedState: String(repeating: "0", count: 47) + "1",
                executionPolicyEpoch: "epoch"), target: h.target, clientCommandID: "no-read")
        }
        #expect(await h.transport.executed.isEmpty)
    }

    @Test func stalePolicyRefusalIsReadableAndNeverAutomaticallyReposted() async throws {
        let h = try await harness(); defer { h.stop() }
        let loaded = try await h.service.settings(for: h.target)
        let policy = try #require(loaded.executionPolicy)
        await h.transport.enqueue(.rejected(code: "execution_policy_stale", message: "Read the original host agent settings again before changing execution policy."))
        do {
            _ = try await h.service.updateSettings(.init(approvalPolicy: .set("on-request"), expectedState: policy.expectedState,
                executionPolicyEpoch: policy.epoch), target: h.target, clientCommandID: "stale-policy")
            Issue.record("Expected a stale edit refusal")
        } catch {
            #expect(!error.localizedDescription.contains("execution_policy_stale"))
            #expect(!error.localizedDescription.isEmpty)
        }
        #expect(await h.transport.executed.count == 1)
    }
}

extension ExecutionPolicyLiveTests {
    @Test func anotherSettingsReadDoesNotSilentlyReplaceTheOriginalHandle() async throws {
        let h = try await harness(); defer { h.stop() }
        let first = try await h.service.settings(for: h.target)
        let original = try #require(first.executionPolicy)
        await h.transport.setRead("agentSettings", try document(handle: "2"))
        _ = try await h.service.settings(for: h.target)
        await h.transport.enqueue(.completed(.object([:])))
        _ = try await h.service.updateSettings(.init(sandbox: .set("workspace-write"), expectedState: original.expectedState,
            executionPolicyEpoch: original.epoch), target: h.target, clientCommandID: "original-policy-read")
        let command = try #require(await h.transport.executed.last)
        let fields = try JSONDecoder().decode(AnnexJSON.self, from: command.encoded())
        #expect(fields["expectedState"] == .string(original.expectedState))
        #expect(await h.transport.executed.count == 1)
    }
}

extension ExecutionPolicyLiveTests {
    @Test func aMissingOriginalRecoveryRecordCannotProveTheCommandWasRejected() async throws {
        let h = try await harness(); defer { h.stop() }
        do {
            _ = try await h.service.checkExecutionPolicyUpdate(target: h.target, clientCommandID: "unknown-original")
            Issue.record("Expected an unknown outcome")
        } catch CompanionServiceError.uncertain { }
        catch { Issue.record("Missing local evidence must preserve uncertainty: \(error)") }
        #expect(await h.transport.executed.isEmpty)
    }
}

extension ExecutionPolicyLiveTests {
    private func losePolicyReply(_ h: LiveServiceHarness, id: String = "lost-policy") async throws -> CompanionExecutionPolicy {
        let policy = try #require(try await h.service.settings(for: h.target).executionPolicy)
        await h.transport.enqueue(.thrown(.commandOutcomeUnknown(commandID: id)))
        do {
            _ = try await h.service.updateSettings(.init(sandbox: .set("workspace-write"), expectedState: policy.expectedState,
                executionPolicyEpoch: policy.epoch), target: h.target, clientCommandID: id)
            Issue.record("A lost POST reply cannot prove completion")
        } catch CompanionServiceError.uncertain { }
        return policy
    }
    @Test func recoveredCompletionUsesTheOriginalCommandAndAFreshReadWithoutReposting() async throws {
        let h = try await harness(); defer { h.stop() }
        let policy = try await losePolicyReply(h)
        await #expect(throws: CompanionServiceError.self) {
            try await h.service.updateSettings(.init(sandbox: .clear, expectedState: policy.expectedState,
                executionPolicyEpoch: policy.epoch), target: h.target, clientCommandID: "lost-policy")
        }
        await h.transport.setRead("agentSettings", try document(sandbox: "workspace-write", handle: "2"))
        await h.transport.enqueueRecovery(.completed(.object(["untrustedReceiptSettings": .bool(true)])))
        let current = try await h.service.checkExecutionPolicyUpdate(target: h.target, clientCommandID: "lost-policy")
        #expect(current.executionPolicy?.sandbox.value == .workspaceWrite)
        #expect(current.executionPolicy?.expectedState.hasSuffix("2") == true)
        let posts = await h.transport.executed, lookups = await h.transport.recovered
        #expect(posts.count == 1 && lookups.count == 1)
        #expect(try lookups.first?.encoded() == posts.first?.encoded(), "Recovery retains the exact original ID, epoch and payload")
    }
    @Test(arguments: [false, true])
    func aNoncompletedRecoveryNeverReadsSettingsAsProofOfSuccess(rejected: Bool) async throws {
        let h = try await harness(); defer { h.stop() }
        _ = try await losePolicyReply(h)
        let reads = await h.transport.readRoutes.filter { $0.name == "agentSettings" }.count
        await h.transport.enqueueRecovery(rejected ? .rejected(code: "execution_policy_stale", message: "Read policy again.") : .failed(message: "Partial effects remain unknown."))
        do {
            _ = try await h.service.checkExecutionPolicyUpdate(target: h.target, clientCommandID: "lost-policy")
            Issue.record("A refusal or failed receipt cannot complete the edit")
        } catch CompanionServiceError.rejected { #expect(rejected) }
        catch CompanionServiceError.uncertain { #expect(!rejected) }
        #expect(await h.transport.readRoutes.filter { $0.name == "agentSettings" }.count == reads)
        let postCount = await h.transport.executed.count, lookupCount = await h.transport.recovered.count
        #expect(postCount == 1 && lookupCount == 1)
    }
    @Test func aPendingLookupCanBeCheckedAgainWithoutAnotherPost() async throws {
        let h = try await harness(); defer { h.stop() }
        _ = try await losePolicyReply(h)
        await h.transport.enqueueRecovery(.thrown(.commandOutcomeUnknown(commandID: "lost-policy")))
        await #expect(throws: CompanionServiceError.self) {
            try await h.service.checkExecutionPolicyUpdate(target: h.target, clientCommandID: "lost-policy")
        }
        await h.transport.enqueueRecovery(.completed())
        _ = try await h.service.checkExecutionPolicyUpdate(target: h.target, clientCommandID: "lost-policy")
        let ids = await h.transport.recovered.map(\.commandID)
        let postCount = await h.transport.executed.count
        #expect(ids == ["lost-policy", "lost-policy"] && postCount == 1)
    }
    @Test(arguments: [false, true])
    func missingOrUnreadableFreshPolicyKeepsACompletedReceiptUnconfirmed(unreadable: Bool) async throws {
        let h = try await harness(); defer { h.stop() }
        _ = try await losePolicyReply(h)
        if unreadable { await h.transport.failRead("agentSettings", .malformedResponse) }
        else {
            guard case .object(var raw) = try document() else { throw AnnexTransportError.malformedResponse }
            raw["executionPolicy"] = nil
            await h.transport.setRead("agentSettings", .object(raw))
        }
        await h.transport.enqueueRecovery(.completed())
        do {
            _ = try await h.service.checkExecutionPolicyUpdate(target: h.target, clientCommandID: "lost-policy")
            Issue.record("A receipt alone cannot confirm the current policy")
        } catch CompanionServiceError.uncertain { }
        let postCount = await h.transport.executed.count, lookupCount = await h.transport.recovered.count
        #expect(postCount == 1 && lookupCount == 1)
    }
    @Test func replacementEpochBlocksRecoveryBeforeAnyLookup() async throws {
        let h = try await harness(); defer { h.stop() }
        _ = try await losePolicyReply(h)
        await h.transport.setEpoch("replacement")
        try await h.refreshCatalog()
        await #expect(throws: CompanionServiceError.self) {
            try await h.service.checkExecutionPolicyUpdate(target: h.target, clientCommandID: "lost-policy")
        }
        let lookups = await h.transport.recovered, postCount = await h.transport.executed.count
        #expect(lookups.isEmpty && postCount == 1)
    }
    @Test func replacementTransportDuringLookupCannotConfirmTheOldOwner() async throws {
        let h = try await harness(); defer { h.stop() }
        _ = try await losePolicyReply(h)
        await h.transport.enqueueRecovery(.heldCompleted(.object([:])))
        let lookup = Task { try await h.service.checkExecutionPolicyUpdate(target: h.target, clientCommandID: "lost-policy") }
        try await h.waitUntil { await h.transport.isCommandHeld("lost-policy") }
        await h.service.register(.init(host: try LiveServiceHarness.trustedHost(), alias: "Replacement", transport: h.transport))
        await h.transport.releaseCommand()
        do { _ = try await lookup.value; Issue.record("A replacement owner cannot confirm the old receipt") }
        catch CompanionServiceError.uncertain { }
        let postCount = await h.transport.executed.count, lookupCount = await h.transport.recovered.count
        #expect(postCount == 1 && lookupCount == 1)
    }
    @Test func aConsumedReadHandleCannotAuthorizeANewCommandAfterARefusal() async throws {
        let h = try await harness(); defer { h.stop() }
        let policy = try #require(try await h.service.settings(for: h.target).executionPolicy)
        await h.transport.enqueue(.rejected(code: "execution_policy_stale", message: "Reload."))
        for id in ["refused", "different-command"] {
            await #expect(throws: CompanionServiceError.self) {
                try await h.service.updateSettings(.init(sandbox: .clear, expectedState: policy.expectedState,
                    executionPolicyEpoch: policy.epoch), target: h.target, clientCommandID: id)
            }
        }
        #expect(await h.transport.executed.count == 1)
    }
}

extension ExecutionPolicyLiveTests {
    @Test func aReplacementOwnerAfterPostCannotConfirmTheOldPolicy() async throws {
        let h = try await harness(); defer { h.stop() }
        let policy = try #require(try await h.service.settings(for: h.target).executionPolicy)
        await h.transport.enqueue(.heldCompleted(.object([:])))
        let submit = Task {
            try await h.service.updateSettings(.init(sandbox: .set("workspace-write"), expectedState: policy.expectedState,
                executionPolicyEpoch: policy.epoch), target: h.target, clientCommandID: "held-policy")
        }
        try await h.waitUntil { await h.transport.isCommandHeld("held-policy") }
        await h.service.register(.init(host: try LiveServiceHarness.trustedHost(), alias: "Replacement", transport: h.transport))
        await h.transport.releaseCommand()
        do { _ = try await submit.value; Issue.record("A reply from the old owner cannot confirm the current desktop policy") }
        catch CompanionServiceError.uncertain { }
        let posts = await h.transport.executed, lookups = await h.transport.recovered
        #expect(posts.count == 1 && lookups.isEmpty)
    }
}
