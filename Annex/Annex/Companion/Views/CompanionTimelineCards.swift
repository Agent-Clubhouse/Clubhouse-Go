import SwiftUI
import ClubhouseTransport

private struct CompanionSenderResolverKey: EnvironmentKey {
    static let defaultValue = CompanionSenderResolver(agents: [])
}
extension EnvironmentValues {
    var companionSenderResolver: CompanionSenderResolver {
        get { self[CompanionSenderResolverKey.self] }
        set { self[CompanionSenderResolverKey.self] = newValue }
    }
}

/// Toggles a settled/transcript disclosure without implicit SwiftUI animation so its label
/// snaps immediately with the child `UIHostingController` resize instead of lagging its hit frame.
@MainActor private func toggleExpansionWithoutAnimation(_ expansion: CompanionPartExpansion, currentlyOpen: Bool) {
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) {
        expansion.open = !currentlyOpen
    }
}

/// Gives selectable text a fresh identity when it is respelled with canonically equal but different
/// scalars. SwiftUI's `Text` compares canonically and would keep the old bytes for selection (Refs #1287).
/// Appends and ordinary edits keep identity.
private struct CompanionExactTextIdentity<Value: CompanionExactComparable>: ViewModifier {
    let key: CompanionExactKey<Value>
    @State private var respellings = 0
    func body(content: Content) -> some View {
        content.id(respellings)
            .onChange(of: key) { old, new in
                if old.value == new.value { respellings &+= 1 }
            }
    }
}

extension View {
    func companionExactText<Value: CompanionExactComparable>(_ value: Value) -> some View {
        modifier(CompanionExactTextIdentity(key: CompanionExactKey(value: value)))
    }
}

/// The source behind a run of Markdown blocks. Blocks compare canonically, so this re-runs their views
/// when the source is respelled, and again when a deferred parse of it lands (Refs #1287).
struct CompanionExactSource: Equatable {
    var text = ""
    var pending = false
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.pending == rhs.pending && CompanionRawPath.sameUTF8(lhs.text, rhs.text)
    }
}

struct CompanionMessageView: View, Equatable {
    @Environment(\.companionPerformanceCounter) private var performanceCounter
    /// Closure-free action wiring so SwiftUI structural diffing sees unchanged rows as equal even before
    /// `AttributeGraph` constructs `EquatableView` descriptors (#1149, #1229).
    enum Actions: Equatable {
        case readOnly
        case live(store: CompanionStore, target: CompanionTarget, hasRemoveQueuedAction: Bool)
        static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case (.readOnly, .readOnly): return true
            case (.live(let ls, let lt, let lr), .live(let rs, let rt, let rr)):
                return ls === rs && lt == rt && lr == rr
            default: return false
            }
        }
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.message == rhs.message && lhs.message.hasRawEqualFileInputs(to: rhs.message)
            && lhs.slice == rhs.slice && lhs.canRetry == rhs.canRetry
            && lhs.canRemoveQueued == rhs.canRemoveQueued && lhs.actions == rhs.actions
            && lhs.expansion === rhs.expansion
    }
    let message: CompanionMessage
    var canRetry: Bool = false
    var canRemoveQueued = false
    var actions: Actions = .readOnly
    /// In the conversation, a long reply is shown a slice per row (#188); the archive shows it whole.
    var slice: CompanionMessageSlice?
    var expansion: CompanionTranscriptExpansion
    @Environment(\.companionPalette) private var palette
    @Environment(\.companionHostOffline) private var hostOffline

    /// Like the desktop: agent replies have no author label; your messages sit on the right with their source.
    var body: some View {
        let _ = performanceCounter?.redraw(.card)
        #if DEBUG
        let _ = CompanionConversationBuildProbe.recordMessage?(message.id)
        #endif
        AnnexTelemetry.shared.measurePerformance(.messageBody, messageCount: 1, textBytes: message.text.utf8.count) {
        Group {
            switch message.role {
            case .user:
                switch message.display {
                case .others(let parts): routedMessages(parts)
                case .you(let text): userMessage(text)
                }
            case .assistant:
                VStack(alignment: .leading, spacing: 10) {
                    if let subagentID = message.subagentID, slice?.index ?? 0 == 0 {
                        Label("Helper activity · \(subagentID)", systemImage: "person.crop.circle.badge.gearshape")
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Helper activity · \(subagentID)")
                            .accessibilityIdentifier("companion-subagent-\(message.id)")
                    }
                    richText
                    if (message.isStreaming || slice?.awaitingUpdate == true) && slice?.isLast != false && !hostOffline { ProgressView().controlSize(.small).accessibilityLabel("Responding") }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            case .system:
                VStack(alignment: .leading, spacing: 10) {
                    if slice?.index ?? 0 == 0 { Label("Activity", systemImage: "sparkle").font(.subheadline.weight(.semibold)) }
                    richText
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Copy message") { UIPasteboard.general.string = message.text }
        .environment(\.companionCopyMessage, .init(value: message.text))
        }
    }

    @ViewBuilder private var richText: some View {
        if let slice {
            CompanionSelectableMarkdown(blocks: slice.blocks, slice: .init(messageID: message.id, slice: slice),
                                        source: CompanionExactSource(text: message.text, pending: slice.awaitingUpdate))
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            CompanionRichText(text: message.text, isStreaming: message.isStreaming, messageID: "message:\(message.id)")
        }
    }

    /// A burst remains separate messages; only a part's open state is observed by its own view.
    private func routedMessages(_ parts: [CompanionRoutedMessagePart]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            CompanionSentPartsView(parts: parts, message: message, expansion: expansion)
            if !message.images.isEmpty { CompanionMessageImages(images: message.images) }
            deliveryStatus
            queueStatus
        }
        .multilineTextAlignment(.leading)
        .padding(.trailing, 40)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func userMessage(_ text: String) -> some View {
        VStack(alignment: .trailing, spacing: 6) {
            HStack(spacing: 6) {
                Text((["You"] + message.metaLabels).joined(separator: " · "))
                if let timestamp = message.timestamp { Text(timestamp, style: .time).foregroundStyle(.tertiary) }
            }
            .font(.caption).foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("companion-message-source")
            .companionTranscriptContextMenu { CompanionCopyMessageButton(text: message.text) }
            if !message.images.isEmpty { CompanionMessageImages(images: message.images) }
            if !text.isEmpty || message.images.isEmpty {
                Text(companionText: CompanionMarkdown.literal(text)).companionExactText(text).companionSelection()
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(Color(palette.tintSoft), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            deliveryStatus
            queueStatus
        }
        .multilineTextAlignment(.leading)
        .padding(.leading, 40)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    @ViewBuilder private var queueStatus: some View {
        if let state = message.queueState {
            VStack(alignment: .trailing, spacing: 8) {
                Label(queueLabel(state), systemImage: queueSymbol(state))
                    .font(.caption).foregroundStyle(.secondary)
                if state == .queued, case .live(let store, let target, true) = actions {
                    Button("Remove from queue", systemImage: "minus.circle") {
                        Task { await store.removeQueuedMessage(message.id, target: target) }
                    }
                    .font(.subheadline).disabled(!canRemoveQueued)
                }
            }
        }
    }

    @ViewBuilder private var deliveryStatus: some View {
        if let label = message.delivery.label {
            VStack(alignment: .leading, spacing: 5) {
                Label(label, systemImage: deliverySymbol).font(.caption.weight(.medium)).foregroundStyle(deliveryColor)
                switch message.delivery {
                case .failed(let detail):
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                    Button("Try sending again") {
                        if case .live(let store, let target, _) = actions {
                            Task { await store.retry(messageID: message.id, target: target) }
                        }
                    }
                    .font(.subheadline.weight(.semibold)).disabled(!canRetry)
                case .uncertain(let detail):
                    Text("\(detail) Refresh the conversation before sending this again to avoid running it twice.")
                        .font(.caption).foregroundStyle(.secondary)
                default: EmptyView()
                }
            }
        }
    }
    private var deliverySymbol: String {
        switch message.delivery {
        case .sending: "clock"
        case .uploading: "arrow.up.circle"
        case .accepted, .confirmed: "checkmark"
        case .failed: "exclamationmark.circle"
        case .uncertain: "questionmark.circle"
        }
    }
    private var deliveryColor: Color {
        switch message.delivery {
        case .failed: .red
        case .uncertain: .orange
        default: .secondary
        }
    }
    private func queueSymbol(_ state: CompanionMessage.QueueState) -> String {
        switch state {
        case .removed: "minus.circle"
        case .failed: "exclamationmark.circle"
        case .deliveryUnknown: "questionmark.circle"
        case .queued, .dispatching, .delivered, .submitted: "clock.arrow.circlepath"
        }
    }
    private func queueLabel(_ state: CompanionMessage.QueueState) -> String {
        switch state {
        case .queued: "Queued for the next turn"
        case .dispatching: "Sending to the agent"
        case .delivered: "Delivered to the agent"
        case .failed: "Not delivered"
        case .deliveryUnknown(durable: true): "Queue delivery unknown — refresh before sending again"
        case .deliveryUnknown(durable: false): "Queue delivery unknown (record not saved) — refresh before sending again"
        case .removed: "Removed from queue"
        case .submitted: "Follow-up submitted"
        }
    }
}

/// This is the only resolver subscriber. Assistant, system and own-message rows never read its environment.
private struct CompanionSentPartsView: View {
    let parts: [CompanionRoutedMessagePart]
    let message: CompanionMessage
    let expansion: CompanionTranscriptExpansion
    /// Raw UTF-8 bytes per routed part so canonically equal link targets (NFC vs NFD) update (#1229).
    private let rawPartTexts: [CompanionRawPath]
    @Environment(\.companionSenderResolver) private var senderResolver

    init(parts: [CompanionRoutedMessagePart], message: CompanionMessage, expansion: CompanionTranscriptExpansion) {
        self.parts = parts
        self.message = message
        self.expansion = expansion
        self.rawPartTexts = parts.map { CompanionRawPath($0.text) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                CompanionSentPartView(part: part, message: message, index: index,
                                      identity: senderResolver.avatarIdentity(for: part.sender),
                                      expansion: expansion.part(messageID: message.id, index: index))
            }
        }
    }
}

#if DEBUG
@MainActor enum CompanionRoutedLinkProbe {
    static var record: (@MainActor (_ key: String, _ urls: [String]) -> Void)?
}
#endif

/// The caption is a native button for long parts. Its body is constructed only while open.
struct CompanionSentPartView: View {
    let part: CompanionRoutedMessagePart
    let message: CompanionMessage
    let index: Int
    let identity: CompanionSenderIdentity?
    let expansion: CompanionPartExpansion
    /// Raw UTF-8 bytes of `part.text` so canonically equal link targets (NFC vs NFD) update (#1229).
    private let rawPartText: CompanionRawPath
    @Environment(\.companionPalette) private var palette

    init(part: CompanionRoutedMessagePart, message: CompanionMessage, index: Int,
         identity: CompanionSenderIdentity?, expansion: CompanionPartExpansion) {
        self.part = part
        self.message = message
        self.index = index
        self.identity = identity
        self.expansion = expansion
        self.rawPartText = CompanionRawPath(part.text)
    }

    private var name: String { identity?.name ?? part.sender?.name ?? (part.fromClubhouse ? "Clubhouse" : message.source == "group_project" ? "Group project" : "Another agent") }
    private var identifier: String { "companion-routed-\(message.id)-\(index)" }
    private var caption: String { part.caption(source: message.source, isSteered: message.isSteered, currentName: name) }
    private var longCaption: String { (["\(name) sent a long message"] + message.metaLabels).joined(separator: " · ") }
    private var hasLinks: Bool { CompanionMarkdown.literal(part.text).runs.contains { $0.link != nil } }

    var body: some View {
        let collapsible = CompanionTimelineFolding.canCollapse(part) && CompanionMessageRouting.isLongMessage(part.text)
        let open = expansion.isOpen(for: part.text)
        if part.fromClubhouse {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) { Text("Clubhouse"); timestamp }
                    .companionTranscriptContextMenu { CompanionCopyMessageButton(text: message.text) }
                Text(companionText: CompanionMarkdown.literal(part.text)).companionExactText(part.text)
                    .companionSelection()
            }
            .font(.caption).foregroundStyle(.secondary)
            .accessibilityElement(children: hasLinks ? .contain : .ignore)
            .accessibilityLabel(hasLinks ? "Clubhouse" : "Clubhouse: \(part.text)")
            .accessibilityValue(accessibilityMetadata.joined(separator: ", "))
            .accessibilityIdentifier(identifier)
            .environment(\.companionCopyMessage, .init(value: message.text))
        } else {
            HStack(alignment: .top, spacing: 8) {
                if let identity {
                    CompanionIdentityFace(name: identity.name, color: identity.color, emoji: identity.emoji,
                                          icon: identity.icon, size: 24, isQuick: identity.isQuick)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(name) avatar")
                        .accessibilityHidden(false)
                        .accessibilityIdentifier("companion-sender-avatar-\(message.id)-\(index)")
                }
                if collapsible {
                    VStack(alignment: .leading, spacing: 6) {
                        Button { toggleExpansionWithoutAnimation(expansion, currentlyOpen: open) } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(open ? caption : longCaption)
                                Image(systemName: open ? "chevron.down" : "chevron.right")
                                timestamp
                            }
                            .font(.caption).foregroundStyle(.secondary)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .transaction { $0.disablesAnimations = true }
                        .accessibilityLabel(open ? "\(name): \(part.text)" : "\(longCaption), collapsed")
                        .accessibilityValue(open ? (["Expanded"] + accessibilityMetadata).joined(separator: ", ") : "Collapsed")
                        .accessibilityHint(open ? "Collapse message" : "Expand message")
                        .accessibilityIdentifier(identifier)
                        .companionTranscriptContextMenu { CompanionCopyMessageButton(text: message.text) }
                        if open && !part.text.isEmpty {
                            bubble.accessibilityIdentifier("companion-routed-body-\(message.id)-\(index)")
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) { Text(caption); timestamp }
                            .font(.caption).foregroundStyle(.secondary)
                            .companionTranscriptContextMenu { CompanionCopyMessageButton(text: message.text) }
                        if !part.text.isEmpty { bubble }
                    }
                    .accessibilityElement(children: hasLinks ? .contain : .ignore)
                    .accessibilityLabel(hasLinks ? caption : "\(name): \(part.text)")
                    .accessibilityValue(accessibilityMetadata.joined(separator: ", "))
                    .accessibilityIdentifier(identifier)
                }
            }
        }
    }
    private var accessibilityMetadata: [String] {
        message.metaLabels + [message.timestamp?.formatted(date: .omitted, time: .shortened)].compactMap { $0 }
    }
    @ViewBuilder private var timestamp: some View {
        if let timestamp = message.timestamp { Text(timestamp, style: .time).foregroundStyle(.tertiary) }
    }
    private var bubble: some View {
        Group {
            if part.sender != nil { CompanionRichText(text: part.text, messageID: "routed:\(message.id):\(index)") }
            else {
                let literal = CompanionMarkdown.literal(part.text)
                #if DEBUG
                let _ = CompanionRoutedLinkProbe.record?("literal:\(message.id):\(index)", literal.runs.compactMap { $0.link?.absoluteString })
                #endif
                Text(companionText: literal).companionExactText(part.text).companionSelection()
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Color(palette.tintSoft), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .environment(\.companionCopyMessage, .init(value: message.text))
    }
}

extension CompanionTimelineEntry {
    /// Rows sit 22pt apart; slices of one reply sit as close as its blocks, or its list items when one is cut.
    var spacingBefore: CGFloat {
        guard case .slice(_, let slice) = self, slice.index > 0 else { return 22 }
        return slice.continuesBlock ? 6 : 12
    }
}

/// Native text remains selectable and accessible. Block Markdown (headings, lists, quotes, rules, GFM tables)
/// maps to SwiftUI views; fenced code and tables scroll horizontally instead of widening the conversation,
/// and open full screen when tapped.
struct CompanionRichText: View {
    let text: String
    var isStreaming = false
    var messageID: String?
    /// Raw UTF-8 bytes of `text` so canonically equal link targets (NFC vs NFD) update (#1229).
    private let rawText: CompanionRawPath
    init(text: String, isStreaming: Bool = false, messageID: String? = nil) {
        self.text = text
        self.isStreaming = isStreaming
        self.messageID = messageID
        self.rawText = CompanionRawPath(text)
    }
    var body: some View {
        let blocks = CompanionMarkdown.document(text, streaming: isStreaming, messageID: messageID).blocks
        #if DEBUG
        if let messageID, CompanionRoutedLinkProbe.record != nil {
            let urls = blocks.flatMap { block -> [String] in
                if case .paragraph(let attr) = block { return attr.runs.compactMap { $0.link?.absoluteString } }
                return []
            }
            CompanionRoutedLinkProbe.record?(messageID, urls)
        }
        #endif
        return CompanionSelectableMarkdown(blocks: blocks, source: CompanionExactSource(text: text))
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Keep the same SwiftUI layout and accessibility elements. Code, tables and rules
/// interrupt the selection surface, while headings, lists and quotes share one.
private struct CompanionSelectableMarkdown: View {
    let blocks: [CompanionMarkdownBlock]
    var slice: CompanionSelectionSlice?
    let source: CompanionExactSource

    private var groups: [Range<Int>] {
        var result: [Range<Int>] = []
        var start = 0
        for (index, block) in blocks.enumerated() {
            switch block {
            case .code, .table, .rule:
                if start < index { result.append(start..<index) }
                result.append(index..<(index + 1))
                start = index + 1
            default: break
            }
        }
        if start < blocks.count { result.append(start..<blocks.count) }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(groups, id: \.lowerBound) { group in
                switch blocks[group.lowerBound] {
                case .code, .table, .rule:
                    CompanionMarkdownBlockView(block: blocks[group.lowerBound], depth: 0, source: source)
                default:
                    CompanionMarkdownBlocks(blocks: Array(blocks[group]), depth: 0, source: source)
                        .companionSelection(slice: slice?.portion(group, total: blocks.count))
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct CompanionMarkdownBlocks: View {
    let blocks: [CompanionMarkdownBlock]
    let depth: Int
    var spacing: CGFloat = 12
    var source = CompanionExactSource()
    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                CompanionMarkdownBlockView(block: block, depth: depth, source: source)
            }
        }
        // Always as tall as its content (#1086). In the conversation SwiftUI can lay a reply out again offering the
        // height it measured. A stack splits an offered height into equal shares, even one that is enough in total,
        // which cut long list items to one line while paragraphs took the rest.
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct CompanionMarkdownBlockView: View {
    let block: CompanionMarkdownBlock
    let depth: Int
    var source = CompanionExactSource()
    // File previews mount blocks individually and keep their own selection policy.
    @ViewBuilder private func prose(_ text: AttributedString) -> some View {
        if source.text.isEmpty { Text(text).textSelection(.enabled) }
        else { Text(companionText: text) }
    }

    var body: some View {
        switch block {
        case .paragraph(let text):
            prose(text).companionExactText(text).frame(maxWidth: .infinity, alignment: .leading)
        case .heading(let level, let text):
            prose(text).font(Self.headingFont(level)).companionExactText(text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, level <= 2 ? 4 : 0)
                .accessibilityAddTraits(.isHeader)
        case .list(let list):
            CompanionMarkdownListView(list: list, depth: depth, source: source)
        case .quote(let blocks):
            CompanionMarkdownBlocks(blocks: blocks, depth: depth, spacing: 8, source: source)
                .foregroundStyle(.secondary)
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1.5).fill(Color.secondary.opacity(0.45)).frame(width: 3)
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Quote")
        case .rule:
            Divider().padding(.vertical, 4)
        case .code(let language, let code):
            CompanionCodeBlock(language: language, code: code)
        case .table(let table):
            CompanionMarkdownTableView(table: table, source: source)
        case .plain(let text):
            prose(AttributedString(text)).companionExactText(text).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    static func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: .title2.bold()
        case 2: .title3.bold()
        case 3: .headline
        default: .subheadline.bold()
        }
    }
}

struct CompanionMarkdownListView: View {
    let list: CompanionMarkdownList
    let depth: Int
    var source = CompanionExactSource()
    @ScaledMetric(relativeTo: .body) private var markerWidth: CGFloat = 20
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(list.items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    marker(index: index, item: item).frame(minWidth: markerWidth, alignment: .trailing)
                    CompanionMarkdownBlocks(blocks: item.blocks, depth: depth + 1, spacing: 6, source: source)
                }
            }
        }
    }

    @ViewBuilder private func marker(index: Int, item: CompanionMarkdownList.Item) -> some View {
        if let checkbox = item.checkbox {
            Image(systemName: checkbox == .checked ? "checkmark.square.fill" : "square")
                .foregroundStyle(checkbox == .checked ? Color.accentColor : .secondary)
                .accessibilityLabel(checkbox == .checked ? "Done" : "Not done")
        } else if let start = list.start {
            Text(companionText: AttributedString("\(start + index)."), marker: true).monospacedDigit().foregroundStyle(.secondary)
        } else {
            Text(companionText: AttributedString(["•", "◦", "▪"][depth % 3]), marker: true).foregroundStyle(.secondary).accessibilityHidden(true)
        }
    }
}

/// A GFM table that scrolls sideways when it is wide and grows to fit its rows. Long tables show their first rows,
/// then "Show all"; tap anywhere to open the whole table full screen.
struct CompanionMarkdownTableView: View {
    let table: CompanionMarkdownTable
    var source = CompanionExactSource()
    var body: some View {
        let shown = CompanionMarkdownInlineLimit.shownRows(table)
        CompanionMarkdownBlockFrame(preview: .init(.table(table)), caption: "Table · \(table.rows.count) \(table.rows.count == 1 ? "row" : "rows")",
                                    background: Color(.secondarySystemGroupedBackground).opacity(0.6),
                                    showAll: shown < table.rows.count ? "Show all \(table.rows.count) rows" : nil) {
            CompanionMarkdownTableGrid(table: table, rowLimit: shown)
        }
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.08)))
    }
}

/// Fenced code that scrolls sideways rather than wrapping. Long code shows its first lines, then "Show all";
/// tap anywhere to open the whole block full screen.
struct CompanionCodeBlock: View {
    let language: String?
    let code: String
    var body: some View {
        let (shown, hidden) = CompanionMarkdownInlineLimit.code(code)
        let highlighted = CompanionMarkdownCodeHighlight.attributedString(for: shown, language: language, budget: .inline)
        CompanionMarkdownBlockFrame(preview: .init(.code(language: language, code: code)), caption: language ?? "Code",
                                    background: Color(.tertiarySystemGroupedBackground),
                                    showAll: hidden > 0 ? "Show all \(CompanionMarkdownInlineLimit.codeLines + hidden) lines" : nil) {
            Text(highlighted).font(.system(.callout, design: .monospaced)).companionExactText(shown).fixedSize().padding(12)
        }
    }
}

struct CompanionToolCard: View, Equatable {
    @Environment(\.companionPerformanceCounter) private var performanceCounter
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.tool == rhs.tool && lhs.tool.hasRawEqualFileInputs(to: rhs.tool) && lhs.expansion === rhs.expansion
    }
    let tool: CompanionTool
    var expansion: CompanionPartExpansion = CompanionPartExpansion()
    @Environment(\.companionPalette) private var palette
    private var expanded: Bool { expansion.open ?? tool.outputOpenByDefault }
    var body: some View {
        let _ = performanceCounter?.redraw(.card)
        VStack(alignment: .leading, spacing: 10) {
            if tool.requiresAttention {
                header
                if tool.awaitsApproval { detail }
                else if let result = tool.output, !result.isEmpty {
                    Button { toggleExpansionWithoutAnimation(expansion, currentlyOpen: expanded) } label: { Label(expanded ? "Hide output" : "Show output", systemImage: expanded ? "chevron.up" : "chevron.down") }
                        .font(.caption)
                        .transaction { $0.disablesAnimations = true }
                        .accessibilityIdentifier("companion-tool-toggle-\(tool.id)")
                    if expanded { detail }
                    else { Text(tool.outputPreview).font(.caption.monospaced()).lineLimit(2).accessibilityIdentifier("companion-tool-preview-\(tool.id)") }
                }
            }
            else {
                Button { toggleExpansionWithoutAnimation(expansion, currentlyOpen: expanded) } label: {
                    HStack { header; Spacer(); Image(systemName: expanded ? "chevron.up" : "chevron.down") }
                }.buttonStyle(.plain)
                .transaction { $0.disablesAnimations = true }
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                .accessibilityHint(expanded ? "Hide tool details" : "Show tool details")
                if expanded { detail }
            }
        }
        .tint(.secondary)
        .padding(14)
        .background(Color(palette.card), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.primary.opacity(0.07)))
    }
    private var detail: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !tool.summary.isEmpty {
                Text(companionText: AttributedString(tool.summary)).font(.callout.monospaced())
                    .companionExactText(tool.summary).companionSelection()
            }
            output
            ForEach(tool.cutEvents) { reference in CompanionFullEventButton(reference: reference) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    @ViewBuilder private var output: some View {
        if let result = tool.output, !result.isEmpty {
            Text(companionText: AttributedString(result)).font(.callout.monospaced()).companionExactText(result).companionSelection()
                .accessibilityIdentifier("companion-tool-output-\(tool.id)")
        }
    }
    private var header: some View {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: symbol).foregroundStyle(color).padding(.top, 2)
                VStack(alignment: .leading, spacing: 4) {
                    CompanionToolTitle(tool: tool)
                    Text(tool.awaitsApproval ? "Waiting for approval" : (tool.exitCode.map { $0 != 0 } ?? false) ? "Failed (exit \(tool.exitCode ?? 0))" : tool.state == .running ? "Running" : tool.state == .completed ? "Completed" : "Failed")
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("companion-tool-status-\(tool.id)")
                    if !tool.summary.isEmpty { Text(tool.summary).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(2) }
                }
            }
    }
    private var symbol: String { tool.isFailure ? "exclamationmark.circle" : tool.state == .running ? "terminal" : tool.state == .completed ? "checkmark.circle" : "exclamationmark.circle" }
    private var color: Color { tool.isFailure ? Color(palette.error) : tool.state == .completed ? Color(palette.success) : Color(palette.tint) }
}

/// A tool's verb and what it acts on ("Read Sources/App.swift"), as the desktop labels tool rows.
/// Without a kind from the desktop, the tool's own title.
struct CompanionToolTitle: View {
    let tool: CompanionTool
    var body: some View {
        if let verb = tool.verb {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(verb).font(.subheadline.weight(.semibold))
                Text(tool.target).font(.subheadline).lineLimit(2)
            }
            .accessibilityElement(children: .combine)
        } else {
            Text(tool.name).font(.subheadline.weight(.semibold))
        }
    }
}

/// No child view, content link scan or Markdown parse exists until this row opens.
struct CompanionActivityCard: View, Equatable {
    @Environment(\.companionPerformanceCounter) private var performanceCounter
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.parts == rhs.parts
            && zip(lhs.parts, rhs.parts).allSatisfy { $0.hasRawEqualFileInputs(to: $1) }
            && lhs.expansion === rhs.expansion
    }
    let parts: [CompanionActivityPart]
    let expansion: CompanionTranscriptExpansion
    @Environment(\.companionSenderResolver) private var resolver
    @Environment(\.companionPalette) private var palette
    @Environment(\.companionHostOffline) private var hostOffline
    private var state: CompanionPartExpansion { expansion.state(key: "activity:\(parts.first?.id ?? "")") }
    var body: some View {
        let _ = performanceCounter?.redraw(.card)
        let open = state.open == true
        let avatars = open ? [] : CompanionActivityPart.avatars(parts, resolver: resolver)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                if !avatars.isEmpty {
                    HStack(spacing: 3) {
                        ForEach(avatars.prefix(3)) { avatar in
                            CompanionIdentityFace(name: avatar.identity.name, color: avatar.identity.color,
                                emoji: avatar.identity.emoji, icon: avatar.identity.icon, size: 24, isQuick: avatar.identity.isQuick)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("\(avatar.identity.name) avatar")
                                .accessibilityHidden(false)
                                .accessibilityIdentifier(avatar.id)
                        }
                        if avatars.count > 3 {
                            Text("+\(avatars.count - 3)").font(.caption)
                                .accessibilityLabel(avatars.dropFirst(3).map { "\($0.identity.name) avatar" }.joined(separator: ", "))
                        }
                    }
                }
                Button { toggleExpansionWithoutAnimation(state, currentlyOpen: open) } label: {
                    HStack(spacing: 8) {
                        if parts.contains(where: \.isRunning) && !hostOffline { ProgressView().controlSize(.small) }
                        else { Image(systemName: "ellipsis.bubble") }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(CompanionActivityPart.summary(parts)).font(.subheadline)
                            Text(senders).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: open ? "chevron.up" : "chevron.down").font(.caption)
                    }.companionDuoHitTarget()
                }
                .buttonStyle(.plain)
                .transaction { $0.disablesAnimations = true }
                .accessibilityValue(open ? "Expanded" : "Collapsed")
                .accessibilityHint(open ? "Hide activity" : "Show activity messages and tool calls")
                .accessibilityIdentifier("companion-activity-\(parts.first?.id ?? "")")
            }
            if open {
                ForEach(parts) { part in
                    switch part {
                    case .empty: EmptyView()
                    case .tool(let tool):
                        CompanionToolCard(tool: tool, expansion: expansion.state(key: "tool:\(tool.id)")).equatable()
                        CompanionContentLinks(references: CompanionContentReference.references(in: .tool(tool)))
                    case .routed(let message, let index):
                        CompanionRoutedFragmentView(message: message, index: index, expansion: expansion)
                    }
                }
            }
        }
        .padding(12)
        .background(Color(palette.card), in: RoundedRectangle(cornerRadius: 16))
    }
    private var senders: String {
        var names: [String] = []
        for part in parts {
            let name: String
            if case .routed(let message, let index) = part, case .others(let routed) = message.display {
                name = resolver.resolve(routed[index].sender)?.name ?? part.sender
            } else { name = part.sender }
            if !name.isEmpty && !names.contains(name) { names.append(name) }
        }
        return names.joined(separator: ", ")
    }
}

struct CompanionRoutedFragmentView: View {
    let message: CompanionMessage
    let index: Int
    let expansion: CompanionTranscriptExpansion
    /// Raw UTF-8 bytes of the rendered part so canonically equal link targets (NFC vs NFD) update (#1229).
    private let rawPartText: CompanionRawPath
    @Environment(\.companionSenderResolver) private var resolver
    init(message: CompanionMessage, index: Int, expansion: CompanionTranscriptExpansion) {
        self.message = message
        self.index = index
        self.expansion = expansion
        if case .others(let parts) = message.display, parts.indices.contains(index) {
            self.rawPartText = CompanionRawPath(parts[index].text)
        } else {
            self.rawPartText = CompanionRawPath(message.text)
        }
    }
    var body: some View {
        if case .others(let parts) = message.display, parts.indices.contains(index) {
            CompanionSentPartView(part: parts[index], message: message, index: index,
                                  identity: resolver.avatarIdentity(for: parts[index].sender),
                                  expansion: expansion.part(messageID: message.id, index: index))
            if index == 0 && !message.images.isEmpty { CompanionMessageImages(images: message.images) }
            if index == parts.count - 1 && message.queueState == .delivered {
                Text("Delivered to the agent").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// A run of read-only tool calls folded into one "Explored 3 files, 2 searches" row, expanded on tap.
/// Each call's content links stay reachable inside; previews open from the conversation, not from this row.
struct CompanionToolGroupCard: View, Equatable {
    @Environment(\.companionPerformanceCounter) private var performanceCounter
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.tools == rhs.tools
            && zip(lhs.tools, rhs.tools).allSatisfy { $0.hasRawEqualFileInputs(to: $1) }
            && lhs.store === rhs.store && lhs.target == rhs.target
    }
    let tools: [CompanionTool]
    @Bindable var store: CompanionStore
    let target: CompanionTarget
    @Environment(\.companionPalette) private var palette
    @Environment(\.companionHostOffline) private var hostOffline

    private var groupExpansion: CompanionPartExpansion {
        store.transcriptExpansion(for: target).state(key: "tools:\(tools.first?.id ?? "")")
    }
    private var expanded: Bool { groupExpansion.open == true }

    var body: some View {
        let _ = performanceCounter?.redraw(.card)
        VStack(alignment: .leading, spacing: 10) {
            Button { toggleExpansionWithoutAnimation(groupExpansion, currentlyOpen: expanded) } label: {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Color(palette.secondaryLabel))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(CompanionTimelineFolding.exploreLabel(tools)).font(.subheadline.weight(.semibold))
                            .accessibilityIdentifier("companion-explore-label")
                        Text(names).font(.caption).foregroundStyle(Color(palette.secondaryLabel)).lineLimit(1)
                    }
                    Spacer()
                    if isRunning && !hostOffline { ProgressView().controlSize(.small).accessibilityLabel("Running") }
                    Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption.weight(.semibold))
                        .foregroundStyle(Color(palette.secondaryLabel))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .transaction { $0.disablesAnimations = true }
            .accessibilityHint(expanded ? "Collapses the tool calls" : "Shows each tool call")
            .accessibilityIdentifier("companion-explore-group")
            if expanded {
                ForEach(tools) { tool in
                    CompanionToolCard(tool: tool, expansion: store.transcriptExpansion(for: target).state(key: "tool:\(tool.id)")).equatable()
                    CompanionContentLinks(references: CompanionContentReference.references(in: .tool(tool)))
                }
            }
        }
        .padding(14)
        .background(Color(palette.card), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var isRunning: Bool { tools.contains { $0.state == .running } }

    /// What was looked at, once each: file names rather than full paths.
    private var names: String {
        var seen: [String] = []
        for tool in tools {
            let name = tool.location.map { ($0 as NSString).lastPathComponent } ?? tool.name
            if !seen.contains(name) { seen.append(name) }
        }
        return seen.joined(separator: ", ")
    }
}

struct CompanionApprovalCard: View, Equatable {
    @Environment(\.companionPerformanceCounter) private var performanceCounter
    /// Stable value identity for the `respond` closure so settled approval cards short-circuit
    /// SwiftUI re-evaluation when inputs have not changed (Refs #1241).
    struct ActionSource: Hashable {
        var storeIdentity: ObjectIdentifier
        var target: CompanionTarget
    }
    let approval: CompanionApproval
    /// "1 of 3" when several approvals are waiting.
    var queuePosition: String?
    let canRespond: Bool
    /// The transcript is history only while the combined footer owns the decisions.
    var actionsArePinned = false
    /// The desktop takes lasting options ("Allow always") from the phone (`permissions.persistentApprovals`).
    var persistentApprovals = false
    /// External expansion state so open details persist across reloads and navigation (#1229).
    var expansion: CompanionPartExpansion? = nil
    var actionSource: ActionSource? = nil
    let respond: (CompanionApprovalOption) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard let left = lhs.actionSource, let right = rhs.actionSource else { return false }
        return left == right
            && lhs.approval == rhs.approval && lhs.approval.hasRawEqualFileInputs(to: rhs.approval)
            && lhs.queuePosition == rhs.queuePosition
            && lhs.canRespond == rhs.canRespond
            && lhs.actionsArePinned == rhs.actionsArePinned
            && lhs.persistentApprovals == rhs.persistentApprovals
            && lhs.expansion === rhs.expansion
    }
    @Environment(\.companionFullEventPresenter) private var fullEventPresenter
    private var canAllow: Bool { fullEventPresenter?.canApprove(approval) ?? !approval.isIncomplete }
    @State private var fallbackExpansion = CompanionPartExpansion()
    @Environment(\.companionPalette) private var palette

    private var detailsExpansion: CompanionPartExpansion { expansion ?? fallbackExpansion }

    var body: some View {
        let _ = performanceCounter?.redraw(.card)
        // Read expansion state directly in body so Observation tracks mutations on `.equatable()` cards (#1229).
        let isDetailsExpanded = detailsExpansion.open ?? false
        let showDetails = Binding<Bool>(
            get: { isDetailsExpanded },
            set: { detailsExpansion.open = $0 }
        )
        #if DEBUG
        let _ = CompanionConversationBuildProbe.recordApprovalCard?(approval.id)
        #endif
        let live = approval.resolution == .pending
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                // Like the desktop's dock: the request's title, with the warning colour on the icon only.
                Label {
                    Text(title)
                        .foregroundStyle(live ? Color.primary : Color(palette.warning))
                } icon: {
                    Image(systemName: "hand.raised.fill").foregroundStyle(Color(palette.warning))
                }
                .font(.headline)
                .accessibilityIdentifier("companion-approval-title")
                if live, let queuePosition {
                    Spacer(minLength: 8)
                    Text(queuePosition).font(.caption).foregroundStyle(.secondary).fixedSize()
                        .accessibilityLabel("Request \(queuePosition)")
                        .accessibilityIdentifier("companion-approval-position")
                }
            }
            if !live { Text(requestTitle).font(.subheadline.weight(.semibold)) }
            if let summary = approval.displaySummary {
                Text(CompanionTextLinks.onlyWebLinks(in: CompanionMarkdown.literal(summary)))
                    .font(.body).textSelection(.enabled).companionExactText(summary)
            }
            if let detail = approval.detail, !detail.isEmpty {
                DisclosureGroup(isExpanded: showDetails) {
                    ScrollView(.horizontal) {
                        Text(detail).font(.callout.monospaced()).textSelection(.enabled).companionExactText(detail).padding(.vertical, 8)
                    }
                } label: {
                    Text("Review details").companionDuoHitTarget()
                }.font(.subheadline)
            }
            if let reference = approval.eventReference, approval.isIncomplete || fullEventPresenter?.reason(approval) != nil {
                CompanionFullEventButton(reference: reference)
            }
            if let reason = fullEventPresenter?.reason(approval) ?? (approval.isIncomplete && !canAllow ? "Review the full request before allowing it, or deny it here." : nil) {
                Text(reason).font(.caption).foregroundStyle(.secondary)
            }
            if live {
                if actionsArePinned {
                    Label("Answer below", systemImage: "arrow.down").font(.subheadline).foregroundStyle(.secondary)
                } else {
                    CompanionApprovalActions(approval: approval, canRespond: canRespond, canAllow: canAllow,
                                             persistentApprovals: persistentApprovals, respond: respond)
                }
            } else if approval.resolution == .submitting {
                ProgressView("Sending decision…").font(.subheadline)
            }
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(palette.card), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .stroke(live ? Color(palette.warning).opacity(0.7) : Color(palette.separator), lineWidth: 1.5))
        .accessibilityElement(children: .contain)
    }
    /// The request's own title, else a readable label for the tool asking (#1196).
    private var requestTitle: String { approval.displayTitle }
    private var title: String {
        switch approval.resolution {
        case .pending: requestTitle
        case .submitting: "Sending your decision"
        case .allowed: "Allowed"
        case .denied: "Denied"
        case .expired: "Request expired"
        case .cancelled: "Request withdrawn"
        case .uncertain: "Decision delivery unknown — refresh to check"
        }
    }
}

/// Full review preserves option availability, persistent-choice confirmation, and allow gating.
struct CompanionApprovalActions: View {
    let approval: CompanionApproval
    let canRespond: Bool
    let canAllow: Bool
    let persistentApprovals: Bool
    let respond: (CompanionApprovalOption) -> Void
    @State private var confirming: CompanionApprovalOption?
    /// The bordered styles pad a label by about 7 points above and below. Inside the label, so the tap target grows
    /// with it; with room for a sheet that scales its content, every decision button renders at least 44 points tall.
    private static let minimumLabelHeight: CGFloat = 32

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack { decisionButtons }
                VStack(alignment: .leading) { decisionButtons }
            }
            persistentOptions
        }
        .disabled(!canRespond)
        .confirmationDialog(confirming.map { "\($0.label)?" } ?? "", isPresented: $confirming.isPresent(),
                            titleVisibility: .visible, presenting: confirming) { option in
            Button(option.label) { respond(option) }
        } message: { option in
            Text(option.kind == .allowSession
                 ? "The agent won't ask again for \(option.scope ?? "this") until the session ends."
                 : "The agent won't ask again for \(option.scope ?? "this"). You can change this on your computer.")
        }
    }
    private var primaryOptions: [CompanionApprovalOption] {
        approval.options.filter(\.isOneOff)
    }
    @ViewBuilder private var decisionButtons: some View {
        ForEach(primaryOptions) { option in
            if option.kind == .allowOnce {
                Button { respond(option) } label: {
                    Label(option.label, systemImage: "checkmark").frame(minHeight: Self.minimumLabelHeight)
                }
                .buttonStyle(.borderedProminent).companionProminentLabel().disabled(!canAllow)
            } else {
                Button(role: .destructive) { respond(option) } label: {
                    Label(option.label, systemImage: "xmark").frame(minHeight: Self.minimumLabelHeight)
                }
                .buttonStyle(.bordered)
            }
        }
        if approval.options.isEmpty {
            Text("Review this request on your computer.").font(.caption).foregroundStyle(.secondary)
        }
    }
    /// Options that change the agent's permissions for good ("Allow always"). The desktop lists them with the rest, numbered.
    /// Desktops that take them from a phone get secondary buttons; older ones show what to choose there.
    @ViewBuilder private var persistentOptions: some View {
        let persistent = approval.options.enumerated().filter { !$0.element.isOneOff }
        let answerable = persistent.filter { $0.element.isAnswerable(persistentApprovals: persistentApprovals) }
        if !answerable.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(answerable, id: \.element.id) { _, option in
                    Button {
                        choose(option)
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(option.label)
                            if let scope = option.scope { Text(scope).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1) }
                        }
                        .frame(minHeight: Self.minimumLabelHeight)
                    }
                    .buttonStyle(.bordered).font(.subheadline).disabled(option.allows && !canAllow)
                    .accessibilityIdentifier("companion-approval-option-\(option.id)")
                }
            }
            .disabled(!canRespond)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("companion-approval-persistent-actions")
        }
        let readOnly = persistent.filter { !$0.element.isAnswerable(persistentApprovals: persistentApprovals) }
        if !readOnly.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(readOnly, id: \.element.id) { index, option in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(index + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Text(option.label).font(.subheadline)
                        if let scope = option.scope { Text(scope).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1) }
                    }
                    .foregroundStyle(.secondary)
                    .accessibilityElement(children: .combine)
                    .accessibilityHint("Choose this on your computer")
                }
                Text("Choose this on your computer").font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("companion-approval-persistent")
        }
    }
    private func choose(_ option: CompanionApprovalOption) {
        if option.needsConfirmation { confirming = option } else { respond(option) }
    }
}

/// A voice call's card in the Dispatcher chat, as the desktop shows it: the call's title and its summary, or that the
/// summary is pending or couldn't be written. Display only. The desktop offers View transcript only on the computer
/// that ran the call, so this card has none (#1033).
struct CompanionVoiceCallCardView: View {
    @Environment(\.companionPerformanceCounter) private var performanceCounter
    let card: CompanionVoiceCallCard
    @Environment(\.companionPalette) private var palette
    var body: some View {
        let _ = performanceCounter?.redraw(.card)
        #if DEBUG
        let _ = CompanionConversationBuildProbe.recordVoiceCall?(card)
        #endif
        VStack(alignment: .leading, spacing: 4) {
            Text(card.title).font(.subheadline.weight(.medium))
                .accessibilityIdentifier("companion-voice-call-title")
            Text(card.text).font(.subheadline)
                .foregroundStyle(card.isWritten ? .secondary : .tertiary)
                .accessibilityIdentifier("companion-voice-call-summary")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(palette.card), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.primary.opacity(0.07)))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("companion-voice-call-card-\(card.callID)")
    }
}
