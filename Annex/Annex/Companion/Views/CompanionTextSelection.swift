import SwiftUI
import UIKit

/// The same Text renders the message, provides its VoiceOver elements, and tells UIKit
/// where the characters are. A second TextKit layout would wrap differently, especially
/// in nested lists, and retain a second set of drawn layers for offscreen rows (#1100).
struct CompanionTextRun: TextAttribute {
    let text: AttributedString
    var marker = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.marker == rhs.marker && lhs.text == rhs.text && lhs.text.hasSameScalars(as: rhs.text)
    }
}

extension Text {
    init(companionText value: AttributedString, marker: Bool = false) {
        self = Text(value).customAttribute(CompanionTextRun(text: value, marker: marker))
    }
}

extension EnvironmentValues {
    @Entry var companionCopyMessage: CompanionExactKey<String>? = nil
}

struct CompanionCopyMessageButton: View {
    let text: String
    var body: some View {
        Button("Copy message", systemImage: "doc.on.doc") { UIPasteboard.general.string = text }
    }
}

/// A cut made for layout (#188) is not a boundary in the reader's selection.
struct CompanionSelectionSlice {
    let messageID: String
    let index: Int
    let continuation: Bool
    var previous: Bool
    var next: Bool

    init?(messageID: String, slice: CompanionMessageSlice) {
        guard slice.index > 0 || !slice.isLast else { return nil }
        self.messageID = messageID
        index = slice.index
        continuation = slice.continuesBlock
        previous = index > 0
        next = !slice.isLast
    }

    func portion(_ group: Range<Int>, total: Int) -> Self {
        var result = self
        result.previous = previous && group.lowerBound == 0
        result.next = next && group.upperBound == total
        return result
    }
}

extension View {
    func companionSelection(slice: CompanionSelectionSlice? = nil) -> some View {
        // SwiftUI retains the drawing behind a layout preference. Drop far text
        // inside that preference, just as we do inside context menus (#1100).
        modifier(CompanionFarRowDrawing()).overlayPreferenceValue(Text.LayoutKey.self) { layouts in
            GeometryReader { geometry in
                CompanionSelectionOverlay(parts: layouts.compactMap { info in
                    for line in info.layout {
                        if let run = line.first?[CompanionTextRun.self] {
                            return .init(origin: geometry[info.origin], layout: info.layout, run: run)
                        }
                    }
                    return nil
                }, slice: slice)
                .accessibilityHidden(true)
            }
            // The knobs extend beyond the first and last line. The overlay tests only
            // text hits until UIKit has an active selection.
            .padding(.vertical, -12).padding(.horizontal, -6)
        }
    }
}

private struct CompanionSelectionOverlay: UIViewRepresentable {
    var parts: [CompanionSelectionPart]
    let slice: CompanionSelectionSlice?
    @Environment(\.companionCopyMessage) private var message
    @Environment(\.openURL) private var openURL
    func makeUIView(context: Context) -> CompanionSelectionContainer { CompanionSelectionContainer() }
    func updateUIView(_ container: CompanionSelectionContainer, context: Context) {
        let view = container.input
        view.message = message?.value
        view.openURL = openURL
        view.update(parts, slice: slice)
    }
}

/// UIKit exposes any attached UITextInput as a text field, even on an
/// accessibility-hidden overlay. Install it only for a real touch on prose.
final class CompanionSelectionContainer: UIView {
    let input = CompanionSelectionInput()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        input.container = self
        input.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.contains(point) && (input.selectedTextRange?.isEmpty == false || input.parts.contains { $0.contains(point) })
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard self.point(inside: point, with: event) else { return nil }
        if event?.type == .touches { installInput() }
        return super.hitTest(point, with: event)
    }

    func installInput() {
        guard input.superview == nil else { return }
        input.frame = bounds
        addSubview(input)
    }
}

struct CompanionSelectionPart {
    var origin: CGPoint
    let layout: Text.Layout
    let run: CompanionTextRun
    var continuation = false

    func contains(_ point: CGPoint) -> Bool {
        let local = CGPoint(x: point.x - origin.x, y: point.y - origin.y)
        return layout.contains { $0.typographicBounds.rect.insetBy(dx: -1, dy: -1).contains(local) }
    }
}

/// Generated on demand, never when measuring, drawing, or appending to an idle row.
/// SwiftUI glyphs report UTF-16 indices relative to the current hard line. Soft
/// wraps retain their indices. Empty lines have no runs.
struct CompanionSelectionDocument {
    struct Glyph {
        var range: Range<Int>
        var rect: CGRect
        var rtl: Bool
        var startX: CGFloat { rtl ? rect.maxX : rect.minX }
        var endX: CGFloat { rtl ? rect.minX : rect.maxX }
    }

    // A long reply can span thousands of lines. Expand only the lines a
    // selection touches, keeping the existing layout slices for the others.
    struct Line {
        let rect: CGRect
        let range: Range<Int>
        let line: Text.Layout.Line
        let origin: CGPoint
        let zero: Text.Layout.CharacterIndex
        let source: NSString
        let offset: Int
        let hardStart: Int

        var glyphs: [Glyph] {
            var result: [Glyph] = []
            for run in line {
                for (slice, index) in zip(run, run.characterIndices) {
                    let i = hardStart + zero.distance(to: index)
                    guard i >= 0, i < source.length else { continue }
                    let cluster = source.rangeOfComposedCharacterSequence(at: i)
                    let range = (offset + cluster.location)..<(offset + NSMaxRange(cluster))
                    let rect = slice.typographicBounds.rect.offsetBy(dx: origin.x, dy: origin.y)
                    if let last = result.last, last.range == range {
                        result[result.count - 1].rect = last.rect.union(rect)
                    } else {
                        result.append(.init(range: range, rect: rect, rtl: run.layoutDirection == .rightToLeft))
                    }
                }
            }
            return result
        }
    }

    let text: NSString
    let lines: [Line]
    let links: [(Range<Int>, URL)]

    init(parts: [CompanionSelectionPart], original: String? = nil) {
        // The slicer trims whitespace at a layout cut. Recover it from the
        // message when both displayed pieces match, including a cut inside
        // an unbroken word. Never put raw Markdown syntax on the pasteboard.
        var cursor = original?.startIndex
        var previous = ""
        func joinBefore(_ next: String) -> String {
            guard let original, let start = cursor,
                  let cut = original.range(of: previous, options: .literal, range: start..<original.endIndex) else { return " " }
            let whitespace = original[cut.upperBound...].prefix(while: \.isWhitespace)
            guard original[whitespace.endIndex...].hasPrefix(next) else { return " " }
            cursor = whitespace.endIndex
            return String(whitespace)
        }

        var string = ""
        var lines: [Line] = []
        var links: [(Range<Int>, URL)] = []
        var followsMarker = false
        for part in parts {
            let value = part.run.text
            let source = String(value.characters)
            if !string.isEmpty {
                if part.run.marker { string += "\n" }
                else if followsMarker { string += " " }
                else if part.continuation { string += joinBefore(source) }
                else { string += "\n\n" }
            }
            previous = source
            followsMarker = part.run.marker
            let offset = string.utf16.count
            string += source
            for run in value.runs {
                guard let url = run.link else { continue }
                let start = offset + String(value[..<run.range.lowerBound].characters).utf16.count
                let end = start + String(value[run.range].characters).utf16.count
                links.append((start..<end, url))
            }
            let raw = source as NSString
            var hardStart = 0
            var zero: Text.Layout.CharacterIndex?
            for (lineNumber, line) in part.layout.enumerated() {
                let indices = line.flatMap(\.characterIndices)
                let first = indices.min()
                if zero == nil { zero = first }
                if lineNumber > 0, first == nil || first == zero, hardStart < raw.length {
                    hardStart = NSMaxRange(raw.lineRange(for: NSRange(location: hardStart, length: 0)))
                }
                guard let zero, let first, let last = indices.max() else { continue }
                let start = hardStart + zero.distance(to: first)
                let end = hardStart + zero.distance(to: last)
                guard start >= 0, end < raw.length else { continue }
                let lower = offset + raw.rangeOfComposedCharacterSequence(at: start).location
                let upper = offset + NSMaxRange(raw.rangeOfComposedCharacterSequence(at: end))
                let rect = line.typographicBounds.rect.offsetBy(dx: part.origin.x, dy: part.origin.y)
                lines.append(Line(rect: rect, range: lower..<upper, line: line, origin: part.origin, zero: zero,
                                  source: raw, offset: offset, hardStart: hardStart))
            }
        }
        self.text = string as NSString
        self.lines = lines
        self.links = links
    }

    func nearest(to point: CGPoint) -> Glyph? {
        // The list marker and its body share a baseline but occupy separate Texts.
        func distance(_ line: Line) -> (CGFloat, CGFloat) {
            let rect = line.rect
            return (max(0, rect.minY - point.y, point.y - rect.maxY),
                    max(0, rect.minX - point.x, point.x - rect.maxX))
        }
        let line = lines.first { $0.rect.contains(point) } ?? lines.min { distance($0) < distance($1) }
        guard let glyphs = line?.glyphs else { return nil }
        // A point just inside a wide glyph can be closer to its narrow neighbor's center.
        return glyphs.first { $0.rect.contains(point) }
            ?? glyphs.min { abs($0.rect.midX - point.x) < abs($1.rect.midX - point.x) }
    }

    func glyph(at index: Int) -> Glyph? {
        for line in lines where line.range.contains(index) {
            if let glyph = line.glyphs.first(where: { $0.range.contains(index) }) { return glyph }
        }
        return nil
    }
}

private final class CompanionSelectionPosition: UITextPosition {
    let offset: Int
    init(_ index: Int) { self.offset = index }
}

private extension UITextPosition {
    var index: Int { (self as? CompanionSelectionPosition)?.offset ?? 0 }
}

private final class CompanionSelectionRange: UITextRange {
    let lower: CompanionSelectionPosition
    let upper: CompanionSelectionPosition
    init(_ a: Int, _ b: Int) {
        lower = CompanionSelectionPosition(min(a, b))
        upper = CompanionSelectionPosition(max(a, b))
    }
    override var start: UITextPosition { lower }
    override var end: UITextPosition { upper }
    override var isEmpty: Bool { start.index == end.index }
}

private final class CompanionSelectionBox: UITextSelectionRect {
    let box: CGRect
    var leading: Bool
    var trailing: Bool
    let rtl: Bool
    init(_ box: CGRect, leading: Bool, trailing: Bool, rtl: Bool) {
        self.box = box
        self.leading = leading
        self.trailing = trailing
        self.rtl = rtl
    }
    override var rect: CGRect { box }
    override var containsStart: Bool { leading }
    override var containsEnd: Bool { trailing }
    override var isVertical: Bool { false }
    override var writingDirection: NSWritingDirection { rtl ? .rightToLeft : .leftToRight }
}

/// UIKit owns recognition, loupe, highlight, handles, word tokenization and the edit
/// menu. Only text and geometry come from the existing SwiftUI layout. No extra
/// scroll view, keyboard or row-wide long press competes with those interactions.
final class CompanionSelectionInput: UIView, UITextInput, UITextInteractionDelegate {
    private static let slices = NSHashTable<CompanionSelectionInput>.weakObjects()
    private var slice: CompanionSelectionSlice?
    private(set) var parts: [CompanionSelectionPart] = []
    var message: String?
    var openURL: OpenURLAction?
    private var cached: CompanionSelectionDocument?
    private var document: CompanionSelectionDocument {
        if let cached { return cached }
        let result = CompanionSelectionDocument(parts: connectedParts(), original: message)
        cached = result
        return result
    }

    weak var container: CompanionSelectionContainer?

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        // No recognizers or interaction controllers for rows the reader scrolls past.
        guard superview != nil, !interactions.contains(where: { $0 is UITextInteraction }) else { return }
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        let interaction = UITextInteraction(for: .nonEditable)
        interaction.textInput = self
        interaction.delegate = self
        addInteraction(interaction)
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        tap.cancelsTouchesInView = false
        addGestureRecognizer(tap)
    }

    // A scroll view may win a pan before it delivers even touchesBegan to us.
    // Observe that existing pan without changing its delegate or recognition.
    private weak var transcriptPan: UIPanGestureRecognizer?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        let action = #selector(panned(_:))
        transcriptPan?.removeTarget(self, action: action)
        transcriptPan = window == nil ? nil : scroll?.panGestureRecognizer
        transcriptPan?.addTarget(self, action: action)
    }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        if pan.state == .ended || pan.state == .cancelled { detachWhenIdle() }
    }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        activateLink(at: tap.location(in: self))
        detachWhenIdle()
    }

    private func detachWhenIdle() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isFirstResponder, self.selectedTextRange?.isEmpty != false else { return }
            self.cached = nil
            self.removeFromSuperview()
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        detachWhenIdle()
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        detachWhenIdle()
    }

    func update(_ parts: [CompanionSelectionPart], slice: CompanionSelectionSlice?) {
        if self.slice == nil && slice != nil { Self.slices.add(self) }
        if self.slice != nil && slice == nil { Self.slices.remove(self) }
        self.slice = slice
        self.parts = parts
        let previous = cached
        cached = nil
        // Appends keep the same input and selection. If the visible prefix was
        // respelled (NFC ↔ NFD), map both UTF-16 endpoints to the new spelling.
        guard let range = selectedTextRange, !range.isEmpty, let old = previous?.text,
              range.end.index <= old.length else { return }
        let current = document.text
        let span = NSRange(location: range.start.index, length: range.end.index - range.start.index)
        let selection = old.substring(with: span)
        if range.end.index <= current.length,
           current.compare(selection, options: .literal, range: span) == .orderedSame { return }

        func mapped(_ index: Int) -> Int? {
            if index == 0 { return 0 }
            let match = current.range(of: old.substring(to: index), options: .anchored)
            return match.location == NSNotFound ? nil : NSMaxRange(match)
        }
        let replacement: UITextRange?
        if let start = mapped(range.start.index), let end = mapped(range.end.index) {
            replacement = CompanionSelectionRange(start, end)
        } else {
            // Closing emphasis or inline code can remove delimiters before the
            // range. Retain a unique match and avoid guessing between duplicates.
            let first = current.range(of: selection)
            replacement = first.location != NSNotFound && first == current.range(of: selection, options: .backwards)
                ? CompanionSelectionRange(first.location, NSMaxRange(first)) : nil
        }
        inputDelegate?.selectionWillChange(self)
        selectedTextRange = replacement
        inputDelegate?.selectionDidChange(self)
    }

    /// Only mounted, adjacent portions of this message in this transcript participate.
    /// Never jump a gap in loaded history or a separately interactive Markdown block.
    private var scroll: UIScrollView? {
        var parent = container?.superview
        while let view = parent {
            if let scroll = view as? UIScrollView { return scroll }
            parent = view.superview
        }
        return nil
    }

    private func connectedParts() -> [CompanionSelectionPart] {
        guard let slice, let scroll else { return parts }
        let siblings = Self.slices.allObjects.filter { sibling in
            guard let other = sibling.slice, CompanionRawPath.sameUTF8(other.messageID, slice.messageID) else { return false }
            return sibling.scroll === scroll
        }
        var rows = [self]
        for step in [-1, 1] {
            var cursor = slice
            while step < 0 ? cursor.previous : cursor.next {
                guard let row = siblings.first(where: { view in
                    guard let other = view.slice, other.index == cursor.index + step else { return false }
                    return step < 0 ? other.next : other.previous
                }), let other = row.slice else { break }
                if step < 0 { rows.insert(row, at: 0) } else { rows.append(row) }
                cursor = other
            }
        }
        return rows.flatMap { row in
            row.parts.enumerated().map { index, value in
                var part = value
                part.origin = container?.convert(part.origin, from: row.container) ?? part.origin
                part.continuation = index == 0 && row.slice?.continuation == true
                return part
            }
        }
    }

    func activateLink(at point: CGPoint) {
        guard selectedTextRange?.isEmpty != false,
              let part = parts.first(where: { $0.contains(point) }),
              part.run.text.runs.contains(where: { $0.link != nil }) else { return }
        let document = CompanionSelectionDocument(parts: [part])
        guard let glyph = document.nearest(to: point), glyph.rect.contains(point),
              let link = document.links.first(where: { $0.0.overlaps(glyph.range) }) else { return }
        openURL?(link.1)
    }

    override var canBecomeFirstResponder: Bool { true }
    var isEditable: Bool { false }
    func interactionWillBegin(_ interaction: UITextInteraction) {
        if !isFirstResponder { becomeFirstResponder() }
    }
    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result {
            selectedTextRange = nil
            cached = nil
            detachWhenIdle()
        }
        return result
    }
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        action == #selector(copy(_:)) && selectedTextRange?.isEmpty == false
    }
    override func copy(_ sender: Any?) {
        guard let selectedTextRange, let selection = text(in: selectedTextRange) else { return }
        UIPasteboard.general.string = selection
        _ = resignFirstResponder()
    }
    func editMenu(for textRange: UITextRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard message != nil else { return nil }
        let copy = UIAction(title: "Copy message") { [weak self] _ in
            guard let self, let message = self.message else { return }
            UIPasteboard.general.string = message
            _ = self.resignFirstResponder()
        }
        return UIMenu(children: suggestedActions + [copy])
    }

    // MARK: Read-only UITextInput

    weak var inputDelegate: UITextInputDelegate?
    lazy var tokenizer: UITextInputTokenizer = UITextInputStringTokenizer(textInput: self)
    var selectedTextRange: UITextRange?
    var hasText: Bool { !parts.isEmpty }
    var markedTextRange: UITextRange? { nil }
    var markedTextStyle: [NSAttributedString.Key: Any]?
    func insertText(_ text: String) {}
    func deleteBackward() {}
    func replace(_ range: UITextRange, withText text: String) {}
    func setMarkedText(_ markedText: String?, selectedRange: NSRange) {}
    func unmarkText() {}
    func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}
    func baseWritingDirection(for position: UITextPosition, in direction: UITextStorageDirection) -> NSWritingDirection {
        document.glyph(at: max(0, position.index - (direction == .backward ? 1 : 0)))?.rtl == true ? .rightToLeft : .leftToRight
    }
    var beginningOfDocument: UITextPosition { CompanionSelectionPosition(0) }
    var endOfDocument: UITextPosition { CompanionSelectionPosition(document.text.length) }
    func text(in range: UITextRange) -> String? {
        guard range.end.index <= document.text.length else { return nil }
        return document.text.substring(with: NSRange(location: range.start.index, length: range.end.index - range.start.index))
    }
    func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
        CompanionSelectionRange(fromPosition.index, toPosition.index)
    }
    func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        let (index, overflow) = position.index.addingReportingOverflow(offset)
        guard !overflow, (0...document.text.length).contains(index) else { return nil }
        return CompanionSelectionPosition(index)
    }
    func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int) -> UITextPosition? {
        guard offset != Int.min else { return nil }
        return self.position(from: position, offset: direction == .left || direction == .up ? -offset : offset)
    }
    func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        position.index == other.index ? .orderedSame : position.index < other.index ? .orderedAscending : .orderedDescending
    }
    func offset(from: UITextPosition, to: UITextPosition) -> Int { to.index - from.index }
    func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
        direction == .left || direction == .up ? range.start : range.end
    }
    func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
        let i = position.index - (direction == .left || direction == .up ? 1 : 0)
        guard i >= 0, i < document.text.length else { return nil }
        let r = document.text.rangeOfComposedCharacterSequence(at: i)
        return CompanionSelectionRange(r.location, NSMaxRange(r))
    }
    func caretRect(for position: UITextPosition) -> CGRect {
        let glyph = document.glyph(at: position.index) ?? document.glyph(at: position.index - 1)
        guard let glyph else { return .zero }
        let x = glyph.range.contains(position.index) ? glyph.startX : glyph.endX
        return CGRect(x: x, y: glyph.rect.minY, width: 2, height: glyph.rect.height)
    }
    func firstRect(for range: UITextRange) -> CGRect { selectionRects(for: range).first?.rect ?? caretRect(for: range.start) }

    func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
        let selected = range.start.index..<range.end.index
        guard !selected.isEmpty else { return [] }
        var boxes: [CompanionSelectionBox] = []
        for line in document.lines where line.range.overlaps(selected) {
            var box = CGRect.null
            var leading = false, trailing = false, rtl = false
            func flush() {
                guard !box.isNull else { return }
                boxes.append(CompanionSelectionBox(box, leading: leading, trailing: trailing, rtl: rtl))
                box = .null
                leading = false
                trailing = false
            }
            for glyph in line.glyphs {
                guard glyph.range.overlaps(selected) else { flush(); continue }
                if rtl != glyph.rtl { flush() }
                rtl = glyph.rtl
                box = box.union(glyph.rect)
                leading = leading || glyph.range.contains(selected.lowerBound)
                trailing = trailing || glyph.range.contains(selected.upperBound - 1)
            }
            flush()
        }
        // A drag can stop immediately before or after a paragraph break. There
        // is no ink for the separator, but both grip endpoints still need a box.
        if !boxes.contains(where: \.containsStart) { boxes.first?.leading = true }
        if !boxes.contains(where: \.containsEnd) { boxes.last?.trailing = true }
        return boxes
    }
    func closestPosition(to point: CGPoint) -> UITextPosition? {
        guard let g = document.nearest(to: point) else { return nil }
        return CompanionSelectionPosition((point.x > g.rect.midX) != g.rtl ? g.range.upperBound : g.range.lowerBound)
    }
    func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? {
        guard let closest = closestPosition(to: point) else { return nil }
        return CompanionSelectionPosition(max(range.start.index, min(closest.index, range.end.index)))
    }
    func characterRange(at point: CGPoint) -> UITextRange? {
        guard let glyph = document.nearest(to: point), glyph.rect.contains(point) else { return nil }
        return CompanionSelectionRange(glyph.range.lowerBound, glyph.range.upperBound)
    }
}
