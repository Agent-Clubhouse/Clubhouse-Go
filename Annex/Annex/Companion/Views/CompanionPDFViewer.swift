import PDFKit
import SwiftUI

/// Use the already unlocked, nonempty document and the same bounded CompanionContent.pdfBytes
/// that opened it. Search never serializes the on-screen document or follows a URL.
struct CompanionPDFViewer: View {
    let document: PDFDocument
    let bytes: Data

    var body: some View {
        Reader(document: document, bytes: bytes)
            .id(ObjectIdentifier(document))
    }

    private struct Reader: View {
        let document: PDFDocument
        let bytes: Data
        @State private var model = CompanionPDFViewerModel()
        @State private var finding = false
        @State private var searching = false
        @State private var selections: [PDFSelection] = []
        @FocusState private var focused: Bool

        var body: some View {
            VStack(spacing: 6) {
                if finding {
                    findBar
                } else {
                    HStack {
                        pageIndicator
                        Spacer()
                        Button {
                            finding = true
                        } label: {
                            Label("Search PDF", systemImage: "magnifyingglass")
                                .frame(minWidth: 44, minHeight: 44)
                        }
                    }
                }
                Pages(document: document, selections: selections, index: model.currentMatchIndex) { page in
                    model.setPage(page, of: document.pageCount)
                }
                .overlay(alignment: .bottomLeading) {
                    if finding { pageIndicator.padding(8).allowsHitTesting(false) }
                }
            }
            .onAppear { model.setPage(model.currentPage, of: document.pageCount) }
            .task(id: model.query) { await search(model.query) }
        }

        private var pageIndicator: some View {
            Text(model.pageIndicatorLabel)
                .font(.caption.monospacedDigit())
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(.regularMaterial, in: Capsule())
        }

        private var findBar: some View {
            VStack(spacing: 0) {
                HStack {
                    TextField("Search PDF", text: $model.query)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        .focused($focused)
                        .submitLabel(.search)
                        .onSubmit { model.nextIndex() }
                        .onAppear { focused = true }
                    Button {
                        model.query = ""
                        finding = false
                    } label: {
                        Image(systemName: "xmark").frame(width: 44, height: 44)
                    }.accessibilityLabel("Close search")
                }
                HStack(spacing: 4) {
                    if !model.query.isEmpty {
                        Text(searching ? "Searching…" : model.matchSummaryLabel)
                            .font(.subheadline.monospacedDigit())
                    }
                    Spacer()
                    Button { model.previousIndex() } label: {
                        Image(systemName: "chevron.up").frame(width: 44, height: 44)
                    }.accessibilityLabel("Previous match")
                    Button { model.nextIndex() } label: {
                        Image(systemName: "chevron.down").frame(width: 44, height: 44)
                    }.accessibilityLabel("Next match")
                }
                .disabled(model.matchCount == 0)
            }
        }

        private func search(_ query: String) async {
            selections = []
            model.setMatches(count: 0)
            searching = !query.isEmpty
            guard searching else { return }
            do {
                try await Task.sleep(for: .milliseconds(250))
                let hits = try await CompanionPDFSearch.find(query, in: bytes)
                var matches: [PDFSelection] = []
                var pageLengths: [Int: Int] = [:]
                for hit in hits {
                    if matches.count.isMultiple(of: 12) { await Task.yield() }
                    try Task.checkCancellation()
                    // Hits come from a separate document. Validate before either PDFKit
                    // lookup, which can raise an Objective-C exception for stale offsets.
                    guard hit.pageIndex >= 0, hit.pageIndex < document.pageCount,
                          let page = document.page(at: hit.pageIndex) else { continue }
                    let length = pageLengths[hit.pageIndex] ?? (page.string?.utf16.count ?? 0)
                    pageLengths[hit.pageIndex] = length
                    guard hit.range.location != NSNotFound, hit.range.location >= 0,
                          hit.range.length > 0, hit.range.length <= Int.max - hit.range.location,
                          NSMaxRange(hit.range) <= length,
                          let selection = page.selection(for: hit.range) else { continue }
                    selection.color = .systemYellow.withAlphaComponent(0.45)
                    matches.append(selection)
                }
                guard !Task.isCancelled, model.query == query else { return }
                model.setMatches(count: matches.count)
                selections = Array(matches.prefix(model.matchCount))
                searching = false
            } catch is CancellationError {
                // The query changed or this reader unmounted. Never publish stale results.
            } catch {
                searching = false
            }
        }
    }

    private struct Pages: UIViewRepresentable {
        let document: PDFDocument
        let selections: [PDFSelection]
        let index: Int?
        let pageChanged: (Int) -> Void

        func makeCoordinator() -> LinkGuard { LinkGuard() }

        func makeUIView(context: Context) -> CompanionPDFPageView {
            let view = CompanionPDFPageView()
            view.displayMode = .singlePageContinuous
            view.displayDirection = .vertical
            view.delegate = context.coordinator
            view.autoScales = true
            view.observePages(pageChanged)
            view.document = document
            return view
        }

        func updateUIView(_ view: CompanionPDFPageView, context: Context) {
            if view.document !== document {
                view.document = document
                view.setNeedsLayout()
            }
            view.show(selections, index: index)
        }

        static func dismantleUIView(_ view: CompanionPDFPageView, coordinator: LinkGuard) {
            view.stopObservingPages()
            view.show([], index: nil)
            // No document is interactive without the guard, including during teardown.
            view.document = nil
            view.delegate = nil
        }
    }

    final class LinkGuard: NSObject, PDFViewDelegate {
        nonisolated deinit {}
        nonisolated func pdfViewWillClick(onLink sender: PDFView, with url: URL) {}
        nonisolated func pdfViewOpenPDF(_ sender: PDFView, forRemoteGoToAction action: PDFActionRemoteGoTo) {}
    }
}

private final class CompanionPDFPageView: PDFView {
    private var pageChanged: ((Int) -> Void)?
    private var shownMatch: PDFSelection?

    func observePages(_ changed: @escaping (Int) -> Void) {
        pageChanged = changed
        NotificationCenter.default.addObserver(self, selector: #selector(pageDidChange(_:)),
                                               name: .PDFViewPageChanged, object: self)
    }

    func stopObservingPages() {
        NotificationCenter.default.removeObserver(self, name: .PDFViewPageChanged, object: self)
        pageChanged = nil
    }

    @objc private func pageDidChange(_ notification: Notification) {
        // PDFKit may post synchronously inside updateUIView.
        Task { @MainActor [weak self] in
            guard let self, let document, let currentPage else { return }
            let index = document.index(for: currentPage)
            if index < document.pageCount { pageChanged?(index + 1) }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard document != nil, !bounds.isEmpty else { return }
        let fit = scaleFactorForSizeToFit
        guard fit.isFinite, fit > 0 else { return }
        let minimum = fit * CompanionPDFViewerModel.minimumZoomFactor
        let maximum = fit * CompanionPDFViewerModel.maximumZoomFactor
        // Setting explicit bounds disables PDFKit's autoScales. Keep following fit on
        // rotation if the reader hasn't zoomed in, and never reset an active pinch.
        guard minScaleFactor != minimum || maxScaleFactor != maximum else { return }
        let followsFit = autoScales || scaleFactor <= minScaleFactor
        if maxScaleFactor != maximum { maxScaleFactor = maximum }
        if minScaleFactor != minimum { minScaleFactor = minimum }
        if followsFit, scaleFactor != minimum { scaleFactor = minimum }
    }

    func show(_ matches: [PDFSelection], index: Int?) {
        guard let index, matches.indices.contains(index) else {
            if shownMatch != nil {
                highlightedSelections = nil
                clearSelection()
                shownMatch = nil
            }
            return
        }
        let selection = matches[index]
        guard shownMatch !== selection else { return }
        if highlightedSelections?.first !== matches.first { highlightedSelections = matches }
        shownMatch = selection
        go(to: selection)
        setCurrentSelection(selection, animate: true)
    }
}

private nonisolated enum CompanionPDFSearch {
    struct Hit: Sendable {
        let pageIndex: Int
        let range: NSRange
    }

    /// PDFKit's synchronous find allocates every match. Search one page at a time on a
    /// private document, passing only ranges back to the UI. One extra hit signals overflow.
    @concurrent static func find(_ query: String, in bytes: Data) async throws -> [Hit] {
        try Task.checkCancellation()
        guard let source = PDFDocument(data: bytes), !source.isLocked else { return [] }
        var hits: [Hit] = []
        for index in 0..<source.pageCount {
            try Task.checkCancellation()
            autoreleasepool {
                guard let page = source.page(at: index)?.copy() as? PDFPage else { return }
                let single = PDFDocument()
                single.insert(page, at: 0)
                let remaining = CompanionPDFViewerModel.matchLimit + 1 - hits.count
                let matches: [PDFSelection]
                if page.numberOfCharacters > 16_384 {
                    // A single dense page could otherwise allocate millions of selections.
                    var batch: [PDFSelection] = []
                    while batch.count < remaining, !Task.isCancelled,
                          let hit = single.findString(query, fromSelection: batch.last, withOptions: .caseInsensitive) {
                        batch.append(hit)
                    }
                    matches = batch
                } else {
                    matches = single.findString(query, withOptions: .caseInsensitive)
                }
                for match in matches.prefix(remaining) {
                    guard match.numberOfTextRanges(on: page) > 0 else { continue }
                    hits.append(Hit(pageIndex: index, range: match.range(at: 0, on: page)))
                }
            }
            if hits.count > CompanionPDFViewerModel.matchLimit { break }
        }
        return hits
    }
}
