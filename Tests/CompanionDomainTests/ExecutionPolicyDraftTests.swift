import Testing
@testable import CompanionDomain

@Suite struct ExecutionPolicyDraftTests {
    private var policy: CompanionExecutionPolicy {
        .init(epoch: "original-epoch", expectedState: String(repeating: "a", count: 48), provider: "codex-cli", runtime: "terminal",
              sandbox: .init(value: .readOnly, editable: .sleeping), approvalPolicy: .init(value: .untrusted, editable: .sleeping))
    }
    @Test func aPolicyDraftKeepsTheOriginalReadAndOnlyChangedAxes() {
        let draft = CompanionExecutionPolicyDrafts(approvalPolicy: .clear)
        let change = draft.change(using: policy)
        #expect(change.sandbox == nil && change.approvalPolicy == .clear)
        #expect(change.expectedState == policy.expectedState && change.executionPolicyEpoch == policy.epoch)
        #expect(change.access == nil, "Execution policy never changes Access by implication")
        #expect(CompanionExecutionPolicyDrafts().change(using: policy).isEmpty)
    }
    @Test func aRefusedDraftNeedsReviewWhenTheOtherAxisChanges() {
        var draft = CompanionExecutionPolicyDrafts(sandbox: .set("workspace-write"))
        draft.requiresReview = true
        draft.approvalPolicy = .set("on-request")
        #expect(draft.needsConfirmation(using: policy))
        let change = draft.change(using: policy)
        #expect(change.sandbox == .set("workspace-write") && change.approvalPolicy == .set("on-request"))
    }
    @Test func resetWarningIsLimitedToActualOverrideResets() {
        let reset = CompanionExecutionPolicyDrafts(sandbox: .clear)
        let warning = reset.resetWarning(using: policy)
        #expect(warning?.contains("computer defaults") == true)
        #expect(warning?.contains("broader than the current value, up to full access") == true)
        #expect(CompanionExecutionPolicyDrafts(sandbox: .set("danger-full-access")).resetWarning(using: policy) == nil)
        var defaultPolicy = policy; defaultPolicy.sandbox.value = nil
        #expect(reset.resetWarning(using: defaultPolicy) == nil)
    }
    @Test func elevatedChoicesAndRemovingAnExplicitOverrideNeedConfirmation() {
        #expect(CompanionExecutionPolicyDrafts(sandbox: .set("danger-full-access")).needsConfirmation(using: policy))
        #expect(CompanionExecutionPolicyDrafts(approvalPolicy: .set("never")).needsConfirmation(using: policy))
        #expect(CompanionExecutionPolicyDrafts(sandbox: .clear).needsConfirmation(using: policy), "Default may inherit broader host settings")
        #expect(CompanionExecutionPolicyDrafts(approvalPolicy: .clear).needsConfirmation(using: policy))
        #expect(!CompanionExecutionPolicyDrafts(sandbox: .set("workspace-write")).needsConfirmation(using: policy))
        #expect(!CompanionExecutionPolicyDrafts(approvalPolicy: .set("on-request")).needsConfirmation(using: policy))
    }
}

extension ExecutionPolicyDraftTests {
    @Test func selectorsKeepTheUneditedAxisAndSeparateClearedDefaultsFromSavedValues() {
        let draft = CompanionExecutionPolicyDrafts(sandbox: .clear, approvalPolicy: .set("on-request"))
        #expect(draft.sandboxValue(current: .readOnly) == nil)
        #expect(draft.approvalValue(current: .untrusted) == .onRequest)
        let explicit = CompanionExecutionPolicyDrafts(sandbox: .set("workspace-write"), approvalPolicy: .clear)
        #expect(explicit.sandboxValue(current: .readOnly) == .workspaceWrite)
        #expect(explicit.approvalValue(current: .never) == nil)
        #expect(CompanionExecutionPolicyDrafts().sandboxValue(current: .workspaceWrite) == .workspaceWrite)
        #expect(CompanionExecutionPolicyDrafts().approvalValue(current: .onRequest) == .onRequest)
        var alreadyElevated = policy
        alreadyElevated.sandbox.value = .fullAccess; alreadyElevated.approvalPolicy.value = .never
        #expect(!CompanionExecutionPolicyDrafts(sandbox: .set("danger-full-access"), approvalPolicy: .set("never")).needsConfirmation(using: alreadyElevated))
        var defaults = policy; defaults.sandbox.value = nil; defaults.approvalPolicy.value = nil
        #expect(!CompanionExecutionPolicyDrafts(sandbox: .clear, approvalPolicy: .clear).needsConfirmation(using: defaults))
        #expect(CompanionExecutionPolicyDrafts(approvalPolicy: .clear).resetWarning(using: policy) != nil)
    }
}
