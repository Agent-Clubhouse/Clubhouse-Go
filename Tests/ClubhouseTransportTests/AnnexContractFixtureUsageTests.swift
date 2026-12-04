import Foundation
import Testing

/// Static references make this independent of test execution order and filters. A generic decode-all loop is not consumption.
@Suite struct AnnexContractFixtureUsageTests {
    // Intentionally lack dedicated contract assertions; keep these gaps visible rather than counting the decode-all smoke test.
    private static let intentionallyUnused: [String: String] = [
        "chat-file-detection.json": "Desktop file candidates are not consumed by the phone; outside chat controls (#756).",
        "chat-stat.json": "Desktop file stat is not implemented by the phone; outside chat controls (#756).",
        "command-receipts-v1.json": "Receipt recovery is deferred to #760.",
        "commands/agent.deleteWithPatch.json": "Dark desktop deletion contract; not advertised for phones (#743).",
        "commands/agent.restart.json": "Agent restart is not implemented by the phone (#743).",
        "commands/dispatcher.restart.json": "Dispatcher restart is not implemented by the phone (#743).",
        "commands/group.create.json": "Group create is deferred to #741 and receipt recovery in #760.",
        "commands/handoff.cancel.json": "Handoff controls are deferred to #741.",
        "commands/handoff.offer.json": "Handoff controls are deferred to #741.",
        "commands/handoff.respond.json": "Handoff controls are deferred to #741.",
        "delete-with-patch-dark.json": "Dark desktop deletion contract; not advertised for phones (#743).",
        "execution-policy-v1.json": "Execution-policy settings are deferred to #760.",
        "file-attachments-v1.json": "File attachments beyond images are not implemented by the phone (#743).",
        "group-create-v1.json": "Group create is deferred to #741.",
        "helper-follow-ups.json": "Helper follow-up operations lack dedicated phone consumption (#743).",
        "project-files-v1.json": "Project file APIs lack dedicated phone consumption (#743).",
        "project-maintenance-v1.json": "Project maintenance APIs lack dedicated phone consumption (#743).",
        "project-management-v1.json": "Project management APIs lack dedicated phone consumption (#743).",
        "reviewed-grant-answers.json": "Reviewed grant-answer extensions lack dedicated phone consumption (#743).",
        "canvas-route.json": "Canvas route responses have no dedicated phone contract test.",
        "chat-snapshot-errors.json": "Read failures use synthetic transport responses, not this recorded error matrix.",
        "dispatcher-requests.json": "Dispatcher request cases have no dedicated phone contract test.",
        "pairing-revoke.json": "Revocation uses synthetic transport/registry cases, not this recorded response.",
        "pairing.json": "Pairing tests use throwaway real identities; the recording has redacted credentials."
    ]

    @Test func everyIndexedFixtureHasAContractTestReferenceOrAnExplicitException() throws {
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
        let allowed = Set(Self.intentionallyUnused.keys)
        #expect(allowed.isSubset(of: indexed), "Remove exceptions for fixtures no longer indexed: \(allowed.subtracting(indexed).sorted())")
        #expect(allowed.isDisjoint(with: references), "Remove exceptions now referenced by tests: \(allowed.intersection(references).sorted())")
        let unused = indexed.subtracting(references).subtracting(allowed).sorted()
        #expect(unused.isEmpty, "Fixtures without a contract test reference: \(unused). Add a test or a documented exception.")
    }
}
