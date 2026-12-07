#if DEBUG
import SwiftUI
import UIKit

/// A review surface for real shared components, with no connection to the user's runtime.
/// Launch with --companion-component-gallery. Gallery controls never persist preferences.
struct CompanionComponentGallery: View {
    enum Sample: String, CaseIterable, Identifiable {
        case chrome = "Chrome", idle = "Idle composer", working = "Working composer", sleeping = "Sleeping composer"
        case slash = "Slash menu", pending = "Pending decision", tools = "Tool cells", decisions = "Decision cells", markdown = "Code and table", messages = "Message cells"
        case context = "Context sheet", wake = "Wake sheet", details = "Details sheet", settings = "Settings sheet"
        case spawn = "New agent sheet", update = "Update sheet", project = "Project sheet", links = "Links sheet", review = "Decision review sheet", codeSheet = "Code sheet"
        var id: String { rawValue }
        var isSheet: Bool { Self.allCases.firstIndex(of: self)! >= Self.allCases.firstIndex(of: .context)! }
    }
    @State private var store = CompanionStore(service: CompanionGalleryService())
    @State private var memory = CompanionComposerMemory()
    @State private var expansion = CompanionTranscriptExpansion()
    @State private var ready = false
    @State private var variant = 0
    @State private var highContrast = false
    @State private var sample: Sample = .chrome
    @State private var showConfiguration = false
    @State private var showSampleSheet = false
    @State private var expanded = false
    @State private var review: CompanionComposerApprovalReviewSelection? = .init(target: CompanionGalleryData.target, approvalID: "sample-approval")
    @State private var chip = "All"
    private let target = CompanionGalleryData.target
    private var theme: CompanionDesktopTheme { CompanionGalleryThemes.all[variant / 4] }
    private var dark: Bool { variant % 4 >= 2 }
    private var largeText: Bool { variant % 2 == 1 }
    private var variantCount: Int { CompanionGalleryThemes.all.count * 4 }
    private var label: String { "\(theme.name) · \(dark ? "Dark" : "Light") · \(largeText ? "AX3" : "Large") · \(highContrast ? "High contrast" : "Standard contrast")" }
    private var agent: CompanionAgent {
        var agent = CompanionGalleryData.hosts().flatMap(\.allAgents).first { $0.id == target }!
        agent.name = "Sample agent"
        agent.status = sample == .sleeping ? .sleeping : sample == .working ? .working : sample == .pending ? .approval : .idle
        agent.isSleepingOnDesktop = sample == .sleeping
        agent.capabilities = sample == .sleeping ? [.chat, .wake] : [.chat, .steer, .cancel, .approve, .answer]
        agent.slashCommands = [.init(name: "sample", description: "Show the sample result", inputHint: nil), .init(name: "review", description: "Review sample components", inputHint: nil)]
        agent.capabilities.insert(.slashCommands)
        agent.turnStartedAt = nil
        return agent
    }

    var body: some View {
        NavigationStack {
            Group {
                if ready { sampleContent.id(sample) }
                else { ProgressView("Preparing sample components") }
            }
            .companionBackground()
            .navigationTitle(sample.rawValue)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Gallery settings", systemImage: "slider.horizontal.3") { showConfiguration = true }
                        .accessibilityIdentifier("gallery-settings")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Next component", systemImage: "square.stack") {
                        let index = Sample.allCases.firstIndex(of: sample)!
                        sample = Sample.allCases[(index + 1) % Sample.allCases.count]
                    }.accessibilityIdentifier("gallery-next-component")
                }
            }
            .safeAreaInset(edge: .bottom) { matrixControl }
            .sheet(isPresented: $showConfiguration) { configuration }
            .sheet(isPresented: $showSampleSheet) {
                sheetContent.companionTheme(theme)
                    .safeAreaInset(edge: .bottom) {
                        Button("Back to sample gallery") { showSampleSheet = false }
                            .font(.caption).buttonStyle(.bordered).dynamicTypeSize(.large)
                            .accessibilityIdentifier("gallery-dismiss-sheet")
                    }
            }
        }
        .companionTheme(theme)
        .preferredColorScheme(dark ? .dark : .light)
        .environment(\.colorScheme, dark ? .dark : .light)
        .background(CompanionGalleryContrast(high: highContrast))
        .dynamicTypeSize(largeText ? .accessibility3 : .large)
        .task {
            store.apply(.hosts(CompanionGalleryData.hosts()))
            await store.load(target)
            store.drafts[target] = "Sample message"
            ready = true
        }
        .onChange(of: sample) { _, value in
            memory = CompanionComposerMemory()
            store.apply(.hosts(CompanionGalleryData.hosts(status: agent.status)))
            store.drafts[target] = value == .slash ? "/" : "Sample message"
        }
    }

    private var matrixControl: some View {
        VStack(spacing: 4) {
            Text("SAMPLE DATA ONLY").font(.caption2.weight(.bold))
            Text(label).font(.caption2).multilineTextAlignment(.center)
                .accessibilityIdentifier("gallery-variant")
                .accessibilityValue("\(variant + 1)/\(variantCount)")
            CompanionGalleryContrastReading()
            HStack {
                Button("Reset matrix", systemImage: "arrow.counterclockwise") { variant = 0 }
                    .labelStyle(.iconOnly).accessibilityIdentifier("gallery-reset")
                Button("Next variant") { variant = (variant + 1) % variantCount }
                    .accessibilityIdentifier("gallery-next-variant")
                Toggle("High contrast", isOn: $highContrast).toggleStyle(.button)
                    .accessibilityIdentifier("gallery-high-contrast")
            }.font(.caption).buttonStyle(.bordered)
        }
        .padding(8).frame(maxWidth: .infinity).background(.bar)
        .dynamicTypeSize(.large)
    }

    @ViewBuilder private var sampleContent: some View {
        if sample.isSheet {
            VStack(spacing: 20) {
                Image(systemName: "rectangle.portrait.bottomhalf.inset.filled").font(.largeTitle)
                Text(sample.rawValue).font(.title2)
                Text("A real shared sheet, populated only by the in-memory sample desktop.")
                Button("Present sample sheet") { showSampleSheet = true }
                    .buttonStyle(.glassProminent).companionProminentLabel()
                    .accessibilityIdentifier("gallery-present-sheet")
            }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if [.idle, .working, .sleeping, .slash, .pending].contains(sample) {
            VStack {
                ScrollView {
                    CompanionRichText(text: "### Sample conversation\n\nThis is a fictional conversation for component review.", isStreaming: false).padding()
                    if sample == .pending {
                        CompanionConversationPendingDecisions(store: store, target: target, maximumHeight: 240, compactHeight: false, showInChat: { _ in })
                    }
                }
                composer
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    switch sample {
                    case .chrome: chrome
                    case .messages:
                        CompanionMessageView(message: .init(id: "sample-user", role: .user, text: "Please review the sample components."), canRetry: false, retry: {}, expansion: expansion)
                        CompanionMessageView(message: .init(id: "sample-assistant", role: .assistant, text: "The sample is ready for review."), canRetry: false, retry: {}, expansion: expansion)
                        CompanionMessageView(message: .init(id: "sample-system", role: .system, text: "Sample session started."), canRetry: false, retry: {}, expansion: expansion)
                    case .tools:
                        CompanionToolCard(tool: CompanionGalleryData.tools[0])
                        CompanionToolGroupCard(tools: CompanionGalleryData.tools, store: store, target: target)
                    case .decisions:
                        CompanionApprovalCard(approval: CompanionGalleryData.approval, canRespond: true) { _ in }
                        CompanionQuestionCard(question: CompanionGalleryData.question, canRespond: true) { _ in }
                    case .markdown:
                        CompanionRichText(text: "### Sample result\n\n```swift\nlet sample = \"Hello\"\nprint(sample)\n```\n\n| Component | State |\n| --- | --- |\n| Header | Ready |\n| Composer | Ready |", isStreaming: false)
                    default: EmptyView()
                    }
                }.padding()
            }
        }
    }

    private var chrome: some View {
        VStack(spacing: 18) {
            HStack {
                Button("Settings", systemImage: "gearshape") {}.labelStyle(.iconOnly).buttonStyle(.glass)
                Spacer()
                CompanionConversationIdentityButton(agent: agent, isExpanded: $expanded, accessibilityLabel: "Sample agent")
                Spacer()
                HStack(spacing: 0) {
                    CompanionContextRing(percent: 28, monochrome: true).frame(width: 44, height: 44)
                    Button("Actions", systemImage: "ellipsis") {}.labelStyle(.iconOnly).frame(width: 44, height: 44)
                }.companionToolbarCard()
            }
            CompanionChips(options: [("All", "All"), ("Working", "Working"), ("Needs you", "Needs you")], selection: $chip)
            ViewThatFits {
                HStack { buttonSamples }
                VStack { buttonSamples }
            }
            CompanionGlassBanner(systemImage: "wifi.slash", text: Text("Sample desktop reconnecting")) {
                Button("Retry") {}.buttonStyle(.bordered)
            }
            CompanionRichText(text: "**Sample reply**\n\nGlass floats above the theme’s content surfaces.", isStreaming: false)
                .frame(maxWidth: .infinity, alignment: .leading)
            composer
        }
    }

    @ViewBuilder private var buttonSamples: some View {
        Button("Primary") {}.buttonStyle(.glassProminent).companionProminentLabel()
        Button("Secondary") {}.buttonStyle(.bordered)
        Button("Disabled") {}.buttonStyle(.glass).disabled(true)
    }

    private var composer: some View {
        CompanionConversationComposer(store: store, agent: agent, memory: memory, focusRequests: 0,
            confirmCancel: .constant(false), dismissals: 0)
            .frame(minHeight: sample == .slash ? 240 : nil)
    }

    private var configuration: some View {
        NavigationStack {
            Form {
                Section("Sample configuration") {
                    Picker("Theme", selection: Binding(get: { variant / 4 }, set: { variant = $0 * 4 + variant % 4 })) {
                        ForEach(Array(CompanionGalleryThemes.all.enumerated()), id: \.offset) { index, theme in Text(theme.name).tag(index) }
                    }
                    Picker("Appearance", selection: Binding(get: { dark }, set: { variant = variant / 4 * 4 + ($0 ? 2 : 0) + variant % 2 })) {
                        Text("Light").tag(false); Text("Dark").tag(true)
                    }
                    Picker("Text size", selection: Binding(get: { largeText }, set: { variant = variant / 2 * 2 + ($0 ? 1 : 0) })) {
                        Text("Large").tag(false); Text("AX3").tag(true)
                    }
                    Toggle("High contrast", isOn: $highContrast)
                    Picker("Component", selection: $sample) { ForEach(Sample.allCases) { Text($0.rawValue).tag($0) } }
                }
                Section { Text("All names, messages and actions are fictional. Nothing is paired or saved.") }
            }
            .navigationTitle("Gallery settings")
            .companionSheetChrome(kind: .readOnly, onDismiss: { showConfiguration = false })
        }.dynamicTypeSize(.large)
    }

    @ViewBuilder private var sheetContent: some View {
        switch sample {
        case .context: CompanionConversationUsageSheet(store: store, target: target)
        case .wake: CompanionWakeSheet(store: store, project: CompanionGalleryData.project) { _, _, _ in }
        case .details: CompanionAgentDetailsSheet(store: store, target: target)
        case .settings: CompanionAgentSettingsSheet(store: store, target: target)
        case .spawn: CompanionSpawnSheet(store: store, initialProject: CompanionGalleryData.project)
        case .update: NavigationStack {
            CompanionAppUpdateView(store: store, hostID: target.hostID).companionSheetChrome(kind: .readOnly)
        }
        case .project: CompanionProjectInfoSheet(store: store, project: CompanionGalleryData.project)
        case .codeSheet: CompanionMarkdownBlockSheet(preview: CompanionMarkdownBlockPreview(.code(language: "swift", code: "let sample = \"Hello\"\nprint(sample)"))) { showSampleSheet = false }
        case .review: CompanionComposerApprovalReviewSheet(store: store, target: target, selection: $review)
        case .links: CompanionTerminalLinksSheet(links: [CompanionTerminalLink("https://example.com/sample")!]) { _ in }
        default: EmptyView()
        }
    }
}
private struct CompanionGalleryContrastReading: View {
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        Text("Rendered contrast: " + (contrast == .increased ? "high" : "standard"))
            .font(.caption2).accessibilityIdentifier("gallery-rendered-contrast")
    }
}

/// Drive the real UIKit contrast trait: SwiftUI's colorSchemeContrast is read-only.
private struct CompanionGalleryContrast: UIViewRepresentable {
    var high: Bool
    func makeUIView(context: Context) -> Anchor { Anchor() }
    func updateUIView(_ view: Anchor, context: Context) { view.high = high; view.apply() }
    final class Anchor: UIView {
        var high = false
        override func didMoveToWindow() { super.didMoveToWindow(); apply() }
        func apply() {
            let desired: UIAccessibilityContrast = high ? .high : .normal
            if let window, window.traitCollection.accessibilityContrast != desired {
                window.traitOverrides.accessibilityContrast = desired
            }
        }
    }
}
#endif
