import SwiftUI
import ClubhouseTransport

/// An agent's managed hooks: their review state, the complete plan as plain text, and the decisions on that exact plan.
/// Everything from the computer is drawn with verbatim `Text`; no markup, link, script or preview is ever built from it.
struct CompanionManagedHooksView: View {
    let store: CompanionStore
    let target: CompanionTarget
    @Environment(\.companionPalette) private var palette
    @State private var hooks = CompanionManagedHooksState()
    @State private var loaded = false
    @State private var unsupported = false
    @State private var message: Message?
    @State private var work: Work?
    @State private var reviewTask: Task<Void, Never>?
    @State private var approving: CompanionManagedHookPin?
    @State private var confirmsApproval = false

    private struct Message: Equatable { var key: CompanionManagedHookStatus.Key?; var text: String }
    private struct Work: Equatable { var key: CompanionManagedHookStatus.Key?; var label: String; var progress: Double? }

    private var isConnected: Bool { store.hostMetadata(for: target)?.connection.canOperate == true }

    var body: some View {
        List {
            if unsupported {
                ContentUnavailableView("Hook review unavailable", systemImage: "checkmark.shield",
                                       description: Text(CompanionManagedHookError.unsupported.localizedDescription))
                    .accessibilityIdentifier("managed-hooks-unavailable")
            } else {
                Section {
                    if let message, message.key == nil { messageLabel(message.text) }
                    if !loaded, message == nil { ProgressView("Loading hooks…").frame(maxWidth: .infinity, minHeight: 44) }
                    if loaded, hooks.statuses.isEmpty { Text("This agent has no managed hooks.").foregroundStyle(Color(palette.secondaryLabel)) }
                    action("Refresh", systemImage: "arrow.clockwise", id: "managed-hooks-refresh", enabled: work == nil) {
                        record(.refresh)
                        Task { await refresh() }
                    }
                } footer: {
                    Text("Hooks run on the computer only after you approve their complete plan. The computer also requires verified confinement for the provider.")
                }
                ForEach(hooks.statuses) { status in
                    statusSection(status)
                    if let inspected = hooks.inspection(for: status.key) {
                        CompanionManagedHookPlanSections(review: inspected.review)
                    }
                    decisionSection(status)
                }
            }
        }
        .navigationTitle("Managed hooks").navigationBarTitleDisplayMode(.inline)
        .companionTelemetryScreen(.agentSettings)
        .task(id: isConnected) { await refresh() }
        .task(id: hooks.inspected?.expiresAt) { await expire() }
        .onDisappear { reviewTask?.cancel() }
        .confirmationDialog("Approve this exact plan?", isPresented: $confirmsApproval, titleVisibility: .visible, presenting: approving) { pin in
            Button("Approve") { approve(pin) }
            Button("Cancel", role: .cancel) { record(.cancel) }
        } message: { pin in
            Text(verbatim: "\(pin.key.pluginID), \(pin.key.constituentKey)\nPlan \(pin.expectedDigest.prefix(12))…")
        }
    }

    // MARK: Status

    private func statusSection(_ status: CompanionManagedHookStatus) -> some View {
        Section {
            field("State", status.state.label)
            field("Registration", status.registration.label)
            field("Last run", status.lastInvocation.label)
            Label(status.reasonLabel, systemImage: status.isEligible ? "checkmark.shield" : "exclamationmark.shield")
                .font(.subheadline)
                .foregroundStyle(Color(status.isEligible ? palette.label : palette.error))
                .accessibilityIdentifier("managed-hook-reason-\(status.accessibilityKey)")
            CompanionManagedHookDigestRow(title: "Plan digest", digest: status.planDigest)
            action("Propose", for: status.key, systemImage: "square.and.pencil", id: "managed-hook-propose-\(status.accessibilityKey)",
                   hint: "Starts a new review of this hook's current plan.", enabled: canAct && status.canPropose) {
                hooks.clearInspection()
                run(.propose(status.key), label: "Proposing…")
            }
            action("Review full plan", for: status.key, systemImage: "doc.text.magnifyingglass", id: "managed-hook-review-\(status.accessibilityKey)",
                   hint: status.canReview ? "Loads and verifies every file before approval." : "Propose the plan first.",
                   enabled: canAct && status.canReview) { review(status) }
            if let work, work.key == status.key {
                ProgressView(value: work.progress) { Text(work.label) }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("managed-hook-progress")
            }
            if let message, message.key == status.key { messageLabel(message.text) }
        } header: { Text(verbatim: "\(status.key.pluginID) · \(status.key.constituentKey)").textCase(nil) }
    }

    private func decisionSection(_ status: CompanionManagedHookStatus) -> some View {
        let block = hooks.approvalBlock(for: status, now: Date())
        let key = status.accessibilityKey
        return Section {
            action("Approve", for: status.key, systemImage: "checkmark", id: "managed-hook-approve-\(key)",
                   hint: block?.message ?? "Approves the exact plan shown above.", enabled: canAct && block == nil) {
                approving = status.pin
                confirmsApproval = true
            }
            action("Deny", for: status.key, systemImage: "xmark", id: "managed-hook-deny-\(key)", enabled: canAct && status.canDeny) {
                record(.deny)
                decide(status) { .deny($0) }
            }
            action("Revoke", for: status.key, systemImage: "arrow.uturn.backward", id: "managed-hook-revoke-\(key)",
                   hint: "Withdraws an earlier approval.", enabled: canAct && status.canRevoke) {
                decide(status) { .revoke($0) }
            }
            action("Cancel review", for: status.key, systemImage: "stop", id: "managed-hook-cancel-\(key)", enabled: canAct && status.canCancel) {
                record(.cancel)
                decide(status) { .cancel($0) }
            }
        } header: {
            Text(verbatim: "Decision for \(status.key.constituentKey)").textCase(nil)
        } footer: {
            if let block, status.state != .approved { Text(block.message).accessibilityIdentifier("managed-hook-block-\(key)") }
        }
    }

    private func field(_ title: LocalizedStringKey, _ value: String) -> some View {
        LabeledContent(title) { Text(verbatim: value) }.accessibilityElement(children: .combine)
    }

    private func messageLabel(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.circle").font(.subheadline).foregroundStyle(Color(palette.error))
            .accessibilityIdentifier("managed-hooks-message")
    }

    private func action(_ title: LocalizedStringKey, for key: CompanionManagedHookStatus.Key? = nil,
                        systemImage: String, id: String, hint: String = "", enabled: Bool,
                        perform: @escaping () -> Void) -> some View {
        // The VoiceOver buttons rotor can jump here without reading either section header.
        let spokenTitle = key.map { Text("\(Text(title)), \(Text(verbatim: $0.pluginID)), \(Text(verbatim: $0.constituentKey))") } ?? Text(title)
        return Button(action: perform) {
            Label(title, systemImage: systemImage)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .disabled(!enabled)
        .accessibilityLabel(spokenTitle)
        .accessibilityHint(Text(verbatim: hint))
        .accessibilityIdentifier(id)
    }

    // MARK: Requests

    private var canAct: Bool { work == nil && isConnected }

    private func record(_ control: AnnexUIAction.Control) {
        AnnexTelemetry.shared.recordAction(screen: .agentSettings, control: control)
    }

    private func refresh() async {
        guard work == nil else { return }
        work = .init(key: nil, label: "")
        defer { work = nil }
        message = nil
        do { try await readStatuses() }
        catch is CancellationError {}
        catch { show(error, for: nil) }
    }

    private func readStatuses() async throws {
        guard case .statuses(let rows) = try await store.managedHooks(.status, target: target) else { throw CompanionManagedHookError.invalid }
        hooks.replace(rows)
        loaded = true
        unsupported = false
    }

    private func review(_ status: CompanionManagedHookStatus) {
        hooks.clearInspection()
        message = nil
        work = .init(key: status.key, label: "Loading the complete plan…", progress: 0)
        reviewTask = Task {
            defer { work = nil }
            do {
                let inspected = try await CompanionManagedHookInspector.inspect(status, progress: { work?.progress = $0 },
                    send: { try await store.managedHooks($0, target: target) })
                try Task.checkCancellation()
                hooks.accept(inspected)
            } catch is CancellationError {
                return
            } catch { await recover(from: error, key: status.key) }
        }
    }

    private func approve(_ pin: CompanionManagedHookPin) {
        record(.approve)
        do {
            // The plan confirmed must still be the plan on screen.
            guard canAct, hooks.inspection(for: pin.key)?.pin == pin else { throw CompanionManagedHookError.reviewRequired }
            run(try hooks.takeApproval(for: pin.key, now: Date()), label: "Approving…")
        } catch { show(error, for: pin.key) }
    }

    private func decide(_ status: CompanionManagedHookStatus, _ request: (CompanionManagedHookPin) -> CompanionManagedHookRequest) {
        guard let pin = status.pin else { return }
        hooks.clearInspection()
        run(request(pin), label: "Saving…")
    }

    /// Runs to its answer even if the page closes: a decision already sent can't be taken back by leaving.
    private func run(_ request: CompanionManagedHookRequest, label: String) {
        let key = request.key
        message = nil
        work = .init(key: key, label: label)
        Task {
            defer { work = nil }
            do {
                guard case .status(let row) = try await store.managedHooks(request, target: target) else { throw CompanionManagedHookError.invalid }
                hooks.replace(row)
            } catch { await recover(from: error, key: key) }
        }
    }

    /// A failed step always ends the inspection, then shows the computer's current state beside the reason.
    private func recover(from error: Error, key: CompanionManagedHookStatus.Key?) async {
        hooks.clearInspection()
        show(error, for: key)
        guard !unsupported else { return }
        do { try await readStatuses() } catch { return }
        if let key, !hooks.statuses.contains(where: { $0.key == key }) { message?.key = nil }
    }

    private func show(_ error: Error, for key: CompanionManagedHookStatus.Key?) {
        // Only a failed status read means the computer has no hook review; one hook's refusal stays on its row.
        if key == nil, error as? CompanionManagedHookError == .unsupported { unsupported = true; hooks = .init(); return }
        message = .init(key: key, text: error.localizedDescription)
    }

    private func expire() async {
        guard let inspected = hooks.inspected else { return }
        let wait = inspected.expiresAt.timeIntervalSinceNow
        if wait > 0 { do { try await Task.sleep(for: .seconds(wait)) } catch { return } }
        if hooks.dropExpiredInspection(now: Date()) {
            message = .init(key: inspected.pin.key, text: CompanionManagedHookError.expired.localizedDescription)
        }
    }
}

/// The complete verified review, in the order it was decided on the computer. Read-only text.
private struct CompanionManagedHookPlanSections: View {
    let review: CompanionManagedHookReview

    var body: some View {
        Section("Plan") {
            row("Provider", "\(review.plan.provider) / \(review.plan.runtime) / \(review.plan.platform)")
            row("Event", review.event)
            row("Cadence", review.cadence)
            row("Native event", review.nativeMapping ?? "None")
            row("Matches", review.matcher.summary)
            row("Provider matcher", review.projectedMatcher?.summary ?? "None")
            row("Source contract", review.sourceContract)
            row("Input", review.projectedInput)
            row("Output", review.projectedOutput)
            if review.plan.isBlocked { row("Projection", "Blocked by the computer") }
            CompanionManagedHookDigestRow(title: "Previous plan", digest: review.plan.previousDigest)
            CompanionManagedHookDigestRow(title: "Proposed plan", digest: review.plan.proposedDigest)
        }
        Section("Command") {
            CompanionManagedHookTextRows(title: "Command", text: review.command)
            ForEach(Array(review.args.enumerated()), id: \.offset) { index, argument in
                CompanionManagedHookTextRows(title: "Argument \(index + 1)", text: argument)
            }
            row("Interpreter", review.interpreter)
            row("Timeout", "\(review.timeoutSeconds) seconds")
            row("Runs", review.isAsynchronous ? "In the background" : "Before the agent continues")
            row("On failure", "Deny")
            row("Folder", review.cwd == "worktree" ? "Worktree" : "Plugin bundle")
            row("Environment names", list(review.envNames))
            row("Writable locations", list(review.writableBindings))
            row("Restrictions", list(review.restrictions))
        }
        ForEach(review.files) { file in
            Section {
                row("Size", CompanionContent.byteLabel(file.byteCount))
                row("Executable", file.isExecutable ? "Yes" : "No")
                CompanionManagedHookDigestRow(title: "SHA-256", digest: file.sha256)
                switch file.content {
                case .text(let text): CompanionManagedHookTextRows(title: "Contents", text: text)
                case .binary: Text("Binary file, \(file.byteCount) bytes. It can't be shown as text; its digest was verified.")
                }
            } header: { Text(verbatim: file.shownPath).textCase(nil) }
        }
        Section("Complete final plan") {
            CompanionManagedHookTextRows(title: "Final plan", text: review.plan.snapshot)
        }
    }

    private func list(_ values: [String]) -> String { values.isEmpty ? "None" : values.joined(separator: "\n") }

    private func row(_ title: LocalizedStringKey, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            Text(verbatim: value).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
        // The value must remain a separate selectable element for the Copy action.
        .accessibilityElement(children: .contain)
    }
}

private struct CompanionManagedHookDigestRow: View {
    let title: LocalizedStringKey
    let digest: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            Text(verbatim: digest ?? "None").font(.footnote.monospaced())
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
        .accessibilityElement(children: .contain)
    }
}

/// Complete text as lazy rows, so a long script stays responsive without being shortened.
private struct CompanionManagedHookTextRows: View {
    let title: LocalizedStringKey
    let text: CompanionManagedHookText

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            if text.revealedCount > 0 {
                Label("\(text.revealedCount) hidden or unusual characters are shown as codes.", systemImage: "exclamationmark.triangle")
                    .font(.footnote)
            }
        }
        .accessibilityElement(children: .combine)
        ForEach(text.segments) { segment in
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: segment.text.isEmpty ? " " : segment.text)
                    .font(.footnote.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if segment.continues { Text("Line continues").font(.caption).foregroundStyle(.secondary) }
            }
            .listRowSeparator(.hidden)
        }
    }
}

private extension CompanionManagedHookStatus {
    var accessibilityKey: String { "\(key.pluginID)-\(key.constituentKey)" }
    var reasonLabel: String {
        switch reason {
        case .confinementEvidenceUnavailable: "Unsupported: no verified confinement evidence for this provider"
        case .needsExactPlan: isEligible ? "Eligible: needs your approval of the exact plan" : "Unsupported for this provider and computer"
        }
    }
}

private extension CompanionManagedHookStatus.State {
    var label: String {
        switch self {
        case .unapproved: "Not approved"
        case .proposed: "Proposed"
        case .reviewed: "In review"
        case .approved: "Approved"
        case .denied: "Denied"
        case .revoked: "Revoked"
        case .retired: "Retired"
        case .stale: "Plan changed"
        case .expired: "Review expired"
        }
    }
}

private extension CompanionManagedHookStatus.Registration {
    var label: String {
        switch self {
        case .notRegistered: "Not registered"
        case .registered: "Registered"
        case .retired: "Retired"
        }
    }
}

private extension CompanionManagedHookStatus.Invocation {
    var label: String {
        switch self {
        case .never: "Never"
        case .notMatched: "Not matched"
        case .queued: "Queued"
        case .running: "Running"
        case .observed: "Completed"
        case .denied: "Denied"
        case .failed: "Failed"
        case .timedOut: "Timed out"
        case .malformed: "Unreadable result"
        case .cancelled: "Cancelled"
        case .cancellationPending: "Cancelling"
        }
    }
}
