import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

// The composer's `/` menu, matching the desktop's `slashTokenAt` and filter (`Composer.tsx`, #2135).

private func json(_ text: String) -> AnnexJSON { try! JSONDecoder().decode(AnnexJSON.self, from: Data(text.utf8)) }
private func event(_ type: String, _ seq: Int64, session: String = "s1", _ data: String) -> AnnexJSON {
    json(#"{"sessionId":"\#(session)","seq":\#(seq),"type":"\#(type)","data":\#(data)}"#)
}
private let compact = CompanionSlashCommand(name: "compact", description: "Compact the context", startOnly: true)
private let clear = CompanionSlashCommand(name: "clear", startOnly: true)
private let review = CompanionSlashCommand(name: "review", inputHint: "<pr>")
private let commands = [compact, clear, review, .init(name: "Code-review")]

// Tests express carets in Characters. The editor already supplies a String.Index.
extension CompanionSlashMenu {
    static func token(in text: String, caret: Int) -> CompanionSlashToken? {
        guard caret >= 0, let index = text.index(text.startIndex, offsetBy: caret, limitedBy: text.endIndex) else { return nil }
        return token(in: text, at: index)
    }
}

/// The draft with `|` marking the caret.
private func token(_ marked: String) -> CompanionSlashToken? {
    let caret = marked.distance(from: marked.startIndex, to: marked.firstIndex(of: "|")!)
    return CompanionSlashMenu.token(in: marked.replacingOccurrences(of: "|", with: ""), caret: caret)
}

struct CompanionSlashTokenTests {
    @MainActor @Test func repeatedBodyConsumersComputeOncePerDraftOrCaretChange() {
        let cache = CompanionSlashTokenCache()
        var text = "/c"
        for _ in 0..<7 { #expect(cache.token(in: text, caret: .end)?.query == "c") }
        #expect(cache.computationCount == 1)
        text += "o"
        for _ in 0..<7 { #expect(cache.token(in: text, caret: .end)?.query == "co") }
        #expect(cache.computationCount == 2)
        let middle = text.index(after: text.startIndex)
        for _ in 0..<7 { #expect(cache.token(in: text, caret: .selection(middle..<middle))?.query == "") }
        #expect(cache.computationCount == 3)
        #expect(cache.token(in: text, caret: .selection(text.startIndex..<text.endIndex)) == nil)
        #expect(cache.token(in: text, caret: .unavailable) == nil)
        #expect(cache.computationCount == 5)
    }

    @MainActor @Test func cachedTokensPreserveUnicodeAndExactDraftReplacement() {
        let cache = CompanionSlashTokenCache()
        for text in ["👩🏽‍💻 /ré", "👩🏽‍💻 /re\u{301}", "👩🏽‍💻 /re\u{301}", "no /usr/bin", "🙂 /"] {
            #expect(cache.token(in: text, caret: .end) == CompanionSlashMenu.token(in: text, caret: text.count))
        }
        #expect(cache.computationCount == 4, "Canonical equality must not reuse offsets/query from different bytes")
        #expect(CompanionComposerText(text: "é") != CompanionComposerText(text: "e\u{301}"))
    }

    @MainActor @Test func bridgedDraftEditsKeepExactQueryBytes() throws {
        let cache = CompanionSlashTokenCache()
        let prefix = String(repeating: "Notes 👩🏽‍💻\n", count: 64)
        for query in ["ré", "re\u{301}", "re\u{300}", "a\u{301}\u{323}", "a\u{323}\u{301}", "ré"] {
            let native = prefix + "/" + query
            let draft = NSString(string: native) as String
            let previous = cache.computationCount
            for text in [draft, draft, NSString(string: native) as String, native] {
                let word = try #require(cache.token(in: text, caret: .end))
                #expect(word.query.utf8.elementsEqual(query.utf8))
                #expect(word.start == prefix.count && word.end == native.count)
            }
            #expect(cache.computationCount == previous + 1)
        }
    }

    #if canImport(Darwin)
    @MainActor @Test func selectionDoesNotReuseAnIndexAcrossStorageEncodings() throws {
        let cache = CompanionSlashTokenCache()
        let native = "é /review " + String(repeating: "café 🙂\n", count: 64)
        let bridged = NSString(string: native) as String
        try #require(native.isContiguousUTF8 && !bridged.isContiguousUTF8)
        #expect(CompanionComposerText(text: native) == CompanionComposerText(text: bridged))

        // The first é takes two UTF-8 bytes but only one UTF-16 code unit.
        // The offset 5 therefore means after "r" in one draft and after "re" in the other.
        let r = native.index(native.startIndex, offsetBy: 4)
        let re = bridged.index(bridged.startIndex, offsetBy: 5)
        #expect(cache.token(in: native, caret: .selection(r..<r))?.query == "r")
        #expect(cache.token(in: bridged, caret: .selection(re..<re))?.query == "re")
        #expect(cache.token(in: native, caret: .selection(r..<r))?.query == "r")
        #expect(cache.computationCount == 3)

        let changed = NSString(string: "è" + native.dropFirst()) as String
        #expect(CompanionComposerText(text: changed) != CompanionComposerText(text: bridged))
        #expect(CompanionComposerText(text: changed) != CompanionComposerText(text: native))
    }
    #endif

    @MainActor @Test func aSlashInsideAGraphemeDoesNotBecomeAPathSeparator() throws {
        let cache = CompanionSlashTokenCache()
        // U+0600 joins the following slash. Only the first slash stands alone.
        let draft = "/a\u{0600}/x "
        let caret = draft.index(after: draft.startIndex)
        let middle = try #require(cache.token(in: draft, caret: .selection(caret..<caret)))
        #expect(middle == .init(start: 0, end: 4, query: ""))
        let end = draft.index(before: draft.endIndex)
        let whole = try #require(cache.token(in: draft, caret: .selection(end..<end)))
        #expect(whole.query.utf8.elementsEqual("a\u{0600}/x".utf8))
        #expect(cache.token(in: "/a/x", caret: .end) == nil)
        #expect(cache.token(in: "/\u{301}re", caret: .end) == nil)
    }

    @MainActor @Test func pickingInsideAPastedDraftPreservesTheCaretAndBytes() throws {
        let prefix = String(repeating: "É 👩🏽‍💻 e\u{301} 🇨🇦\r\n", count: 512)
        let suffix = " \u{0600}text \u{301}e\u{301}"
        let draft = prefix + "/revision" + suffix
        let index = draft.index(draft.startIndex, offsetBy: prefix.count + 3)
        let cache = CompanionSlashTokenCache()
        let word = try #require(cache.token(in: draft, caret: .selection(index..<index)))
        #expect(word == .init(start: prefix.count, end: prefix.count + 9, query: "re"))
        let picked = CompanionSlashMenu.pick(review, text: draft, token: word)
        #expect(picked.text.utf8.elementsEqual((prefix + "/review" + suffix).utf8))
        #expect(picked.caret == prefix.count + 8)
    }

    @Test func aSlashWordAtTheStartOrAfterWhitespaceIsAToken() {
        #expect(token("/|") == .init(start: 0, end: 1, query: ""))
        #expect(token("/com|") == .init(start: 0, end: 4, query: "com"))
        #expect(token("yes and /re|") == .init(start: 8, end: 11, query: "re"))
        #expect(token("first line\n/c|") == .init(start: 11, end: 13, query: "c"))
        // The caret inside the word: the whole word is replaced on a pick.
        #expect(token("/co|mpact now") == .init(start: 0, end: 8, query: "co"))
    }

    @Test func pathsAndMidWordSlashesAreNotTokens() {
        #expect(token("src/app|") == nil)
        #expect(token("/usr/bin|") == nil)
        #expect(token("/usr|/bin") == nil)
        #expect(token("and/|") == nil)
        #expect(token("/compact |") == nil, "A space ends the word")
        #expect(token("|/compact") == nil, "The caret before the slash")
        #expect(token("plain text|") == nil)
        #expect(CompanionSlashMenu.token(in: "/x", caret: 5) == nil)
    }

    @Test func emojiAndAccentsCountAsOneCharacter() {
        #expect(token("👋🏽 /é|") == .init(start: 2, end: 4, query: "é"))
    }
}

struct CompanionSlashMatchTests {
    private func names(_ marked: String, _ list: [CompanionSlashCommand] = commands) -> [String] {
        let text = marked.replacingOccurrences(of: "|", with: "")
        guard let token = token(marked) else { return [] }
        return CompanionSlashMenu.matches(list, text: text, token: token).map(\.name)
    }

    @Test func prefixMatchesIgnoreCaseInTheSessionsOrder() {
        #expect(names("/|") == ["compact", "clear", "review", "Code-review"])
        #expect(names("/c|") == ["compact", "clear", "Code-review"])
        #expect(names("/CO|") == ["compact", "Code-review"])
        #expect(names("/view|").isEmpty, "Prefix, not substring")
    }

    @Test func startOnlyCommandsAreOfferedOnlyAtTheStart() {
        #expect(names("   /c|") == ["compact", "clear", "Code-review"], "Leading whitespace is still the start")
        #expect(names("please /c|") == ["Code-review"])
        #expect(names("line\n/|") == ["review", "Code-review"])
    }

    @Test func atMostEight() {
        let many = (0..<20).map { CompanionSlashCommand(name: "skill-\($0)") }
        #expect(names("/s|", many) == (0..<8).map { "skill-\($0)" })
    }
}

struct CompanionSlashPickTests {
    private func pick(_ command: CompanionSlashCommand, _ marked: String) -> String {
        let text = marked.replacingOccurrences(of: "|", with: "")
        let result = CompanionSlashMenu.pick(command, text: text, token: token(marked)!)
        var shown = result.text
        shown.insert("|", at: shown.index(shown.startIndex, offsetBy: result.caret))
        return shown
    }

    @Test func pickingInsertsTheNameAndASpaceWithTheCaretAfterIt() {
        #expect(pick(compact, "/co|") == "/compact |")
        #expect(pick(review, "yes and /r|") == "yes and /review |")
        #expect(pick(review, "/|") == "/review |")
    }

    @Test func theWholeWordIsReplacedAndAFollowingSpaceIsReused() {
        #expect(pick(compact, "/co|mp now") == "/compact |now")
        #expect(pick(review, "/r| 42") == "/review |42")
        #expect(pick(review, "/r|\nmore") == "/review |\nmore")
    }

    @Test func returnPicksOnlyOnceANameIsStartedAndNotComplete() {
        #expect(!CompanionSlashMenu.returnPicks(.init(start: 0, end: 1, query: ""), highlighted: compact), "\"yes and /\" sends as typed")
        #expect(CompanionSlashMenu.returnPicks(.init(start: 0, end: 3, query: "co"), highlighted: compact))
        #expect(!CompanionSlashMenu.returnPicks(.init(start: 0, end: 8, query: "compact"), highlighted: compact))
    }

}

struct CompanionSlashCommandDecodingTests {
    @Test func listsKeepUsableNamesOnceAndOptionalText() {
        let list = CompanionSlashCommand.list(json(#"""
        [{"name":"compact","description":"Compact","inputHint":"<how>","startOnly":true},
         {"name":"review","description":"","startOnly":"yes"},{"name":""},{"name":"two words"},{"description":"no name"},
         {"name":"compact","description":"duplicate"},7,null]
        """#))
        #expect(list == [.init(name: "compact", description: "Compact", inputHint: "<how>", startOnly: true), .init(name: "review")])
        #expect(CompanionSlashCommand.list(json(#"{"name":"x"}"#)).isEmpty)
        #expect(CompanionSlashCommand.list(nil).isEmpty)
    }

    @Test func listsAreCapped() {
        let many = (0..<300).map { #"{"name":"c\#($0)"}"# }.joined(separator: ",")
        #expect(CompanionSlashCommand.list(json("[\(many)]")).count == CompanionSlashCommand.maximumCount)
    }

    @Test func commandsAvailableReplacesTheListAndANewSessionClearsIt() {
        var projection = CompanionChatProjector()
        projection.apply(event("session_started", 1, #"{"capabilities":{"slashCommands":true}}"#))
        #expect(projection.capabilities.contains(.slashCommands) && projection.slashCommands.isEmpty)
        projection.apply(event("commands_available", 2, #"{"commands":[{"name":"compact","startOnly":true},{"name":"review"}]}"#))
        #expect(projection.slashCommands.map(\.name) == ["compact", "review"])
        projection.apply(event("commands_available", 3, #"{"commands":[{"name":"review"}]}"#))
        #expect(projection.slashCommands.map(\.name) == ["review"])
        projection.apply(event("session_info", 4, #"{"capabilities":{"slashCommands":false}}"#))
        #expect(!projection.capabilities.contains(.slashCommands))
        projection.apply(event("session_started", 1, session: "s2", #"{}"#))
        #expect(projection.slashCommands.isEmpty)
    }
}
