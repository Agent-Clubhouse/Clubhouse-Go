#if DEBUG
import SwiftUI
import ClubhouseTransport

/// Sample-only entry points to the real sheet destinations. No pairing or personal store is created.
struct CompanionSheetChromeFixture: View {
    let store: CompanionStore
    let preferences: CompanionPreferences
    @State private var selected: Sample?

    private enum Sample: String, CaseIterable, Identifiable {
        case agentDetails, projectInfo, messageDispatcher, newAgent, arrangeProjects, machineChooser
        case context, archive, dispatcherRecovery, connectionDetails, file, code, links, fullEvent, permission, diagnostics, share
        var id: String { rawValue }
    }
    private let target = CompanionPreviewService.target
    private var project: CompanionProjectTarget { .init(hostID: target.hostID, projectID: target.projectID) }

    var body: some View {
        NavigationStack {
            List(Sample.allCases) { sample in
                Button(sample.rawValue) {
                    if sample == .diagnostics {
                        AnnexTelemetry.shared.setEnabled(true)
                        AnnexTelemetry.shared.record(.navigation)
                    }
                    selected = sample
                }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("sheet-fixture-" + sample.rawValue)
                    .disabled(store.agent(for: target) == nil)
            }
            .navigationTitle("Sample sheets")
            .companionBackground()
        }
        .companionTheme(CompanionPreviewService.appearanceTheme ?? .clubhouse)
        .task {
            store.start()
            await store.load(target)
        }
        .sheet(item: $selected) { sample in
            destination(sample).companionTheme(CompanionPreviewService.appearanceTheme ?? .clubhouse)
        }
    }

    @ViewBuilder private func destination(_ sample: Sample) -> some View {
        switch sample {
        case .agentDetails: CompanionAgentDetailsSheet(store: store, target: target)
        case .projectInfo: CompanionProjectInfoSheet(store: store, project: project)
        case .messageDispatcher:
            CompanionDispatcherLaunchSheet(desktops: store.hosts.compactMap(CompanionDispatcherDesktop.init(host:))) { _ in selected = nil }
        case .newAgent: CompanionSpawnSheet(store: store, initialProject: project)
        case .arrangeProjects: CompanionArrangeProjectsView(preferences: preferences, entries: store.projectEntries)
        case .machineChooser:
            CompanionProjectMachineChooser(store: store, project: project, selection: .all, action: .terminal) { _ in selected = nil }
        case .context: CompanionConversationUsageSheet(store: store, target: target)
        case .archive: CompanionArchiveView(store: store, target: target)
        case .dispatcherRecovery: CompanionDispatcherRecoveryView(store: store, target: target)
        case .connectionDetails:
            CompanionRecoveryStatusDetails(status: .init(connection: .offline, isLoading: false, requiresResync: false, error: nil)) { _ in }
        case .file:
            CompanionContentView(reference: .file("Sample.swift"), store: store, target: target, archiveRoots: nil, loaded: { _ in }) { selected = nil }
        case .code:
            CompanionMarkdownBlockSheet(preview: .init(.code(language: "swift", code: "let sample = true"))) { selected = nil }
        case .links: CompanionTerminalLinksSheet(links: [CompanionTerminalLink("https://example.com/sample")!]) { _ in }
        case .fullEvent:
            CompanionFullEventReview(reference: CompanionEventReference(event: .object([
                "sessionId": .string("sample-session"), "seq": .integer(1), "type": .string("tool_call")
            ]))!, target: target, store: store)
        case .permission:
            CompanionGrantReviewSheet(content: Text("Sample permission request").padding(), close: { selected = nil })
        case .diagnostics:
            NavigationStack { CompanionDiagnosticsView().companionSheetChrome(kind: .readOnly) }
        case .share:
            let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"32\" height=\"32\"><rect width=\"32\" height=\"32\" fill=\"blue\"/></svg>"
            if let artifact = try? CompanionArtifactExport(content: .init(kind: "image", name: "Sample.svg", mimeType: "image/svg+xml", bytes: Data(svg.utf8))) {
                CompanionArtifactShareView(artifact: artifact) { _ in selected = nil }
                    .companionSheetChrome(kind: .system, size: .compact)
            }
        }
    }
}
#endif
