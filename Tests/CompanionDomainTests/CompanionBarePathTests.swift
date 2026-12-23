import Testing
@testable import CompanionDomain

@Suite struct CompanionBarePathTests {
    private let path = "/Volumes/Sample/Workspace/.clubhouse/agents/Sample-Helper/sample-page.html"

    @Test(arguments: ["paragraph", "prose", "list", "punctuation", "line"])
    func worktreeAbsolutePathSurvivesDetectionEligibilityAndStat(_ form: String) {
        let text: String
        switch form {
        case "prose": text = "Here is the file: \(path)"
        case "list": text = "- \(path)"
        case "punctuation": text = "The file is (\(path))."
        case "line": text = "See \(path):42:7."
        default: text = "Here is the file path:\n\n\(path)"
        }
        let references = CompanionContentReference.files(in: text)
        #expect(references.count == 1)
        #expect(references.flatMap { $0.statPaths() } == [path])
        let roots = CompanionContentRoots(paths: ["/Volumes/Sample/Workspace"])
        #expect(CompanionContentReference.offered(references, richContentAvailable: true, roots: roots) == references)
        var cache = CompanionFileStatCache()
        let generation = cache.begin()
        #expect(references.allSatisfy { !$0.statConfirmed(in: cache) })
        let batch = cache.nextBatch(references.flatMap { $0.statPaths() }, generation: generation)
        #expect(batch == [path])
        cache.complete(batch, confirmed: [path], generation: generation)
        #expect(references.allSatisfy { $0.statConfirmed(in: cache) })
    }

    @Test func onlyNamesWithARealExtensionAreFiles() {
        let files = ["notes.md", "a_b-c.swift", "archive.tar.gz", "_x.h264", "page.abcdefghij"]
        let words = ["word", "v1.2.3", "1.2.3-rc.1", "notes.10", "a.b", "page.abcdefghijk", "e.g.", "end...", ".env", "x.md_", "x.a-b", "x.tar\u{2028}"]
        for name in files {
            #expect(CompanionContentReference.files(in: "See \(name).") == [.file(name)], "\(name)")
            #expect(CompanionContentReference.files(in: "See `\(name)`") == [.file(name)], "\(name)")
        }
        for name in words {
            #expect(CompanionContentReference.files(in: "See \(name) now") == [], "\(name)")
            #expect(CompanionContentReference.files(in: "See `\(name)` now") == [], "\(name)")
        }
    }

    @Test func aRepeatedPathIsOfferedOnceAndEachSyntaxIsJudgedOnItsOwn() {
        // `a/b` is a path in a code span but not as a bare word, so the first answer can't stand for both.
        #expect(CompanionContentReference.files(in: "a/b then `a/b` then a/b") == [.file("a/b")])
        // Swift calls these two names equal, but only the second is a file name to the pattern.
        let accented = CompanionContentReference.files(in: "`\u{E9}a.html` `e\u{301}a.html`")
        #expect(accented.map { Array($0.label.unicodeScalars) } == [Array("e\u{301}a.html".unicodeScalars)])
        let log = String(repeating: "Sources/App/main.swift:12: warning\n", count: 50) + "Sources/App/other.swift:3: error"
        #expect(CompanionContentReference.files(in: log) == [.file("Sources/App/main.swift"), .file("Sources/App/other.swift")])
    }
}
