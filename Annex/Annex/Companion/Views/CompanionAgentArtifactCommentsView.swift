import SwiftUI
import ClubhouseTransport

/// Sends one comment or reply. The id is stable while the same text is being retried.
typealias CompanionArtifactCommentPost = @MainActor (String, CompanionArtifactCommentText) async throws -> Void

/// Floats over the artifact for a new comment.
struct CompanionArtifactCommentDraftCard: View {
    let anchor: CompanionArtifactAnchor
    let version: Int
    let candidates: [CompanionArtifactMentionCandidate]
    /// Nil when there is no Dispatcher to assign to.
    let assignLabel: String?
    let post: CompanionArtifactCommentPost
    let cancel: () -> Void

    var body: some View {
        CompanionArtifactCommentComposer(placeholder: "Add a comment", identifiers: .comment, candidates: candidates,
                                         place: .init(version: version, anchor: anchor), assignLabel: assignLabel,
                                         startsFocused: true, post: post, cancel: cancel) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("New comment").font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                Text("v\(version)").font(.caption).foregroundStyle(.secondary)
            }
            CompanionArtifactExcerpt(anchor: anchor)
        }
        .modifier(CompanionArtifactCardStyle(identifier: "artifact-comment-card"))
    }
}

/// One thread: the comment, every reply, and a place to answer.
struct CompanionArtifactThreadCard: View {
    let thread: CompanionArtifactThread
    let dispatcherName: String
    let candidates: [CompanionArtifactMentionCandidate]
    /// Which agents the last post didn't reach.
    let notice: String?
    let post: CompanionArtifactCommentPost
    let back: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button(action: back) { Image(systemName: "chevron.backward").frame(width: 44, height: 44) }
                    .accessibilityLabel("All comments").accessibilityIdentifier("artifact-thread-back")
                Text("Comment").font(.subheadline.weight(.semibold))
                Text("  v\(thread.version)").font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button(action: close) { Image(systemName: "xmark").frame(width: 44, height: 44) }
                    .accessibilityLabel("Close").accessibilityIdentifier("artifact-thread-close")
            }
            .buttonStyle(.plain).padding(.horizontal, 2)
            CompanionArtifactCommentComposer(placeholder: "Reply", identifiers: .reply, candidates: candidates,
                                             startsAtEnd: !thread.replies.isEmpty, contentRevision: thread.replies.count,
                                             post: post, cancel: {}) {
                CompanionArtifactExcerpt(anchor: thread.anchor)
                message(thread.author, thread.text, thread.createdAt)
                if thread.assignedToDispatcher {
                    Label("Assigned to \(dispatcherName)", systemImage: "checkmark.square")
                        .font(.caption).foregroundStyle(.secondary).padding(.leading, 34)
                }
                ForEach(thread.replies) { reply in
                    message(reply.author, reply.text, reply.createdAt)
                        .accessibilityIdentifier("artifact-reply-\(reply.author.kind.rawValue)")
                }
                if let notice {
                    Label { Text(verbatim: notice) } icon: { Image(systemName: "exclamationmark.circle") }
                        .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("artifact-delivery-notice")
                }
            }
        }
        .modifier(CompanionArtifactCardStyle(identifier: "artifact-thread-card"))
    }

    private func message(_ author: CompanionArtifactCommentAuthor, _ text: String, _ time: Int64) -> some View {
        HStack(alignment: .top, spacing: 8) {
            CompanionArtifactAuthorMark(author: author)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: author.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                    if let time = CompanionArtifactTime.text(time) { Text(time).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
                Text(verbatim: text).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Every thread on this artifact, newest activity first.
struct CompanionArtifactThreadsCard: View {
    let threads: [CompanionArtifactThread]
    let failed: Bool
    let open: (String) -> Void
    let retry: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text("Comments").font(.subheadline.weight(.semibold)).padding(.leading, 14)
                Spacer(minLength: 0)
                Button(action: close) { Image(systemName: "xmark").frame(width: 44, height: 44) }
                    .buttonStyle(.plain).accessibilityLabel("Close").accessibilityIdentifier("artifact-threads-close")
            }
            CompanionArtifactFittedScroll {
                VStack(alignment: .leading, spacing: 0) {
                    if failed {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Couldn’t load comments.").font(.subheadline).foregroundStyle(.secondary)
                            Button("Try again", action: retry).font(.subheadline.weight(.semibold)).frame(minHeight: 44)
                        }
                    } else if threads.isEmpty {
                        Text("No comments yet. Tap the add comment button, then tap part of the artifact.")
                            .font(.subheadline).foregroundStyle(.secondary).padding(.bottom, 6)
                    }
                    ForEach(threads) { thread in
                        Button { open(thread.id) } label: { row(thread) }
                            .buttonStyle(.plain).accessibilityIdentifier("artifact-thread-row")
                        if thread.id != threads.last?.id { Divider() }
                    }
                }
                .padding(.horizontal, 14).padding(.bottom, 8)
            }
        }
        .modifier(CompanionArtifactCardStyle(identifier: "artifact-threads-card"))
    }

    private func row(_ thread: CompanionArtifactThread) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: thread.text).font(.subheadline.weight(.medium)).lineLimit(2)
            if let excerpt = thread.anchor.excerpt {
                Text(verbatim: "“\(excerpt)”").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Text(verbatim: [thread.author.name, "v\(thread.version)", CompanionArtifactTime.text(thread.lastActivityAt),
                            replies(thread.replies.count)].compactMap(\.self).joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).padding(.vertical, 8)
        .contentShape(Rectangle())
    }
    private func replies(_ count: Int) -> String? { count == 0 ? nil : count == 1 ? "1 reply" : "\(count) replies" }
}

/// The text field, `@mention` list, Dispatcher checkbox and buttons shared by new comments and replies. `content` sits
/// above the field and scrolls with it, so a short screen still reaches the buttons.
private struct CompanionArtifactCommentComposer<Content: View>: View {
    struct Identifiers {
        let input, confirm, cancel: String
        static var comment: Self { .init(input: "artifact-comment-input", confirm: "artifact-comment-confirm", cancel: "artifact-comment-cancel") }
        static var reply: Self { .init(input: "artifact-reply-input", confirm: "artifact-reply-confirm", cancel: "artifact-reply-cancel") }
    }
    let placeholder: String
    let identifiers: Identifiers
    let candidates: [CompanionArtifactMentionCandidate]
    /// Where a new comment points. Nil for a reply.
    var place: CompanionArtifactCommentAttempt.Draft.Place?
    var assignLabel: String?
    var startsFocused = false
    var startsAtEnd = false
    var contentRevision = 0
    let post: CompanionArtifactCommentPost
    let cancel: () -> Void
    @ViewBuilder let content: Content

    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @FocusState private var focused: Bool
    @State private var text = ""
    @State private var selection: TextSelection?
    @State private var picked: [CompanionTarget] = []
    @State private var assigned = false
    @State private var posting = false
    @State private var postTask: Task<Void, Never>?
    @State private var failure: String?
    @State private var attempt: CompanionArtifactCommentAttempt?

    private static var inputRow: String { "input" }
    private var isNewComment: Bool { place != nil }
    private var showsActions: Bool { isNewComment || focused || !text.isEmpty || posting }

    private var caret: String.Index? {
        guard case .selection(let range)? = selection?.indices, range.upperBound <= text.endIndex,
              let caret = CompanionComposerSelection.capture(range, in: text) else { return nil }
        return caret.range(in: text).upperBound
    }
    private var query: CompanionArtifactMentionParser.Query? {
        focused && !posting ? CompanionArtifactMentionParser.query(in: text, caret: caret) : nil
    }

    var body: some View {
        let query = query
        let options = query.map { CompanionArtifactMentionParser.matches($0.text, in: candidates) } ?? []
        VStack(spacing: 0) {
            ScrollViewReader { scroll in
                CompanionArtifactFittedScroll(startsAtEnd: startsAtEnd) {
                    VStack(alignment: .leading, spacing: 10) {
                        content
                        VStack(alignment: .leading, spacing: 6) {
                            field
                            if let query, !options.isEmpty { picker(options, query: query) }
                        }
                        .id(Self.inputRow)
                        if let assignLabel, options.isEmpty, verticalSizeClass != .compact { assignment(assignLabel) }
                        if let failure {
                            Label(failure, systemImage: "exclamationmark.circle")
                                .font(.caption).foregroundStyle(.red).accessibilityIdentifier("artifact-comment-error")
                        } else if text.utf8.count > CompanionArtifactCommentText.maximumBytes {
                            Text("This comment is too long.").font(.caption).foregroundStyle(.red)
                        }
                    }
                    .padding(.horizontal, 14).padding(.top, isNewComment ? 12 : 2).padding(.bottom, 10)
                }
                .onChange(of: contentRevision) { withAnimation { scroll.scrollTo(Self.inputRow, anchor: .bottom) } }
                .onChange(of: focused) { if focused { scroll.scrollTo(Self.inputRow, anchor: .bottom) } }
                .onChange(of: options.map(\.id)) { if !options.isEmpty { scroll.scrollTo(Self.inputRow, anchor: .bottom) } }
            }
            // On a landscape phone there is only room for the names while one is being picked.
            if showsActions, options.isEmpty || verticalSizeClass != .compact { actions }
        }
        .onChange(of: text) { picked = CompanionArtifactMentionParser.prune(picked, for: text, candidates: candidates) }
        .onDisappear { postTask?.cancel() }
        .onAppear {
            // iOS 26 can place an initially nil selection inside the first grapheme on focus.
            if selection == nil { selection = TextSelection(insertionPoint: text.endIndex) }
            if startsFocused { focused = true }
        }
    }

    private var field: some View {
        TextField(placeholder, text: $text, selection: $selection, axis: .vertical)
            .font(.body).lineLimit(1...(verticalSizeClass == .compact ? 2 : 5)).focused($focused).disabled(posting)
            .padding(.horizontal, 11).padding(.vertical, 10).frame(minHeight: 44)
            .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 11))
            .accessibilityLabel(placeholder).accessibilityIdentifier(identifiers.input)
    }

    private func picker(_ options: [CompanionArtifactMentionCandidate], query: CompanionArtifactMentionParser.Query) -> some View {
        CompanionArtifactFittedScroll(limit: verticalSizeClass == .compact ? 92 : 168) {
            VStack(spacing: 0) {
                ForEach(options) { option in
                    Button { insert(option, for: query) } label: {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) { optionName(option).lineLimit(1); Spacer(minLength: 8); optionState(option) }
                            VStack(alignment: .leading, spacing: 2) { optionName(option); optionState(option) }
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, 11).padding(.vertical, 6).frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("artifact-mention-option-\(option.id.agentID)")
                    if option.id != options.last?.id { Divider().padding(.leading, 11) }
                }
            }
        }
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 11))
        .accessibilityElement(children: .contain).accessibilityIdentifier("artifact-mention-picker")
    }
    private func optionName(_ option: CompanionArtifactMentionCandidate) -> some View {
        Text("\(Text(verbatim: option.name).font(.subheadline.weight(.semibold)))  \(Text(verbatim: option.projectName).font(.caption).foregroundStyle(.secondary))")
    }
    private func optionState(_ option: CompanionArtifactMentionCandidate) -> some View {
        Label(option.isSleeping ? "Sleeping · Will wake" : "Awake", systemImage: option.isSleeping ? "moon.fill" : "circle.fill")
            .font(.caption).imageScale(.small).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func assignment(_ label: String) -> some View {
        Button { assigned.toggle() } label: {
            HStack(spacing: 8) {
                Image(systemName: assigned ? "checkmark.square.fill" : "square")
                    .foregroundStyle(assigned ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary)).font(.title3)
                Text(verbatim: label).font(.subheadline).multilineTextAlignment(.leading)
            }
            .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(posting)
        .accessibilityAddTraits(.isToggle).accessibilityValue(assigned ? "On" : "Off")
        .accessibilityIdentifier("artifact-assign-dispatcher")
    }

    private var actions: some View {
        Group {
            if verticalSizeClass == .compact {
                // One row, with the checkbox in it, is all that fits above a landscape keyboard.
                HStack(spacing: 10) {
                    if let assignLabel { assignment(assignLabel).lineLimit(1) }
                    Spacer(minLength: 0)
                    cancelButton.fixedSize()
                    confirmButton.fixedSize()
                }
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { Spacer(minLength: 0); cancelButton; confirmButton }
                    VStack(spacing: 8) { confirmButton; cancelButton }
                }
            }
        }
        .padding(.horizontal, 14).padding(.bottom, 10)
    }
    private var cancelButton: some View {
        Button("Cancel", role: .cancel) {
            text = ""; picked = []; failure = nil; attempt = nil
            focused = false
            cancel()
        }
        .buttonStyle(.bordered).buttonBorderShape(.capsule).frame(minHeight: 44)
        .disabled(posting).accessibilityIdentifier(identifiers.cancel)
    }
    private var confirmButton: some View {
        Button(action: confirm) {
            Text("Confirm").opacity(posting ? 0 : 1).overlay { if posting { ProgressView() } }
        }
        .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).frame(minHeight: 44)
        .disabled(posting || !CompanionArtifactCommentText.isValid(text)).accessibilityIdentifier(identifiers.confirm)
    }

    private func insert(_ option: CompanionArtifactMentionCandidate, for query: CompanionArtifactMentionParser.Query) {
        let result = CompanionArtifactMentionParser.insert(option.name, for: query, in: text)
        picked.append(option.id)
        text = result.text
        selection = TextSelection(insertionPoint: result.caret)
    }

    private func confirm() {
        guard !posting, CompanionArtifactCommentText.isValid(text) else { return }
        let current = CompanionArtifactCommentAttempt.next(
            for: .init(text: text, picked: picked, assigned: assigned && assignLabel != nil, place: place), after: attempt, candidates: candidates)
        attempt = current
        posting = true
        failure = nil
        postTask = Task {
            defer { posting = false; postTask = nil }
            do {
                try await post(current.id, current.body)
                text = ""; picked = []; attempt = nil
                selection = TextSelection(insertionPoint: text.endIndex)
                focused = false
            } catch {
                // Leaving the card isn't a failed post.
                guard !(error is CancellationError), !Task.isCancelled else { return }
                attempt = current.failed(with: error)
                failure = CompanionArtifactCommentFailure.message(for: error)
            }
        }
    }
}

/// As tall as its content until it runs out of room, then scrolls.
private struct CompanionArtifactFittedScroll<Content: View>: View {
    var startsAtEnd = false
    var limit: CGFloat?
    @ViewBuilder let content: Content
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var height: CGFloat = 60

    var body: some View {
        ScrollView {
            content.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(startsAtEnd ? .bottom : .top, for: .initialOffset)
        .frame(maxHeight: min(height, limit ?? (typeSize.isAccessibilitySize ? 460 : 320)))
    }
}

/// The quoted text only. The selector it came with is for the desktop and never shown.
private struct CompanionArtifactExcerpt: View {
    let anchor: CompanionArtifactAnchor
    var body: some View {
        if let excerpt = anchor.excerpt {
            Text(verbatim: "“\(excerpt)”").font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                .accessibilityIdentifier("artifact-comment-excerpt")
        }
    }
}

private struct CompanionArtifactAuthorMark: View {
    let author: CompanionArtifactCommentAuthor
    @ScaledMetric(relativeTo: .subheadline) private var side: CGFloat = 26
    var body: some View {
        Image(systemName: author.kind == .user ? "person.fill" : author.kind == .dispatcher ? "point.3.connected.trianglepath.dotted" : "sparkles")
            .font(.caption.weight(.semibold)).foregroundStyle(author.kind == .user ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
            .frame(width: min(side, 40), height: min(side, 40)).background(.quaternary, in: Circle())
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .accessibilityHidden(true)
    }
}

private struct CompanionArtifactCardStyle: ViewModifier {
    let identifier: String
    func body(content: Content) -> some View {
        content
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
            .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(.separator, lineWidth: 0.5) }
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .shadow(color: .black.opacity(0.14), radius: 14, y: 4)
            .frame(maxWidth: 440)
            .accessibilityElement(children: .contain).accessibilityIdentifier(identifier)
    }
}

private enum CompanionArtifactTime {
    /// Nil for a comment older than the desktop's timestamps.
    static func text(_ milliseconds: Int64) -> String? {
        guard milliseconds > 0 else { return nil }
        let date = Date(timeIntervalSince1970: Double(milliseconds) / 1000)
        return Date.now.timeIntervalSince(date) < 60 ? "Now" : date.formatted(.relative(presentation: .named))
    }
}
