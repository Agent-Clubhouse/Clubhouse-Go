import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

// The desktop composer's `/` menu (`Composer.tsx` `slashTokenAt` and its filter), from the chat snapshot's
// `slashCommands` and the session's `commands_available` events. See `docs/mobile-control-v1.md` → Slash commands.

/// One of the session's commands: a CLI built-in, a skill, a custom command or an MCP prompt.
nonisolated struct CompanionSlashCommand: Identifiable, Sendable, Equatable, Hashable {
    /// Typed after the `/`.
    var name: String
    var description: String?
    /// The argument it takes, like `<pr>`.
    var inputHint: String?
    /// Runs only at the start of a message: the CLI's own commands (#2135).
    var startOnly = false
    var id: CompanionExactIdentifier { CompanionExactIdentifier(name) }

    static func == (lhs: Self, rhs: Self) -> Bool {
        CompanionRawPath.sameUTF8(lhs.name, rhs.name)
            && lhs.description == rhs.description
            && lhs.inputHint == rhs.inputHint
            && lhs.startOnly == rhs.startOnly
    }

    func hash(into hasher: inout Hasher) {
        CompanionRawPath.hashUTF8(name, into: &hasher)
        hasher.combine(description)
        hasher.combine(inputHint)
        hasher.combine(startOnly)
    }

    /// The most a list keeps, as the desktop's `maxCommands`.
    static let maximumCount = 200

    /// A `commands` array from the snapshot or a `commands_available` event. Entries without a usable name are skipped.
    static func list(_ value: AnnexJSON?) -> [CompanionSlashCommand] {
        var seen: Set<CompanionExactIdentifier> = []
        return value.arrayValue.compactMap { command -> CompanionSlashCommand? in
            guard let name = command["name"]?.string, !name.isEmpty, !name.contains(where: \.isWhitespace),
                  seen.insert(CompanionExactIdentifier(name)).inserted else { return nil }
            func text(_ key: String) -> String? { command[key]?.string.flatMap { $0.isEmpty ? nil : $0 } }
            return .init(name: name, description: text("description"), inputHint: text("inputHint"), startOnly: command["startOnly"].boolValue)
        }.prefix(maximumCount).map { $0 }
    }
}

/// The `/word` the caret is in, as character offsets into the draft. `query` is the word without its slash.
nonisolated struct CompanionSlashToken: Sendable, Equatable {
    var start: Int
    var end: Int
    var query: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.start == rhs.start && lhs.end == rhs.end && CompanionRawPath.sameUTF8(lhs.query, rhs.query)
    }
}

/// One retained draft and caret, not one allocation/scan for every consumer in the view body.
/// Plain values only; no editing handles or callbacks. See docs/isolated-deinit.md.
@MainActor final class CompanionSlashTokenCache {
    nonisolated deinit {}
    enum Caret: Equatable {
        case end
        case selection(Range<String.Index>)
        case unavailable
    }
    private var text: CompanionComposerText?
    private var caret: Caret?
    private var value: CompanionSlashToken?
    private(set) var computationCount = 0

    private func matches(_ draft: CompanionComposerText, caret: Caret) -> Bool {
        guard let previous = text, self.caret == caret else { return false }
        // Equal raw indices can point at different Characters in UTF-8 and UTF-16.
        if case .selection = caret,
           previous.text.isContiguousUTF8 != draft.text.isContiguousUTF8 { return false }
        return previous == draft
    }

    func token(in text: String, caret: Caret) -> CompanionSlashToken? {
        let exact = CompanionComposerText(text: text)
        if matches(exact, caret: caret) { return value }
        self.text = exact
        self.caret = caret
        computationCount += 1
        let position: String.Index
        switch caret {
        case .end: position = text.endIndex
        case .selection(let range):
            guard range.isEmpty, range.lowerBound <= text.endIndex,
                  let index = String.Index(range.lowerBound, within: text) else { value = nil; return nil }
            position = index
        case .unavailable: value = nil; return nil
        }
        value = CompanionSlashMenu.token(in: text, at: position)
        return value
    }
}

nonisolated enum CompanionSlashMenu {
    /// The desktop shows up to 8.
    static let limit = 8

    // Find the nearest slash or whitespace without repeatedly walking backward
    // over the same run of regional indicators. Only whole Characters count.
    private static func slash(before caret: String.Index, in text: String) -> String.Index? {
        let scalars = text.unicodeScalars
        var i = caret
        while i > text.startIndex {
            scalars.formIndex(before: &i)
            let scalar = scalars[i]
            guard scalar == "/" || scalar.properties.isWhitespace,
                  let boundary = String.Index(i, within: text) else { continue }
            if text[boundary].isWhitespace { return nil }
            if text[boundary] == "/" { return boundary }
        }
        return nil
    }

    /// The `/word` ending at `caret`: it starts the draft or follows whitespace, and no other slash is in the word,
    /// so paths like `src/app` and `/usr/bin` don't open the menu.
    static func token(in text: String, at caret: String.Index) -> CompanionSlashToken? {
        guard let slash = slash(before: caret, in: text),
              slash == text.startIndex || text[text.index(before: slash)].isWhitespace else { return nil }
        let remainder = text[caret...].prefix { !$0.isWhitespace }
        guard !remainder.contains(where: { $0 == "/" }) else { return nil }
        let start = text.distance(from: text.startIndex, to: slash)
        let end = start + text.distance(from: slash, to: remainder.endIndex)
        return .init(start: start, end: end, query: String(text[text.index(after: slash)..<caret]))
    }

    /// Commands whose name starts with the query, ignoring case, in the session's order. A `startOnly` command is
    /// offered only when nothing but whitespace comes before the slash.
    static func matches(_ commands: [CompanionSlashCommand], text: String, token: CompanionSlashToken) -> [CompanionSlashCommand] {
        let leading = text.prefix(while: \.isWhitespace)
        let atStart = leading.endIndex == text.endIndex || leading.count >= token.start
        let query = token.query.lowercased()
        return Array(commands.lazy.filter { (atStart || !$0.startOnly) && $0.name.lowercased().hasPrefix(query) }.prefix(limit))
    }

    /// Replaces the word with `/name ` and returns the draft and the caret after the space. A space already after
    /// the word is reused rather than doubled.
    static func pick(_ command: CompanionSlashCommand, text: String, token: CompanionSlashToken) -> (text: String, caret: Int) {
        let before = text.prefix(token.start)
        var after = text.dropFirst(token.end)
        if after.first == " " { after = after.dropFirst() }
        let inserted = "/\(command.name) "
        return (String(before) + inserted + after, token.start + inserted.count)
    }

    /// Return picks once a name is started and isn't already typed in full, as on the desktop; Tab always picks.
    static func returnPicks(_ token: CompanionSlashToken, highlighted: CompanionSlashCommand) -> Bool {
        !token.query.isEmpty && !CompanionRawPath.sameUTF8(token.query, highlighted.name)
    }

}
