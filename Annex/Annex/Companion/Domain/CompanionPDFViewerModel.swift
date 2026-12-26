import Foundation

/// Page numbers are one-based. Match indices address the zero-based PDFKit results.
nonisolated struct CompanionPDFViewerModel: Sendable, Equatable {
    static let minimumZoomFactor = 1.0
    static let maximumZoomFactor = 8.0
    static let matchLimit = 500

    private(set) var currentPage = 1
    private(set) var pageCount: Int
    var pageIndicatorLabel: String { pageCount == 0 ? "" : "Page \(currentPage) of \(pageCount)" }

    var query = "" {
        didSet {
            if oldValue != query { setMatches(count: 0) }
        }
    }
    private(set) var matchCount = 0
    private(set) var currentMatchIndex: Int?
    private(set) var hasMoreMatches = false
    var matchSummaryLabel: String {
        guard let currentMatchIndex else { return "No matches" }
        return "\(currentMatchIndex + 1) of \(matchCount)" + (hasMoreMatches ? "+" : "")
    }

    init(pageCount: Int = 0) {
        self.pageCount = max(0, pageCount)
    }

    mutating func setPage(_ page: Int, of count: Int) {
        pageCount = max(0, count)
        currentPage = max(1, min(page, pageCount))
    }

    mutating func setMatches(count: Int) {
        matchCount = min(Self.matchLimit, max(0, count))
        hasMoreMatches = count > Self.matchLimit
        currentMatchIndex = matchCount > 0 ? 0 : nil
    }

    @discardableResult
    mutating func nextIndex() -> Int? { step(by: 1) }

    @discardableResult
    mutating func previousIndex() -> Int? { step(by: -1) }

    private mutating func step(by delta: Int) -> Int? {
        guard let index = currentMatchIndex else { return nil }
        currentMatchIndex = (index + delta + matchCount) % matchCount
        return currentMatchIndex
    }
}
