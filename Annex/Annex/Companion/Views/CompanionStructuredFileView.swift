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
    @State private var freezeHeader = true
    @State private var jsonExpansionMode: JSONTreeExpansionMode = .defaultRootOnly
    @State private var jsonExpansionGeneration = 0
    private var source: String { content.text ?? "" }
    private var ext: String { (content.name as NSString).pathExtension.lowercased() }
    private var csvDelimiter: CompanionCSVPreview.Delimiter? { CompanionCSVPreview.delimiter(forExtension: ext) }
    private var structured: Bool { ext == "json" || csvDelimiter != nil }
    private var taskKey: String { "\(content.name)\0\(content.truncated)\0\(source)" }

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
                    CompanionSourceReader(source: json.pretty, tokens: tokens)
                } else {
                    if json.root.children != nil {
                        HStack(spacing: 8) {
                            if json.nodeCount <= CompanionJSONPreview.maximumFullExpandNodes {
                                Button("Expand all") {
                                    jsonExpansionMode = .expandAll
                                    jsonExpansionGeneration += 1
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .accessibilityIdentifier("companion-json-expand-all")
                            }
                            Button("Collapse all") {
                                jsonExpansionMode = .collapseAll
                                jsonExpansionGeneration += 1
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .accessibilityIdentifier("companion-json-collapse-all")
                            Spacer(minLength: 0)
                            if json.nodeCount > CompanionJSONPreview.maximumFullExpandNodes {
                                Text("\(json.nodeCount) nodes")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    ScrollView {
                        CompanionJSONNodeView(
                            node: json.root,
                            expansionGeneration: jsonExpansionGeneration,
                            expansionMode: jsonExpansionMode
                        )
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8)
                    }.accessibilityIdentifier("companion-json-tree")
                }
            } else if let csv {
                if csv.limited { Text("Table rendering limit reached. Source contains the complete received preview.").font(.caption).foregroundStyle(.secondary) }
                Text("Cells show up to 8 lines. Source preserves every received character.").font(.caption).foregroundStyle(.secondary)
                if csv.rows.isEmpty {
                    Text(csv.delimiter == .tab ? "Empty TSV" : "Empty CSV")
                    Spacer(minLength: 0)
                } else {
                    if csv.rows.count >= 2 {
                        HStack {
                            Toggle("Freeze header", isOn: $freezeHeader)
                                .toggleStyle(.button)
                                .controlSize(.small)
                                .accessibilityIdentifier("companion-csv-freeze-header")
                            Spacer(minLength: 0)
                        }
                    }
                    let pinHeader = freezeHeader && csv.rows.count >= 2
                    ScrollView([.horizontal, .vertical]) {
                        LazyVStack(alignment: .leading, spacing: 0, pinnedViews: pinHeader ? [.sectionHeaders] : []) {
                            if pinHeader {
                                Section {
                                    ForEach(1..<csv.rows.count, id: \.self) { row in
                                        csvRow(csv.rows[row], rowIndex: row, isHeader: false)
                                        Divider()
                                    }
                                } header: {
                                    VStack(alignment: .leading, spacing: 0) {
                                        csvRow(csv.rows[0], rowIndex: 0, isHeader: true)
                                        Divider()
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color(uiColor: .secondarySystemBackground))
                                }
                            } else {
                                ForEach(csv.rows.indices, id: \.self) { row in
                                    csvRow(csv.rows[row], rowIndex: row, isHeader: false)
                                    Divider()
                                }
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
        .task(id: taskKey) {
            loading = true; error = nil
            json = nil; csv = nil; tokens = []
            sourceMode = false
            prettyJSON = false
            freezeHeader = true
            jsonExpansionMode = .defaultRootOnly
            jsonExpansionGeneration = 0
            // A partial JSON/CSV/TSV document can look valid by accident. Never describe its structure as complete.
            guard !(structured && content.truncated) else {
                error = "Structured preview is unavailable for partial content. Use Source for the exact received text."
                sourceMode = true; loading = false; return
            }
            let source = source, ext = ext, csvDelimiter = csvDelimiter
            let worker = Task.detached(priority: .userInitiated) { () throws -> (CompanionJSONPreview?, CompanionCSVPreview?, [CompanionSyntaxPreview.Token]) in
                if ext == "json" {
                    let preview = try CompanionJSONPreview(source, checkCancellation: { try Task.checkCancellation() })
                    let prettyTokens: [CompanionSyntaxPreview.Token]
                    do {
                        prettyTokens = try CompanionSyntaxPreview.tokens(
                            preview.pretty,
                            fileExtension: "json",
                            checkCancellation: { try Task.checkCancellation() }
                        )
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        prettyTokens = []
                    }
                    return (preview, nil, prettyTokens)
                }
                if let csvDelimiter {
                    return (nil, try CompanionCSVPreview(source, delimiter: csvDelimiter, checkCancellation: { try Task.checkCancellation() }), [])
                }
                return (nil, nil, try CompanionSyntaxPreview.tokens(source, fileExtension: ext, checkCancellation: { try Task.checkCancellation() }))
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

    @ViewBuilder
    private func csvRow(_ cells: [String], rowIndex: Int, isHeader: Bool) -> some View {
        HStack(alignment: .top, spacing: 0) {
            Text("\(rowIndex + 1)")
                .font(isHeader ? .callout.monospacedDigit().weight(.semibold) : .body)
                .foregroundStyle(.secondary)
                .frame(width: 40, alignment: .trailing)
                .padding(8)
                .accessibilityHidden(true)
            ForEach(cells.indices, id: \.self) { column in
                Text(cells[column])
                    .font(isHeader ? .callout.monospaced().weight(.semibold) : .callout.monospaced())
                    .lineLimit(8)
                    .textSelection(.enabled)
                    .frame(width: 160, alignment: .leading)
                    .padding(8)
                    .accessibilityLabel("Row \(rowIndex + 1), column \(column + 1): \(cells[column])")
            }
        }
    }
}

private enum JSONTreeExpansionMode {
    case defaultRootOnly
    case expandAll
    case collapseAll
}

private struct CompanionJSONNodeView: View {
    let node: CompanionJSONPreview.Node
    let expansionGeneration: Int
    let expansionMode: JSONTreeExpansionMode
    @State private var expanded: Bool

    init(node: CompanionJSONPreview.Node, expansionGeneration: Int, expansionMode: JSONTreeExpansionMode) {
        self.node = node
        self.expansionGeneration = expansionGeneration
        self.expansionMode = expansionMode
        _expanded = State(initialValue: Self.targetExpanded(for: node, mode: expansionMode))
    }

    private static func targetExpanded(for node: CompanionJSONPreview.Node, mode: JSONTreeExpansionMode) -> Bool {
        switch mode {
        case .defaultRootOnly: node.id == 1
        case .expandAll: true
        case .collapseAll: false
        }
    }

    var body: some View {
        if let children = node.children {
            DisclosureGroup(isExpanded: $expanded) {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(children) {
                        CompanionJSONNodeView(
                            node: $0,
                            expansionGeneration: expansionGeneration,
                            expansionMode: expansionMode
                        )
                    }
                }.padding(.leading, 8)
            } label: { Text(node.label).font(.callout.monospaced()).textSelection(.enabled) }
            .accessibilityIdentifier("companion-json-container")
            .onChange(of: expansionGeneration) { _, _ in
                expanded = Self.targetExpanded(for: node, mode: expansionMode)
            }
        } else {
            Text(node.label).font(.callout.monospaced()).textSelection(.enabled)
        }
    }
}

/// Native selectable text, with a decorative gutter, native Find, text zoom and explicit line navigation.
struct CompanionSourceReader: View {
    let source: String
    var tokens: [CompanionSyntaxPreview.Token] = []
    @State private var wraps = true
    @State private var fontScale = CompanionSourceFontScale.defaultScale
    @State private var line = ""
    @State private var requestedLine: Int?
    @State private var lineRequest = UUID()
    @State private var findRequest: UUID?
    private var canUnwrap: Bool { source.utf8.split(whereSeparator: { $0 == 10 || $0 == 13 }).allSatisfy { $0.count <= 16_000 } }
    @State private var lineError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    primaryControls
                    fontControls
                    lineControls
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        primaryControls
                        Spacer(minLength: 4)
                        fontControls
                    }
                    lineControls
                }
                VStack(alignment: .leading, spacing: 6) {
                    primaryControls
                    fontControls
                    lineControls
                }
            }
            if let lineError { Text(lineError).font(.caption).foregroundStyle(.secondary) }
            if !canUnwrap { Text("Very long lines stay wrapped to keep this preview responsive.").font(.caption).foregroundStyle(.secondary) }
            CompanionSourceTextView(
                source: source,
                tokens: tokens,
                wraps: wraps,
                fontScale: fontScale,
                requestedLine: requestedLine,
                lineRequest: lineRequest,
                findRequest: findRequest
            )
            .frame(maxHeight: .infinity)
        }
    }

    @ViewBuilder private var primaryControls: some View {
        HStack(spacing: 8) {
            Toggle("Wrap lines", isOn: $wraps).toggleStyle(.button).disabled(!canUnwrap).accessibilityIdentifier("companion-source-wrap")
            Button("Find") { findRequest = UUID() }.accessibilityIdentifier("companion-source-find")
        }
    }

    @ViewBuilder private var fontControls: some View {
        let label = CompanionSourceFontScale.percentLabel(for: fontScale)
        HStack(spacing: 4) {
            Button("A−") {
                fontScale = CompanionSourceFontScale.zoomOut(from: fontScale)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!CompanionSourceFontScale.canZoomOut(from: fontScale))
            .accessibilityLabel("Decrease text size")
            .accessibilityIdentifier("companion-source-zoom-out")

            Button(label) {
                fontScale = CompanionSourceFontScale.defaultScale
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .monospacedDigit()
            .disabled(fontScale == CompanionSourceFontScale.defaultScale)
            .accessibilityLabel("Reset text size, \(label)")
            .accessibilityIdentifier("companion-source-zoom-reset")

            Button("A+") {
                fontScale = CompanionSourceFontScale.zoomIn(from: fontScale)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!CompanionSourceFontScale.canZoomIn(from: fontScale))
            .accessibilityLabel("Increase text size")
            .accessibilityIdentifier("companion-source-zoom-in")
        }
    }

    @ViewBuilder private var lineControls: some View {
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
    let fontScale: Double
    let requestedLine: Int?
    let lineRequest: UUID
    let findRequest: UUID?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func makeUIView(context: Context) -> CompanionGutterTextView {
        let view = CompanionGutterTextView(usingTextLayoutManager: false)
        view.isEditable = false; view.isSelectable = true; view.dataDetectorTypes = []
        view.backgroundColor = .clear
        view.adjustsFontForContentSizeCategory = true
        view.isFindInteractionEnabled = true
        view.textContainerInset = .init(top: 0, left: CGFloat(CompanionSourceFontScale.minimumGutterWidth), bottom: 0, right: 0)
        view.accessibilityIdentifier = "companion-file-source"
        return view
    }

    func updateUIView(_ view: CompanionGutterTextView, context: Context) {
        _ = dynamicTypeSize
        let basePointSize = Double(UIFont.preferredFont(forTextStyle: .callout, compatibleWith: view.traitCollection).pointSize)
        let scaledPointSize = CompanionSourceFontScale.fontSize(base: basePointSize, scale: fontScale)
        let font = UIFont.monospacedSystemFont(ofSize: CGFloat(scaledPointSize), weight: .regular)
        let semiboldFont = UIFont.monospacedSystemFont(ofSize: CGFloat(scaledPointSize), weight: .semibold)
        let fontChanged = abs(view.renderedFontSize - font.pointSize) > 0.01

        if view.text != source || view.renderedTokenCount != tokens.count || fontChanged {
            let text = NSMutableAttributedString(string: source, attributes: [.font: font, .foregroundColor: UIColor.label])
            for token in tokens where NSMaxRange(token.range) <= text.length {
                switch token.kind {
                case .string:
                    text.addAttribute(.foregroundColor, value: UIColor.systemGreen, range: token.range)
                case .comment:
                    text.addAttribute(.foregroundColor, value: UIColor.secondaryLabel, range: token.range)
                case .keyword:
                    text.addAttribute(.foregroundColor, value: UIColor.systemPurple, range: token.range)
                case .number:
                    text.addAttribute(.foregroundColor, value: UIColor.systemBlue, range: token.range)
                case .diffAddition:
                    text.addAttributes([
                        .foregroundColor: UIColor.systemGreen,
                        .backgroundColor: UIColor.systemGreen.withAlphaComponent(0.14)
                    ], range: token.range)
                case .diffDeletion:
                    text.addAttributes([
                        .foregroundColor: UIColor.systemRed,
                        .backgroundColor: UIColor.systemRed.withAlphaComponent(0.14)
                    ], range: token.range)
                case .diffHunk:
                    text.addAttributes([
                        .foregroundColor: UIColor.systemBlue,
                        .backgroundColor: UIColor.systemBlue.withAlphaComponent(0.12),
                        .font: semiboldFont
                    ], range: token.range)
                case .diffMeta:
                    text.addAttributes([
                        .foregroundColor: UIColor.secondaryLabel,
                        .backgroundColor: UIColor.secondarySystemFill.withAlphaComponent(0.6),
                        .font: semiboldFont
                    ], range: token.range)
                }
            }
            let offset = view.contentOffset
            view.attributedText = text
            view.renderedFontSize = font.pointSize
            view.starts = Self.lineStarts(source); view.renderedTokenCount = tokens.count
            view.setContentOffset(offset, animated: false)
            view.setNeedsDisplay()
        }

        let gutterWidth = CGFloat(CompanionSourceFontScale.gutterWidth(lineCount: view.starts.count, fontSize: scaledPointSize))
        let gutterFontSize = CGFloat(CompanionSourceFontScale.gutterFontSize(for: scaledPointSize))
        if abs(view.gutterWidth - gutterWidth) > 0.5 || abs(view.gutterFontSize - gutterFontSize) > 0.5 {
            view.gutterWidth = gutterWidth
            view.gutterFontSize = gutterFontSize
            view.textContainerInset = .init(top: 0, left: gutterWidth, bottom: 0, right: 0)
            if wraps {
                view.textContainer.size = CGSize(width: max(1, view.bounds.width - gutterWidth), height: .greatestFiniteMagnitude)
            }
            view.setNeedsLayout()
            view.setNeedsDisplay()
        }

        if view.wraps != wraps {
            view.wraps = wraps
            view.textContainer.widthTracksTextView = wraps
            view.textContainer.size = CGSize(width: wraps ? max(1, view.bounds.width - view.gutterWidth) : 8_000_000, height: .greatestFiniteMagnitude)
            view.setNeedsLayout()
            view.setNeedsDisplay()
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
    var renderedFontSize: CGFloat = 0
    var lastLaidOutWidth: CGFloat = 0
    var lastLineRequest: UUID?
    var lastFindRequest: UUID?
    var wraps: Bool?
    var gutterWidth: CGFloat = CGFloat(CompanionSourceFontScale.minimumGutterWidth)
    var gutterFontSize: CGFloat = 11
    override var contentOffset: CGPoint { didSet { setNeedsDisplay() } }
    override func layoutSubviews() {
        super.layoutSubviews()
        if abs(bounds.width - lastLaidOutWidth) > 0.5 {
            lastLaidOutWidth = bounds.width
            if wraps == true {
                textContainer.size = CGSize(width: max(1, bounds.width - gutterWidth), height: .greatestFiniteMagnitude)
            }
            setNeedsDisplay()
        }
    }
    override func draw(_ rect: CGRect) {
        super.draw(rect)
        let glyphs = layoutManager.glyphRange(forBoundingRect: bounds, in: textContainer)
        let gutterFont = UIFont.monospacedDigitSystemFont(ofSize: gutterFontSize, weight: .regular)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .right
        let attributes: [NSAttributedString.Key: Any] = [
            .font: gutterFont,
            .foregroundColor: UIColor.secondaryLabel,
            .paragraphStyle: paragraph
        ]
        let drawWidth = max(1, gutterWidth - 10)
        let gutterLineHeight = gutterFont.lineHeight
        layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, glyphRange, _ in
            let character = self.layoutManager.characterIndexForGlyph(at: glyphRange.location)
            var lower = 0, upper = self.starts.count
            while lower < upper {
                let middle = lower + (upper - lower) / 2
                if self.starts[middle] < character { lower = middle + 1 } else { upper = middle }
            }
            guard lower < self.starts.count, self.starts[lower] == character else { return }
            let yOffset = max(0, (used.height - gutterLineHeight) / 2)
            let frame = CGRect(
                x: self.bounds.minX + 4,
                y: used.minY + self.textContainerInset.top + yOffset,
                width: drawWidth,
                height: gutterLineHeight
            )
            ("\(lower + 1)" as NSString).draw(in: frame, withAttributes: attributes)
        }
    }
}
