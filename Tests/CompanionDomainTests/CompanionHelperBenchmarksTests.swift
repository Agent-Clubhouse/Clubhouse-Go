import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@Suite struct CompanionHelperBenchmarksTests {
    private typealias Routing = CompanionHelperRouting
    private let catalog = CompanionBenchmarkCatalog.bundled

    private func dataset(_ id: String = "frontiercode-2.0") throws -> CompanionBenchmarkDataset {
        try #require(catalog.benchmarks.first { $0.id == id })
    }
    private func cell(_ model: String, _ effort: String?) -> Routing.Cell {
        .init(effective: .init(model: model, effort: effort), source: "custom", state: "valid", editable: true)
    }
    private func claude(_ cells: [String: Routing.Cell], models: [Routing.Model] = []) -> Routing.Provider {
        .init(autoEligible: true, models: models, cells: cells,
              resolvedModelIDs: ["haiku": "claude-haiku-5-5", "sonnet": "claude-sonnet-5-6", "opus": "claude-opus-5-6[1m]"])
    }
    private func routing(_ providers: [String: Routing.Provider]) -> Routing { .init(revision: "1", labels: [:], providers: providers) }
    private var offered: [Routing.Model] {
        ["haiku", "sonnet", "opus"].map { .init(id: $0, label: $0, efforts: ["low", "medium", "high", "xhigh", "max"]) }
    }
    private var presets: [String: Routing.Cell] {
        ["minimum": cell("haiku", "low"), "easy": cell("haiku", "low"), "medium": cell("sonnet", "medium"),
         "hard": cell("opus", "high"), "maximum": cell("opus", "max")]
    }

    // MARK: Catalog

    @Test func bundledCatalogIsTheReviewedRevision() throws {
        #expect(catalog.validationErrors().isEmpty)
        #expect(catalog.catalogRevision == "2026.12.21-2" && catalog.asOf == "2026-12-21")
        #expect(catalog.benchmarks.map(\.title) == ["FrontierCode 2.0", "SWE-bench Verified mini-SWE-agent bash-only", "Terminal-Bench 4.1"])
        #expect(catalog.benchmarks.map(\.metricLabel) == ["Rubric score", "Resolved rate", "Resolution rate"])
        #expect(catalog.benchmarks.map(\.entries.count) == [70, 4, 15])
    }

    @Test func frontierCodeKeepsEveryNativeRow() throws {
        let entries = try dataset().entries
        #expect(Dictionary(grouping: entries, by: \.provider).mapValues(\.count) == ["antigravity-cli": 15, "claude-code": 30, "codex-cli": 25])
        #expect(Set(entries.map(\.harness)) == ["Antigravity CLI", "Claude Code", "OpenAI Codex"])
        #expect(Set(entries.map(\.id)).count == 70)
        #expect(entries.allSatisfy { $0.scorePct != nil && $0.costUSDPerTask != nil && $0.costBasis == .measured })
        let opus = try #require(entries.first { $0.canonicalModelID == "claude-opus-5.6" && $0.effort == "xhigh" })
        #expect(opus.scorePct == 57.6 && opus.costUSDPerTask == 3.12)
    }

    @Test func metricLabelIsRequired() throws {
        let start = try #require(CompanionHelperBenchmarkCatalogSource.json.range(of: #"      "metricLabel": "Rubric score","#))
        let missing = CompanionHelperBenchmarkCatalogSource.json.replacingCharacters(in: start, with: "")
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(CompanionBenchmarkCatalog.self, from: Data(missing.utf8)) }
        var blank = catalog
        blank.benchmarks[0].metricLabel = " "
        #expect(blank.validationErrors() == ["frontiercode-2.0.metricLabel must be non-empty text"])
    }

    @Test func validationRejectsInconsistentRows() {
        var broken = catalog
        broken.benchmarks[0].entries[0].scorePct = 101
        broken.benchmarks[0].entries[1].costUSDPerTask = nil
        broken.benchmarks[0].entries[2].modelVersion = "9"
        broken.benchmarks[0].entries[4] = broken.benchmarks[0].entries[3]
        broken.benchmarks[0].entries[5].aliases = ["opus"]
        broken.benchmarks[0].entries[6].sourceURL = "http://example.com"
        let errors = broken.validationErrors()
        #expect(errors.count == 6, "\(errors)")
    }

    // MARK: Matching

    @Test(arguments: [
        ("claude-opus-5-6[1m]", "claude-opus-5.6", nil), ("CLAUDE_OPUS_5_6", "claude-opus-5.6", nil),
        ("gpt-6.1-sol-high", "gpt-6.1-sol", "high"), ("gemini-4-neon", "gemini-4-neon", nil),
        ("gemini-helium-low", "gemini-helium", "low"), ("copilot-fusion", "copilot-fusion", nil), ("opus", "opus", nil),
    ] as [(String, String, String?)])
    func parsesModelIdentity(id: String, base: String, effort: String?) throws {
        let identity = try #require(CompanionModelIdentity(id))
        #expect(identity.modelBase == base && identity.embeddedEffort == effort)
    }

    @Test func rejectsTextThatIsNotAModelID() {
        for id in ["", "6-sol", "gpt 6", "gpt--6", "gpt-6/sol"] { #expect(CompanionModelIdentity(id) == nil, "\(id)") }
    }

    @Test func matchesExactAliasAndResolvedModels() throws {
        let data = try dataset()
        func kind(_ match: CompanionBenchmarkMatch) -> CompanionBenchmarkMatch.Kind? { if case .matched(let kind, _) = match { kind } else { nil } }
        let exact = data.match(provider: "codex-cli", model: .init("gpt-6.1-sol"), effort: "high")
        #expect(kind(exact) == .exact && exact.entry?.scorePct == 35.1)
        #expect(kind(data.match(provider: "claude-code", model: .init("claude-opus-5-6"), effort: "low")) == .alias)
        let resolved = data.match(provider: "claude-code", model: .init("opus", resolvedID: "claude-opus-5-6[1m]"), effort: "low")
        #expect(kind(resolved) == .alias && resolved.entry?.scorePct == 56.2)
        #expect(data.match(provider: "antigravity-cli", model: .init("gemini-4-neon-high"), effort: nil).entry?.scorePct == 46.2)
        let swe = try dataset("swe-bench-verified-mini").match(provider: "codex-cli", model: .init("gpt-5.2"), effort: nil)
        #expect(kind(swe) == .effortDefault && swe.entry?.effort == "high")
        var duplicate = try dataset("swe-bench-verified-mini")
        duplicate.entries.append(try #require(swe.entry))
        #expect(duplicate.match(provider: "codex-cli", model: .init("gpt-5.2"), effort: nil) == .unbenchmarked(.ambiguous))
    }

    @Test func neverGuessesAMatch() throws {
        let data = try dataset()
        #expect(data.match(provider: "claude-code", model: .init("opus"), effort: "high") == .unbenchmarked(.ambiguous))
        #expect(data.match(provider: "claude-code", model: .init("haiku"), effort: "high") == .unbenchmarked(.modelNotInBenchmark))
        #expect(data.match(provider: "claude-code", model: .init("claude-opus-5.7"), effort: "high") == .unbenchmarked(.modelNotInBenchmark))
        #expect(data.match(provider: "codex-cli", model: .init("gpt-6.1-sol"), effort: nil) == .unbenchmarked(.effortNotBenchmarked))
        #expect(data.match(provider: "copilot-cli", model: .init("claude-opus-5.6"), effort: "high") == .unbenchmarked(.modelNotInBenchmark))
        #expect(data.match(provider: "future-cli", model: .init("gpt-6.1-sol"), effort: "high") == .unbenchmarked(.unknownProvider))
        #expect(data.match(provider: "codex-cli", model: nil, effort: nil) == .unbenchmarked(.noEffectiveModel))
    }

    @Test func sharedPatternsKeepProviderModelAndEffortFailuresDistinct() throws {
        var data = try dataset()
        let row = try #require(data.entries.first { $0.canonicalModelID == "claude-opus-5.6" && $0.effort == "high" })
        data.entries = [row, row]
        let patterns = CompanionModelIdentity.Patterns()
        let opus = CompanionBenchmarkDataset.Selection("claude-opus-5.6", using: patterns)
        let alias = CompanionBenchmarkDataset.Selection("opus-high", resolvedID: "claude-opus-5-6[1m]", using: patterns)
        #expect(data.match(provider: "claude-code", model: alias, effort: "high") == .unbenchmarked(.ambiguous))
        #expect(data.match(provider: "claude-code", model: opus, effort: "low") == .unbenchmarked(.effortNotBenchmarked))
        #expect(data.match(provider: "codex-cli", model: opus, effort: "high") == .unbenchmarked(.modelNotInBenchmark))
        data.entries.removeLast()
        #expect(data.match(provider: "claude-code", model: alias, effort: nil) == .matched(.alias, row))
        let live = CompanionBenchmarkDataset.Selection("opus-low", resolvedID: "claude-opus-5-6-high", using: patterns)
        #expect(data.match(provider: "claude-code", model: live, effort: nil) == .matched(.alias, row))
        #expect(data.match(provider: "claude-code", model: live, effort: "low") == .unbenchmarked(.effortNotBenchmarked))
    }

    @Test func unknownProvidersKeepPresetLabelsWithoutPlottingTheirOffers() throws {
        var provider = claude(["easy": cell("opus", "low"), "medium": cell("opus-high", nil),
                               "hard": cell("?", nil)], models: offered)
        provider.resolvedModelIDs["opus-high"] = "bad id"
        provider.resolvedModelIDs["?"] = "bad id"
        let data = try dataset()
        let view = CompanionHelperParetoView(routing: routing(["future-cli": provider]), dataset: data)
        #expect(view.presets.map(\.effort) == [nil, "low", "high", nil, nil])
        #expect(view.presets.allSatisfy { $0.match == .unbenchmarked(.unknownProvider) })
        #expect(view.marks.isEmpty && view.regressions.isEmpty && view.frontiers.isEmpty)
        let invalid = CompanionBenchmarkDataset.Selection("?", resolvedID: "bad id")
        #expect(data.match(provider: "claude-code", model: invalid, effort: nil) == .unbenchmarked(.noEffectiveModel))
    }

    @Test func offeredEffortsKeepFirstAppearanceAfterPresets() throws {
        let models: [Routing.Model] = [
            .init(id: "opus", label: "Opus", efforts: ["max", "high", "max", "missing", "low"]),
            .init(id: "claude-opus-5.6-medium", label: "Opus medium", efforts: [])
        ]
        var provider = claude(["hard": cell("opus-low", nil)], models: models)
        provider.resolvedModelIDs["opus-low"] = "claude-opus-5-6-high"
        let view = try CompanionHelperParetoView(routing: routing(["claude-code": provider]), dataset: dataset())
        #expect(view.presets.first { $0.level == .hard }?.effort == "high")
        #expect(view.marks.map(\.entry.effort) == ["high", "max", "low", "medium"])
        #expect(view.marks.map(\.levels) == [[.hard], [], [], []])
    }

    // MARK: Pareto analysis

    @Test func frontierKeepsOnlyUnbeatenModels() throws {
        let view = try CompanionHelperParetoView(routing: routing(["claude-code": claude(presets, models: offered)]), dataset: dataset())
        #expect(view.marks.count == 15)
        #expect(view.frontiers.count == 1)
        #expect(view.frontiers[0].map { "\($0.entry.modelVersion) \($0.entry.modelFamily.dropFirst(7)) \($0.entry.effort)" } == [
            "5.5 haiku low", "5.5 haiku medium", "5.5 haiku high", "5.5 haiku xhigh", "5.5 haiku max",
            "5.6 sonnet low", "5.6 sonnet medium", "5.6 sonnet high", "5.6 opus low", "5.6 opus xhigh"])
        for (cheaper, dearer) in zip(view.frontiers[0], view.frontiers[0].dropFirst()) {
            #expect(cheaper.cost < dearer.cost && cheaper.score < dearer.score)
        }
    }

    @Test func presetsSharingAnObservationShareOneMark() throws {
        let view = try CompanionHelperParetoView(routing: routing(["claude-code": claude(presets)]), dataset: dataset())
        #expect(view.marks.map(\.levels) == [[.minimum, .easy], [.medium], [.hard], [.maximum]])
        #expect(view.presets.count == 5)
    }

    @Test func dominationNamesPresetsAndTheStrongestOfferedModel() throws {
        let data = try dataset()
        let view = CompanionHelperParetoView(routing: routing(["claude-code": claude(presets, models: offered)]), dataset: data)
        let hard = try #require(view.marks.first { $0.levels == [.hard] })
        #expect(view.warnings(for: hard) == ["Strictly dominated on rubric score and cost by Claude Code claude-opus-5.6 · low, which isn’t assigned."])
        let maximum = try #require(view.marks.first { $0.levels == [.maximum] })
        #expect(view.warnings(for: maximum) == ["Strictly dominated on rubric score and cost by Claude Code claude-opus-5.6 · xhigh, which isn’t assigned."])
        let medium = try #require(view.marks.first { $0.levels == [.medium] })
        #expect(view.warnings(for: medium).isEmpty && view.isOnFrontier(medium) && !view.isOnFrontier(hard))
        #expect(view.summary.contains("2 presets have a warning"))
    }

    @Test func reportsFlatAndDownwardSteps() throws {
        var cells = presets
        cells["medium"] = cell("opus", "medium")
        cells["hard"] = cell("opus", "max")
        cells["maximum"] = cell("claude-fable-5-2", "xhigh")
        let view = try CompanionHelperParetoView(routing: routing(["claude-code": claude(cells)]), dataset: dataset())
        #expect(view.regressions == [.init(provider: "claude-code", from: .medium, to: .hard, isFlat: true),
                                     .init(provider: "claude-code", from: .hard, to: .maximum, isFlat: false)])
        let hard = try #require(view.marks.first { $0.levels == [.hard] })
        #expect(view.warnings(for: hard) == ["Higher cost; no measured rubric score gain (Medium → Hard).",
                                             "Strictly dominated on rubric score and cost by Claude Code Medium."])
    }

    @Test func wordingFollowsTheDatasetMetric() throws {
        var cells = presets
        cells["medium"] = cell("claude-sonnet-5.5", "max")
        cells["hard"] = cell("claude-opus-5.5", "max")
        cells["easy"] = cell("claude-fable-5.2", "max")
        for data in catalog.benchmarks {
            let view = CompanionHelperParetoView(routing: routing(["claude-code": claude(cells)]), dataset: data)
            let text = ([view.summary] + view.marks.flatMap { view.warnings(for: $0) } + view.presets.map { $0.match.provenance(metricLabel: data.metricLabel) })
                .joined(separator: " ").lowercased()
            #expect(text.contains(data.metricLabel.lowercased()))
            #expect(!text.contains("success") && !text.contains("pass rate"))
            for other in catalog.benchmarks where other.id != data.id { #expect(!text.contains(other.metricLabel.lowercased())) }
        }
    }

    @Test func differentHarnessesAreNeverRankedTogether() throws {
        let codex = Routing.Provider(autoEligible: true, models: [], cells: ["hard": cell("gpt-6.1-sol", "high")])
        let page = routing(["claude-code": claude(presets), "codex-cli": codex, "copilot-cli": .init(autoEligible: false, models: [], cells: [:])])
        let view = try CompanionHelperParetoView(routing: page, dataset: dataset())
        #expect(view.frontiers.count == 2)
        let sol = try #require(view.marks.first { $0.entry.provider == "codex-cli" })
        // Sonnet at medium is cheaper and scores higher, but in another harness.
        #expect(view.isOnFrontier(sol) && view.warnings(for: sol).isEmpty)
        let hidden = try CompanionHelperParetoView(routing: page, dataset: dataset(), hiddenProviders: ["claude-code"])
        #expect(hidden.marks == [sol] && hidden.presets.allSatisfy { $0.provider == "codex-cli" })
        #expect(CompanionHelperParetoView.providers(in: page).map(\.id) == ["claude-code", "codex-cli"])
    }

    @Test func missingCostIsListedButNotPlotted() throws {
        let data = try dataset("swe-bench-verified-mini")
        let view = CompanionHelperParetoView(routing: routing(["claude-code": claude(["hard": cell("claude-sonnet-4.5", "high")])]), dataset: data)
        #expect(view.marks.isEmpty && view.frontiers.isEmpty)
        let hard = try #require(view.presets.first { $0.level == .hard })
        #expect(hard.match.provenance(metricLabel: data.metricLabel) == "Alias match · Approximate cost is unavailable"
                || hard.match.provenance(metricLabel: data.metricLabel) == "Exact match · Approximate cost is unavailable")
        #expect(CompanionBenchmarkFormat.cost(hard.match.entry?.costUSDPerTask) == "Unavailable")
        #expect(view.summary == "No visible model has both a measured resolved rate and a known cost.")
    }

    @Test func formatsCostAndUncertainty() throws {
        let entry = try #require(try dataset("terminal-bench-4.1").entries.first { $0.canonicalModelID == "gemini-4-carbon" })
        #expect(CompanionBenchmarkFormat.score(entry) == "64.5% ± 3.2 pp")
        #expect(CompanionBenchmarkFormat.cost(entry.costUSDPerTask) == "$4.12" && CompanionBenchmarkFormat.cost(0.0125) == "$0.0125")
    }

    @Test func decodesResolvedModelsAndProviderStatus() throws {
        let raw = #"""
        {"revision":"r","labels":{},"providers":{"claude-code":{"autoEligible":true,"enabled":true,"available":false,"cells":{
        "hard":{"source":"builtin","state":"valid","editable":true,"effective":{"model":"default","effort":"high"}}},
        "choices":{"source":"live","asOf":null,"models":[{"id":"default","label":"Default","efforts":[],"resolvedId":"claude-opus-5-6"},
        {"id":"haiku","label":"Haiku","efforts":["low"]}]}}}}
        """#
        let page = try CompanionHelperRouting(json: JSONDecoder().decode(AnnexJSON.self, from: Data(raw.utf8)))
        let provider = try #require(page.providers["claude-code"])
        #expect(provider.models.map(\.id) == ["haiku"] && provider.resolvedModelIDs == ["default": "claude-opus-5-6"])
        #expect(provider.enabled == true && provider.available == false)
        let view = try CompanionHelperParetoView(routing: page, dataset: dataset())
        #expect(view.marks.map(\.score) == [55.7])
    }
}
