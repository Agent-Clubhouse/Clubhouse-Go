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
}
