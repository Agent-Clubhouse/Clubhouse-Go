import SwiftUI
import Framebriar
#if os(iOS)
import PhotosUI
import UIKit

/// The one feedback screen. It never captures the screen itself; a host (such as the shake shortcut)
/// may pass a screenshot it captured, which starts attached and included, and can be left out, removed,
/// replaced or edited. With no image it opens text-only. Report diagnostics, under `.on`, are captured once
/// when it opens. Nothing is saved or sent until the user taps Send. The source image and marks live only in
/// this view's memory, and only flattened bytes are sent: see `ScreenshotAttachment` for when edits become
/// final. All wording about what's included lives in `FeedbackDisclosure`.
public struct FeedbackView: View {
    private enum Phase: Equatable { case composing, saving, sending, finished(FeedbackDeliveryOutcome) }

    @Bindable private var model: FeedbackModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var notes = ""
    @State private var selection: PhotosPickerItem?
    @State private var attachment: ScreenshotAttachment?
    @State private var editing = false
    @State private var draft: FeedbackDraft?
    /// Preserve the tester's choice while telemetry is unavailable. The switch, summary and Send
    /// all use the same displayed result, even if telemetry changes between updates.
    @State private var logsRequested = true
    @State private var logs: FeedbackDisclosure.LogsControl?
    @State private var phase = Phase.composing
    @State private var error: String?
    @State private var loading = false
    @State private var noticesHeight: CGFloat = 0
    private let onClose: (@MainActor () -> Void)?
    private let reportDiagnostics: FeedbackReportDiagnostics?
    private let screenshotUnavailable: FeedbackScreenshotUnavailable?

    /// - Parameters:
    ///   - onClose: replaces the SwiftUI dismiss action, for a host that presents this from UIKit.
    ///   - reportDiagnostics: the mode for the first draft this view opens, and no other. If the enrollment
    ///     changes, its new draft uses the model's mode: to send `.on` again, present a new composer.
    ///   - screenshotUnavailable: why a capture the user expected isn't here, to say so. Leave nil if capture
    ///     is simply off. An `initialScreenshotPNG` that can't be used counts as `.failed`.
    public init(model: FeedbackModel, initialScreenshotPNG: Data? = nil, onClose: (@MainActor () -> Void)? = nil,
                reportDiagnostics: FeedbackReportDiagnostics? = nil, screenshotUnavailable: FeedbackScreenshotUnavailable? = nil) {
        self.model = model; self.onClose = onClose; self.reportDiagnostics = reportDiagnostics
        let valid = ShakeScreenshot.validatedAttachment(initialScreenshotPNG)
        _attachment = State(initialValue: valid.map { ScreenshotAttachment(png: $0, isCapture: true) })
        self.screenshotUnavailable = valid != nil ? nil : initialScreenshotPNG != nil ? .failed : screenshotUnavailable
    }

    /// For the harness: opens as if a picked image is still loading, which a real picker can't hold still for a test.
    func preparingImage() -> Self { var view = self; view._loading = State(initialValue: true); return view }

    private var sendBlock: FeedbackSendBlock? {
        FeedbackSendBlock.evaluate(status: model.status, notes: notes, hasScreenshot: attachment?.bytesToSend != nil, preparingImage: loading, saving: phase == .saving)
    }
    private func close() { if let onClose { onClose() } else { dismiss() } }

    private func refreshLogs() {
        guard let draft, phase == .composing else { return }
        let control = draft.logsControl(telemetry: model.telemetry, checked: logsRequested, dataClasses: model.logsDataClasses)
        if control != logs { logs = control }
    }

    public var body: some View {
        Group {
            switch phase {
            case .composing, .saving: composer
            case .sending: result(FeedbackDisclosure.sendingTitle, FeedbackDisclosure.sendingDetail, sending: true)
            case .finished(let outcome): result(FeedbackDisclosure.title(outcome), FeedbackDisclosure.detail(outcome), sending: false)
            }
        }
        .navigationTitle("Send feedback")
        .fullScreenCover(isPresented: $editing) {
            if let attachment {
                FeedbackScreenshotEditor(png: attachment.source, marks: attachment.marks, editsAreFinal: attachment.editsAreFinal, onDone: { flattened, marks in
                    // `selection` goes too, so nothing can reload a picked image over the edit.
                    self.attachment?.edit(image: flattened, marks: marks); selection = nil
                    editing = false
                }, onCancel: { editing = false })
                // A cover can take the composer's views out of the window, so the composer counts as open through this too.
                .onAppear { model.composerAppeared() }
                .onDisappear { model.composerDisappeared() }
            }
        }
        .toolbar {
            switch phase {
            case .composing, .saving:
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { close() }.feedbackBarAction().disabled(phase == .saving) }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Send") { send() }.feedbackBarAction().disabled(sendBlock != nil || draft == nil).accessibilityIdentifier("framebriar-send")
                }
            case .sending, .finished:
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { close() }.feedbackBarAction().accessibilityIdentifier("framebriar-done") }
            }
        }
        // A swipe must not throw away typed text or interrupt the local commit. Cancel stays explicit.
        .interactiveDismissDisabled(phase == .saving || (phase == .composing && (!notes.isEmpty || attachment?.hasEdits == true)))
        .onAppear {
            model.composerAppeared()
            if draft == nil { draft = model.openDraft(reportDiagnostics: reportDiagnostics) }
            refreshLogs()
        }
        .onDisappear { model.composerDisappeared() }
        .task { await model.update() }
        // Telemetry isn't observable. A 403 or disposal can stop it without any user interaction.
        .task(id: phase == .composing) {
            guard phase == .composing, model.telemetry != nil else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                refreshLogs()
            }
        }
    }

    /// Not at accessibility text sizes, or in a short window with room for little else once the keyboard is up,
    /// where it would cover most of the screen: it's the form's first section there.
    private var pinsIncluded: Bool { !typeSize.isAccessibilitySize && verticalSizeClass != .compact }

    /// What's about to go out, and the switch that changes it, wherever `composer` puts them.
    @ViewBuilder private var included: some View {
        if let draft, let logs {
            Text(draft.summary(notes: notes, hasScreenshot: attachment?.bytesToSend != nil, includeDiagnostics: logs.checked, screenshotLeftOut: attachment?.included == false))
                .font(.footnote).accessibilityIdentifier("framebriar-included")
            if logs.shown {
                Toggle(logs.label, isOn: Binding(get: { logs.checked }, set: {
                    logsRequested = $0
                    refreshLogs()
                }))
                .font(.footnote).disabled(!logs.enabled || phase == .saving)
                .accessibilityIdentifier("framebriar-diagnostics-switch")
                if let reason = logs.reason { Text(reason).font(.caption).accessibilityIdentifier("framebriar-logs-reason") }
            }
        }
    }

    private var pinnedNotices: some View {
        VStack(spacing: 0) {
            if let sendBlock {
                Text(FeedbackDisclosure.sendBlocked(sendBlock)).font(.caption).padding(.horizontal).padding(.vertical, 6)
                    .frame(maxWidth: .infinity).accessibilityIdentifier("framebriar-send-reason")
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red).padding(.horizontal).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading).accessibilityIdentifier("framebriar-error")
            }
        }
    }

    private var composer: some View {
        Form {
            // First, so it's on screen when the form opens, as the pinned version is.
            if !pinsIncluded { Section { included } }
            Section {
                Text(FeedbackDisclosure.notesPrompt).font(.caption)
                TextEditor(text: $notes).frame(minHeight: 100).accessibilityLabel("Feedback notes").accessibilityIdentifier("framebriar-notes")
                Text("\(notes.utf16.count) / 2000 characters").font(.caption)
            }
            Section {
                if loading { ProgressView("Preparing image…") }
                HStack {
                    PhotosPicker(attachment == nil ? "Add screenshot" : "Replace screenshot", selection: $selection, matching: .images)
                    Spacer()
                    if attachment != nil {
                        Button("Remove", role: .destructive) { selection = nil; attachment = nil }
                            .accessibilityIdentifier("framebriar-remove-attachment")
                    }
                }.buttonStyle(.borderless).disabled(phase == .saving)
                if attachment == nil, let screenshotUnavailable {
                    Text(FeedbackDisclosure.screenshotUnavailable(screenshotUnavailable)).font(.caption).accessibilityIdentifier("framebriar-screenshot-unavailable")
                }
                if let attachment, let image = UIImage(data: attachment.image) {
                    Toggle(FeedbackDisclosure.screenshotToggle, isOn: Binding(get: { self.attachment?.included ?? false }, set: { self.attachment?.included = $0 }))
                        .disabled(phase == .saving).accessibilityIdentifier("framebriar-screenshot-switch")
                    if !attachment.included {
                        Text(FeedbackDisclosure.screenshotLeftOutNote).font(.caption).accessibilityIdentifier("framebriar-screenshot-left-out-note")
                    } else {
                        if attachment.editsAreFinal {
                            Text(FeedbackDisclosure.editedImageFinalNote).font(.caption).accessibilityIdentifier("framebriar-edited-final-note")
                        } else if attachment.hasEdits {
                            Text(FeedbackDisclosure.editedImageNote).font(.caption).accessibilityIdentifier("framebriar-edited-note")
                        } else if attachment.isCapture {
                            Text(FeedbackDisclosure.capturedScreenNote).font(.caption).accessibilityIdentifier("framebriar-captured-screen-note")
                        }
                        Text(FeedbackDisclosure.imageToolsHint).font(.caption)
                    }
                    attachmentRow(image, included: attachment.included)
                }
            }
            Section {
                DisclosureGroup("What this means") {
                    Text(FeedbackDisclosure.alwaysIncluded).font(.caption)
                    if let draft, let logs {
                        if let meaning = draft.diagnosticsMeaning { Text(meaning).font(.caption) }
                        ForEach(logs.explanation, id: \.self) { Text($0).font(.caption) }
                    }
                }
            }
        }
        // Pinned too: below an image, a row at the end of the form would be off screen when it appears.
        // A long message at an accessibility text size or in a short window scrolls inside its own bounded area, so it can't cover the form.
        .safeAreaInset(edge: .top) {
            if pinsIncluded {
                pinnedNotices.background(.bar)
            } else if sendBlock != nil || error != nil {
                ScrollView {
                    pinnedNotices.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { noticesHeight = $0 }
                }
                .frame(height: min(noticesHeight, verticalSizeClass == .compact ? 60 : 200))
                .background(.bar)
            }
        }
        // Pinned, so what's about to go out stays in view however long the form gets. See `pinsIncluded`.
        .safeAreaInset(edge: .bottom) {
            if pinsIncluded, draft != nil {
                VStack(alignment: .leading, spacing: 4) { included }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal).padding(.vertical, 8).background(.bar)
            }
        }
        .task(id: selection) {
            // A nil selection (first appearance, or Remove) must not discard a pre-attached capture.
            guard let selected = selection else { return }
            // This task runs again when the composer reappears, so a finished selection can't stay: it would reload over an edit.
            loading = true; defer { loading = false; if !Task.isCancelled { selection = nil } }
            do {
                guard let data = try await selected.loadTransferable(type: Data.self) else { throw PhotoImport.Unusable() }
                // Decode/re-encode to strip source metadata. Only the displayed PNG can be submitted.
                attachment = ScreenshotAttachment(png: try PhotoImport.reviewablePNG(data)); error = nil
            } catch is PhotoImport.Unusable {
                if !Task.isCancelled { self.error = "Choose an image up to 8 MiB and 20 megapixels." }
            } catch { if !Task.isCancelled { self.error = "Could not read that image." } }
        }
    }

    /// The whole row opens the editor, because that's the frame assistive technology and UI tests see. A narrow
    /// thumbnail sits at its left, and on its own would leave the row's center doing nothing. A row that can't
    /// open it has no action, since any action makes it a button.
    @ViewBuilder private func attachmentRow(_ image: UIImage, included: Bool) -> some View {
        let row = Image(uiImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 260, alignment: .leading).opacity(included ? 1 : 0.35)
            .padding(.horizontal, 16).padding(.vertical, 12).contentShape(Rectangle())
            .listRowInsets(EdgeInsets())
            .gesture(TapGesture().onEnded { openEditor() })
            .accessibilityLabel("Attached screenshot").accessibilityIdentifier("framebriar-attachment")
        if canOpenEditor {
            row.accessibilityAddTraits(.isButton)
                .accessibilityAction { openEditor() }
                .accessibilityAction(named: "Zoom and mark up") { openEditor() }
        } else {
            row
        }
    }

    /// Only while composing and only for an image that's going out.
    private var canOpenEditor: Bool { phase == .composing && !loading && attachment?.included == true }
    private func openEditor() { if canOpenEditor { editing = true } }

    private func result(_ title: String, _ detail: String, sending: Bool) -> some View {
        Form {
            Section {
                if sending { ProgressView() }
                Text(title).font(.headline).accessibilityIdentifier("framebriar-result-title")
                Text(detail).accessibilityIdentifier("framebriar-result-detail")
            }
        }
    }

    private func send() {
        guard let draft, let logs, sendBlock == nil else { return }
        // The first Send tap ends reversibility, included or not, whatever then happens to the save.
        attachment?.endReversibility()
        phase = .saving; error = nil
        let notes = notes, png = attachment?.bytesToSend, include = logs.checked
        // Not tied to the view: closing the sheet after the commit must not cancel the attempt.
        Task {
            do {
                let report = try await model.save(draft, notes: notes, screenshotPNG: png, includeDiagnostics: include)
                phase = .sending
                phase = .finished(await model.deliver(report, includeDiagnostics: include))
            } catch {
                // Notes and image stay, and nothing is resent until the user taps Send. After an enrollment
                // change an image keeps its provenance, and diagnostics and the summary above follow the
                // model's mode, not this view's: an override doesn't carry across enrollments.
                let recovery = model.recovery(after: error, for: draft, carriesImage: attachment != nil)
                self.draft = recovery.draft
                self.error = recovery.notice
                phase = .composing
                refreshLogs()
            }
        }
    }
}

extension View {
    /// The one look for every action in the feedback screens' bars, so Cancel, Undo, Done and Send are peers.
    /// Apply it inside `disabled`, which it reads.
    func feedbackBarAction() -> some View { modifier(FeedbackBarAction()) }
}

/// The system's label colors for both tint and text, because a host's tint (black in dark mode) or foreground
/// style (a themed app) otherwise reaches the bar. An explicit style isn't dimmed for being disabled, so
/// that's done here, once.
private struct FeedbackBarAction: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        let color = Color(uiColor: isEnabled ? .label : .secondaryLabel)
        content.tint(color).foregroundStyle(color)
    }
}
#endif
