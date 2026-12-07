import Foundation
import Testing

/// Static references make this independent of test execution order and filters. A generic decode-all loop is not consumption.
@Suite struct AnnexContractFixtureUsageTests {
    @Test func everyIndexedFixtureHasAContractTestReference() throws {
        let tests = AnnexContract.directory.deletingLastPathComponent().deletingLastPathComponent()
        let ownFile = URL(fileURLWithPath: #filePath).standardizedFileURL
        // Skip comments, capturing only quoted literals. Command matrices list full filenames before deriving command types.
        let tokens = try NSRegularExpression(pattern: #"//[^\n]*|/\*[\s\S]*?\*/|"([^"\\]*(?:\\.[^"\\]*)*)""#)
        var references: Set<String> = []
        for target in ["ClubhouseTransportTests", "CompanionDomainTests"] {
            let sources = try FileManager.default.contentsOfDirectory(
                at: tests.appending(path: target), includingPropertiesForKeys: nil
            ).filter { $0.lastPathComponent.hasSuffix("Tests.swift") && $0.standardizedFileURL != ownFile }
            for source in sources.sorted(by: { $0.path < $1.path }) {
                let text = try String(contentsOf: source, encoding: .utf8)
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                for match in tokens.matches(in: text, range: range) {
                    if let literal = Range(match.range(at: 1), in: text) {
                        references.insert(String(text[literal]))
                    }
                }
            }
        }
        let indexed = Set(try AnnexContract.files())
        let unused = indexed.subtracting(references).sorted()
        #expect(unused.isEmpty, "Fixtures without a contract test reference: \(unused). Add a test before vendoring the fixture.")
    }
}
