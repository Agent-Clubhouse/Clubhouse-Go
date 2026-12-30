import Foundation
import Testing
import AnnexTestSupport
@testable import ClubhouseTransport

@Suite struct BehaviorSpecManifestTests {
    @Test func readmeRecordsSourceCommitAndAllDomains() throws {
        let readme = try String(
            contentsOf: BehaviorSpecFixtures.specsDirectory.appendingPathComponent("README.md"),
            encoding: .utf8
        )
        for entry in BehaviorSpecFixtures.domainManifest {
            #expect(readme.contains(entry.sourceCommit))
            #expect(readme.contains(entry.fixture))
            for feature in entry.features {
                #expect(readme.contains(feature))
            }
        }
    }

    @Test func manifestContainsAllThirteenDomainsAndThirtyFeatures() {
        // Domain 09 has two fixtures.
        #expect(BehaviorSpecFixtures.domainManifest.count == 14)
        #expect(Set(BehaviorSpecFixtures.domainManifest.map(\.domain)).count == 13)
        let features = BehaviorSpecFixtures.domainManifest.flatMap(\.features)
        #expect(features.count == 30)
        #expect(Set(features).count == features.count)
        let fixtures = BehaviorSpecFixtures.domainManifest.map(\.fixture)
        #expect(Set(fixtures).count == 14)
    }

    @Test func everyMirroredFeatureExistsAndStartsWithFeatureHeader() throws {
        let fm = FileManager.default
        let actual = try fm.contentsOfDirectory(atPath: BehaviorSpecFixtures.specsDirectory.path)
            .filter { $0.hasSuffix(".feature") }
            .sorted()
        let expected = BehaviorSpecFixtures.domainManifest.flatMap(\.features).sorted()
        #expect(actual == expected)

        for name in expected {
            let text = try BehaviorSpecFixtures.featureText(name)
            #expect(text.hasPrefix("Feature: "), "Expected Feature header in \(name)")
            #expect(text.contains("Scenario: "), "Expected Scenario in \(name)")
        }
    }

    @Test func everyMirroredFixtureExistsAndDecodesAsSchemaV1JSON() throws {
        let fm = FileManager.default
        let actual = try fm.contentsOfDirectory(atPath: BehaviorSpecFixtures.fixturesDirectory.path)
            .filter { $0.hasSuffix(".json") }
            .sorted()
        let expected = BehaviorSpecFixtures.domainManifest.map(\.fixture).sorted()
        #expect(actual == expected)

        for name in expected {
            let doc = try BehaviorSpecFixtures.json(name)
            // The 12 Shared fixtures use `schemaVersion: 1`; the 2 Go fixtures use `version: 1`.
            let versionKey = name.hasPrefix("go-") ? "version" : "schemaVersion"
            #expect(doc[versionKey] == .integer(1), "Expected \(versionKey) 1 in \(name)")
        }
    }
}
