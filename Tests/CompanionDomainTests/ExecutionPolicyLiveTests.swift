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
