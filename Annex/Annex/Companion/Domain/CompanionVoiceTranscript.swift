import Foundation

/// The call screen's live transcript (#1024). In memory only: never persisted or logged, and cleared when the call
/// ends. The computer keeps the real transcript.
///
/// Utterances arrive as deltas keyed by item. For display, consecutive turns by one speaker are joined into a single
/// line, and pure backchannel ("mm-hm", "yeah") is left out so it can't split a reply. Display only: nothing here
/// feeds an action, and no transcript text can answer an approval.
nonisolated struct CompanionVoiceTranscript: Equatable, Sendable {
    struct Utterance: Equatable, Sendable {
        let id: Int
        let speaker: CompanionVoiceSpeaker
        var itemID: String?
        var text: String
        var isFinal: Bool
    }

    private(set) var utterances: [Utterance] = []
    private var nextID = 0
    let maximumUtterances: Int

    init(maximumUtterances: Int = 200) { self.maximumUtterances = maximumUtterances }

    mutating func append(speaker: CompanionVoiceSpeaker, text: String, itemID: String?, isFinal: Bool) {
        if let index = utterances.lastIndex(where: { $0.speaker == speaker && !$0.isFinal && ($0.itemID == nil || itemID == nil || $0.itemID == itemID) }),
           index == utterances.count - 1 || itemID != nil {
            utterances[index].text += text
            utterances[index].isFinal = isFinal
            if utterances[index].itemID == nil { utterances[index].itemID = itemID }
        } else {
            guard !text.isEmpty else { return }
            nextID += 1
            utterances.append(.init(id: nextID, speaker: speaker, itemID: itemID, text: text, isFinal: isFinal))
            if utterances.count > maximumUtterances { utterances.removeFirst(utterances.count - maximumUtterances) }
        }
    }

    mutating func clear() { utterances = [] }

    /// Display lines. A line's id is its first utterance's, so it stays stable while later turns join it.
    var lines: [CompanionVoiceLine] {
        var lines: [CompanionVoiceLine] = []
        var previous: Utterance?
        for utterance in utterances {
            defer { if !Self.isBlank(utterance.text) { previous = utterance } }
            if Self.isBlank(utterance.text) { continue }
            // A short "yeah" straight after the other side asked something is an answer, not backchannel.
            let answersQuestion = previous.map { $0.speaker != utterance.speaker && Self.endsWithQuestion($0.text) } ?? false
            if !answersQuestion, Self.isBackchannel(utterance.text) { continue }
            if let last = lines.last, last.speaker == utterance.speaker {
                lines[lines.count - 1].text = Self.join(last.text, utterance.text)
                lines[lines.count - 1].isFinal = utterance.isFinal
                lines[lines.count - 1].itemID = utterance.itemID
            } else {
                lines.append(.init(id: utterance.id, speaker: utterance.speaker, itemID: utterance.itemID,
                                   text: utterance.text.trimmingCharacters(in: .whitespacesAndNewlines), isFinal: utterance.isFinal))
            }
        }
        return lines
    }

    // MARK: Backchannel

    /// Acknowledgement-only words. Deliberately narrow: "yes", "no", "ok", "uh-uh" (a "no"), "huh" (a "what?")
    /// and "right" can carry meaning, so they always stay.
    static let backchannelWords: Set<String> = [
        "mm", "mmm", "mhm", "mmhm", "mhmm", "mmhmm", "hm", "hmm", "hmmm", "uhhuh", "yeah", "yeahyeah",
    ]
    /// At most this many words; anything longer is a sentence, even if made of these words.
    static let maximumBackchannelWords = 4

    /// True only when the whole utterance is acknowledgement: every word is backchannel, ignoring case,
    /// punctuation, hyphens and spacing ("Mm-hm.", "uh huh", "yeah, yeah"). Any other word keeps it.
    static func isBackchannel(_ text: String) -> Bool {
        let words = text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "-" && $0 != "'" && $0 != "’" })
            .map { $0.filter { $0.isLetter || $0.isNumber } }
            .filter { !$0.isEmpty }
        guard !words.isEmpty, words.count <= maximumBackchannelWords else { return false }
        if words.allSatisfy(backchannelWords.contains) { return true }
        // "uh huh" / "mm hm" written as separate words.
        return backchannelWords.contains(words.joined())
    }

    private static func isBlank(_ text: String) -> Bool { text.allSatisfy(\.isWhitespace) }

    private static func endsWithQuestion(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?")
    }

    private static func join(_ first: String, _ second: String) -> String {
        let head = first.trimmingCharacters(in: .whitespacesAndNewlines)
        let tail = second.trimmingCharacters(in: .whitespacesAndNewlines)
        return head.isEmpty ? tail : tail.isEmpty ? head : head + " " + tail
    }
}
