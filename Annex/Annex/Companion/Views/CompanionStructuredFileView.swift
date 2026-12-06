import SwiftUI

/// The source string is immutable. Formatting never replaces what Source and Copy expose.
struct CompanionStructuredFileView: View {
    let content: CompanionContent
    @State private var sourceMode = false
    @State private var json: CompanionJSONPreview?
    @State private var csv: CompanionCSVPreview?
    @State private var tokens: [CompanionSyntaxPreview.Token] = []
    @State private var error: String?
    @State private var loading = false
    @State private var prettyJSON = false
    private var source: String { content.text ?? "" }
    private var ext: String { (content.name as NSString).pathExtension.lowercased() }
    private var structured: Bool { ext == "json" || ext == "csv" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("File view", selection: $sourceMode) {
                Text("Preview").tag(false)
                Text("Source").tag(true)
            }.pickerStyle(.segmented).accessibilityIdentifier("companion-file-mode")
            if sourceMode {
                CompanionSourceReader(source: source)
            } else if loading {
                ProgressView("Preparing preview…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error {
                Text(error).foregroundStyle(.secondary)
                Button("Show Source") { sourceMode = true }
                Spacer(minLength: 0)
            } else if let json {
                Toggle("Pretty-printed text", isOn: $prettyJSON)
                if prettyJSON {
                    CompanionSourceReader(source: json.pretty)
                } else {
                    ScrollView {
                        CompanionJSONNodeView(node: json.root)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8)
                    }.accessibilityIdentifier("companion-json-tree")
                }
            } else if let csv {
                if csv.limited { Text("Table rendering limit reached. Source contains the complete received preview.").font(.caption).foregroundStyle(.secondary) }
                Text("Cells show up to 8 lines. Source preserves every received character.").font(.caption).foregroundStyle(.secondary)
                if csv.rows.isEmpty { Text("Empty CSV"); Spacer(minLength: 0) }
                else {
                    ScrollView([.horizontal, .vertical]) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(csv.rows.indices, id: \.self) { row in
                                HStack(alignment: .top, spacing: 0) {
                                    Text("\(row + 1)").foregroundStyle(.secondary).frame(width: 40, alignment: .trailing).padding(8).accessibilityHidden(true)
                                    ForEach(csv.rows[row].indices, id: \.self) { column in
                                        Text(csv.rows[row][column]).font(.callout.monospaced()).lineLimit(8).textSelection(.enabled)
                                            .frame(width: 160, alignment: .leading).padding(8)
                                            .accessibilityLabel("Row \(row + 1), column \(column + 1): \(csv.rows[row][column])")
                                    }
                                }
                                Divider()
                            }
                        }
                    }
                    .defaultScrollAnchor(.topLeading, for: .alignment)
                    .accessibilityIdentifier("companion-csv-table")
                }
            } else {
                CompanionSourceReader(source: source, tokens: tokens)
            }
            if content.truncated {
                Text("Partial preview from your computer. Source and Copy include only the received text.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Button(content.truncated ? "Copy partial source" : "Copy exact source", systemImage: "doc.on.doc") { UIPasteboard.general.string = source }
                .accessibilityIdentifier("companion-source-copy")
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .task(id: source) {
            loading = true; error = nil
            // A partial JSON/CSV document can look valid by accident. Never describe its structure as complete.
            guard !(structured && content.truncated) else {
                error = "Structured preview is unavailable for partial content. Use Source for the exact received text."
                sourceMode = true; loading = false; return
            }
            let source = source, ext = ext
            let worker = Task.detached(priority: .userInitiated) { () throws -> (CompanionJSONPreview?, CompanionCSVPreview?, [CompanionSyntaxPreview.Token]) in
                if ext == "json" { return (try .init(source, checkCancellation: { try Task.checkCancellation() }), nil, []) }
                if ext == "csv" { return (nil, try .init(source, checkCancellation: { try Task.checkCancellation() }), []) }
                return (nil, nil, try CompanionSyntaxPreview.tokens(source, checkCancellation: { try Task.checkCancellation() }))
            }
            do {
                let result = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                try Task.checkCancellation()
                json = result.0; csv = result.1; tokens = result.2
            } catch is CancellationError { return }
            catch { self.error = error.localizedDescription }
            loading = false
        }
    }
}

private struct CompanionJSONNodeView: View {
    let node: CompanionJSONPreview.Node
    @State private var expanded: Bool
    init(node: CompanionJSONPreview.Node) {
        self.node = node
        _expanded = State(initialValue: node.id == 1)
    }
    var body: some View {
        if let children = node.children {
            DisclosureGroup(isExpanded: $expanded) {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(children) { CompanionJSONNodeView(node: $0) }
                }.padding(.leading, 8)
            } label: { Text(node.label).font(.callout.monospaced()).textSelection(.enabled) }
            .accessibilityIdentifier("companion-json-container")
        } else {
            Text(node.label).font(.callout.monospaced()).textSelection(.enabled)
        }
    }
}

/// Native selectable text, with a decorative gutter, native Find and explicit line navigation.
struct CompanionSourceReader: View {
    let source: String
    var tokens: [CompanionSyntaxPreview.Token] = []
    @State private var wraps = true
    @State private var line = ""
    @State private var requestedLine: Int?
    @State private var lineRequest = UUID()
    @State private var findRequest: UUID?
    private var canUnwrap: Bool { source.utf8.split(whereSeparator: { $0 == 10 || $0 == 13 }).allSatisfy { $0.count <= 16_000 } }
    @State private var lineError: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack { controls }
                VStack(alignment: .leading) { controls }
            }
            if let lineError { Text(lineError).font(.caption).foregroundStyle(.secondary) }
            if !canUnwrap { Text("Very long lines stay wrapped to keep this preview responsive.").font(.caption).foregroundStyle(.secondary) }
            CompanionSourceTextView(source: source, tokens: tokens, wraps: wraps, requestedLine: requestedLine, lineRequest: lineRequest, findRequest: findRequest)
                .frame(maxHeight: .infinity)
        }
    }
    @ViewBuilder private var controls: some View {
        Toggle("Wrap lines", isOn: $wraps).toggleStyle(.button).disabled(!canUnwrap).accessibilityIdentifier("companion-source-wrap")
        Button("Find") { findRequest = UUID() }.accessibilityIdentifier("companion-source-find")
        HStack {
            TextField("Line", text: $line).keyboardType(.numberPad).textFieldStyle(.roundedBorder).frame(maxWidth: 100)
                .accessibilityLabel("Source line number")
            Button("Go") {
                guard let number = Int(line), number > 0,
                      number <= CompanionSourceTextView.lineStarts(source).count else {
                    lineError = "That line is outside this received preview."; return
                }
                requestedLine = number; lineRequest = UUID(); lineError = nil
            }.accessibilityIdentifier("companion-source-go")
        }
    }
}

private struct CompanionSourceTextView: UIViewRepresentable {
    let source: String
    let tokens: [CompanionSyntaxPreview.Token]
    let wraps: Bool
    let requestedLine: Int?
    let lineRequest: UUID
    let findRequest: UUID?
    func makeUIView(context: Context) -> CompanionGutterTextView {
        let view = CompanionGutterTextView(usingTextLayoutManager: false)
        view.isEditable = false; view.isSelectable = true; view.dataDetectorTypes = []
        view.backgroundColor = .clear
        view.adjustsFontForContentSizeCategory = true
        view.isFindInteractionEnabled = true
        view.textContainerInset = .init(top: 0, left: 48, bottom: 0, right: 0)
        view.accessibilityIdentifier = "companion-file-source"
        return view
    }
    func updateUIView(_ view: CompanionGutterTextView, context: Context) {
        let font = UIFont.monospacedSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .callout).pointSize, weight: .regular)
        if view.text != source || view.renderedTokenCount != tokens.count || view.font?.pointSize != font.pointSize {
            let text = NSMutableAttributedString(string: source, attributes: [.font: font, .foregroundColor: UIColor.label])
            for token in tokens where NSMaxRange(token.range) <= text.length {
                let color: UIColor = switch token.kind { case .string: .systemGreen; case .comment: .secondaryLabel; case .keyword: .systemPurple; case .number: .systemBlue }
                text.addAttribute(.foregroundColor, value: color, range: token.range)
            }
            let offset = view.contentOffset
            view.attributedText = text; view.font = font
            view.starts = Self.lineStarts(source); view.renderedTokenCount = tokens.count
            view.setContentOffset(offset, animated: false)
        }
        if view.wraps != wraps {
            view.wraps = wraps
            view.textContainer.widthTracksTextView = wraps
            view.textContainer.size = CGSize(width: wraps ? max(1, view.bounds.width - 48) : 8_000_000, height: .greatestFiniteMagnitude)
            view.setNeedsLayout()
        }
        if view.lastLineRequest != lineRequest, let line = requestedLine, line <= view.starts.count {
            view.lastLineRequest = lineRequest
            let range = NSRange(location: view.starts[line - 1], length: 0)
            view.selectedRange = range
            DispatchQueue.main.async { view.scrollRangeToVisible(range) }
        }
        if view.lastFindRequest != findRequest, findRequest != nil {
            view.lastFindRequest = findRequest
            view.findInteraction?.presentFindNavigator(showingReplace: false)
        }
    }
    static func lineStarts(_ source: String) -> [Int] {
        let text = Array(source.utf16)
        var starts = [0], index = 0
        while index < text.count {
            if text[index] == 13 {
                if index + 1 < text.count, text[index + 1] == 10 { index += 1 }
                starts.append(index + 1)
            } else if text[index] == 10 { starts.append(index + 1) }
            index += 1
        }
        return starts
    }
}

private final class CompanionGutterTextView: UITextView {
    var starts = [0]
    var renderedTokenCount = -1
    var lastLineRequest: UUID?
    var lastFindRequest: UUID?
    var wraps: Bool?
    override var contentOffset: CGPoint { didSet { setNeedsDisplay() } }
    override func draw(_ rect: CGRect) {
        super.draw(rect)
        let glyphs = layoutManager.glyphRange(forBoundingRect: bounds, in: textContainer)
        let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular), .foregroundColor: UIColor.secondaryLabel]
        layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, glyphRange, _ in
            let character = self.layoutManager.characterIndexForGlyph(at: glyphRange.location)
            var lower = 0, upper = self.starts.count
            while lower < upper {
                let middle = lower + (upper - lower) / 2
                if self.starts[middle] < character { lower = middle + 1 } else { upper = middle }
            }
            guard lower < self.starts.count, self.starts[lower] == character else { return }
            ("\(lower + 1)" as NSString).draw(at: CGPoint(x: self.bounds.minX + 2, y: used.minY + self.textContainerInset.top), withAttributes: attributes)
        }
    }
}
