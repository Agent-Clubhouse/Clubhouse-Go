import Foundation

/// Swift String equality folds canonical Unicode equivalents. Editor bookmarks and memoized
/// character offsets belong to the exact bytes instead, without allocating an array each edit.
struct CompanionComposerText: Equatable, Sendable {
    let text: String
    static func == (lhs: Self, rhs: Self) -> Bool {
        if lhs.text.isContiguousUTF8, rhs.text.isContiguousUTF8 {
            return CompanionRawPath.sameUTF8(lhs.text, rhs.text)
        }
        if !lhs.text.isContiguousUTF8, !rhs.text.isContiguousUTF8 {
            if (lhs.text as NSString) === (rhs.text as NSString) { return true }
            guard lhs.text.utf16.count == rhs.text.utf16.count else { return false }
        }
        // Counting a bridged string's UTF-8 bytes can transcode the whole draft.
        // Compare as we go so a change at the start can stop immediately.
        return lhs.text.utf8.elementsEqual(rhs.text.utf8)
    }
}

/// A selection bookmark can outlive the text it came from. Keep offsets, never old String indices.
struct CompanionComposerSelection: Equatable, Sendable {
    let lowerUTF16: Int
    let upperUTF16: Int

    static func capture(_ range: Range<String.Index>?, in text: String) -> Self? {
        guard let range, let lower = String.Index(range.lowerBound, within: text),
              let upper = String.Index(range.upperBound, within: text), lower <= upper else { return nil }
        return Self(lowerUTF16: lower.utf16Offset(in: text), upperUTF16: upper.utf16Offset(in: text))
    }

    func range(in text: String) -> Range<String.Index> {
        let length = text.utf16.count
        let lower = min(length, max(0, lowerUTF16))
        let upper = max(lower, min(length, max(0, upperUTF16)))
        // A changed draft can put an old offset inside a surrogate pair. Never hand that to SwiftUI.
        let lowerPosition = text.utf16.index(text.utf16.startIndex, offsetBy: lower)
        let upperPosition = text.utf16.index(text.utf16.startIndex, offsetBy: upper)
        guard let start = String.Index(lowerPosition, within: text),
              let end = String.Index(upperPosition, within: text) else { return text.endIndex..<text.endIndex }
        return start..<end
    }
}
