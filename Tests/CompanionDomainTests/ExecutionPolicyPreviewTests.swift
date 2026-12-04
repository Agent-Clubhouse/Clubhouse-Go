import Foundation
import Testing
@testable import CompanionDomain

#if DEBUG
@Suite @MainActor struct ExecutionPolicyPreviewTests {
    @Test func previewModesRequireTheExplicitBaseLaunchFlag() {
        let flag = "--companion-preview-execution-policy"
        #expect(CompanionPreviewService.ExecutionPolicyPreview(arguments: []) == .disabled)
        #expect(CompanionPreviewService.ExecutionPolicyPreview(arguments: [flag + "-unknown"]) == .disabled)
        #expect(CompanionPreviewService.ExecutionPolicyPreview(arguments: [flag]) == .normal)
        #expect(CompanionPreviewService.ExecutionPolicyPreview(arguments: [flag, flag + "-unknown"]) == .unknown)
        #expect(CompanionPreviewService.ExecutionPolicyPreview(arguments: [flag, flag + "-stale", flag + "-unknown"]) == .stale)
    }
    @Test func theOrdinarySampleNeverOffersAnExecutionPolicyEdit() async throws {
        let sample = CompanionPreviewService(); sample.executionPolicyPreview = .disabled
        let settings = try await sample.settings(for: CompanionPreviewService.sleepingTarget)
        #expect(settings.executionPolicy == nil)
        await #expect(throws: CompanionServiceError.self) {
            try await sample.updateSettings(.init(sandbox: .clear), target: CompanionPreviewService.sleepingTarget, clientCommandID: "ordinary-sample")
        }
    }
    @Test func acceptedPreviewEditsKeepAxesIndependentAndClearOnlyExplicitOverrides() async throws {
        let sample = CompanionPreviewService(); sample.executionPolicyPreview = .normal
        let target = CompanionPreviewService.sleepingTarget
        var reported: CompanionHost?
        for await event in sample.events() {
            if case .hosts(let hosts) = event { reported = hosts.first { $0.id == target.hostID }; break }
        }
        #expect(reported?.controlEpoch == "preview-policy-epoch", "Synthetic read authority and settings use the same epoch")
        let before = try await sample.settings(for: target)
        let first = try #require(before.executionPolicy)
        #expect(first.sandbox.value == .readOnly && first.approvalPolicy.value == .onRequest)
        let changed = try await sample.updateSettings(.init(sandbox: .set("workspace-write")), target: target, clientCommandID: "set-sandbox")
        let current = try #require(changed.executionPolicy)
        #expect(current.sandbox.value == .workspaceWrite && current.approvalPolicy.value == .onRequest)
        #expect(current.expectedState != first.expectedState && changed.access?.value == .auto)
        // The demo saves each picker independently, just as the native Settings form does.
        let clearedSandbox = try await sample.updateSettings(.init(sandbox: .clear), target: target, clientCommandID: "clear-sandbox")
        #expect(clearedSandbox.executionPolicy?.sandbox.value == nil && clearedSandbox.executionPolicy?.approvalPolicy.value == .onRequest)
        let cleared = try await sample.updateSettings(.init(approvalPolicy: .clear), target: target, clientCommandID: "clear-approval")
        #expect(cleared.executionPolicy?.sandbox.value == nil && cleared.executionPolicy?.approvalPolicy.value == nil)
        #expect(cleared.resolvedOrchestrator == "codex-cli" && cleared.resolvedRuntime == "terminal")
        let approval = try await sample.updateSettings(.init(approvalPolicy: .set("never")), target: target, clientCommandID: "set-approval")
        #expect(approval.executionPolicy?.sandbox.value == nil && approval.executionPolicy?.approvalPolicy.value == .never)
    }
    @Test func stalePreviewRefusesTheEditAndReportsTheChangedDesktopValue() async throws {
        let sample = CompanionPreviewService(); sample.executionPolicyPreview = .stale
        let target = CompanionPreviewService.sleepingTarget
        _ = try await sample.settings(for: target)
        await #expect(throws: CompanionServiceError.self) {
            try await sample.updateSettings(.init(sandbox: .set("danger-full-access")), target: target, clientCommandID: "stale-edit")
        }
        let fresh = try await sample.settings(for: target)
        #expect(fresh.executionPolicy?.sandbox.value == .workspaceWrite)
    }
    @Test func unknownPreviewCanOnlyResolveTheOriginalIDAndConsumesItsReceiptOnce() async throws {
        let sample = CompanionPreviewService(); sample.executionPolicyPreview = .unknown
        let target = CompanionPreviewService.sleepingTarget
        _ = try await sample.settings(for: target)
        await #expect(throws: CompanionServiceError.self) {
            try await sample.updateSettings(.init(approvalPolicy: .set("untrusted")), target: target, clientCommandID: "original")
        }
        await #expect(throws: CompanionServiceError.self) {
            try await sample.checkExecutionPolicyUpdate(target: target, clientCommandID: "another")
        }
        let resolved = try await sample.checkExecutionPolicyUpdate(target: target, clientCommandID: "original")
        #expect(resolved.executionPolicy?.approvalPolicy.value == .untrusted)
        await #expect(throws: CompanionServiceError.self) {
            try await sample.checkExecutionPolicyUpdate(target: target, clientCommandID: "original")
        }
        let independent = CompanionPreviewService(); independent.executionPolicyPreview = .normal
        await #expect(throws: CompanionServiceError.self) {
            try await independent.checkExecutionPolicyUpdate(target: target, clientCommandID: "original")
        }
    }
}
#endif
