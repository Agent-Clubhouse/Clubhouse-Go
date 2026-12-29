import Foundation

/// Public benchmark observations bundled with the app. Reading them never uses the network.
nonisolated struct CompanionBenchmarkCatalog: Decodable, Sendable, Equatable {
    var schemaVersion: Int
    var catalogRevision: String
    var asOf: String
    var benchmarks: [CompanionBenchmarkDataset]

    static let bundled: Self = {
        do {
            let catalog = try JSONDecoder().decode(Self.self, from: Data(CompanionHelperBenchmarkCatalogSource.json.utf8))
            let errors = catalog.validationErrors()
            if errors.isEmpty { return catalog }
            assertionFailure("Invalid benchmark catalog: \(errors.joined(separator: "; "))")
        } catch {
            assertionFailure("Unreadable benchmark catalog: \(error)")
        }
        return .init(schemaVersion: 1, catalogRevision: "", asOf: "", benchmarks: [])
    }()
}

nonisolated struct CompanionBenchmarkDataset: Decodable, Identifiable, Sendable, Equatable {
    struct Source: Decodable, Sendable, Equatable {
        var label: String
        var url: String
    }
    var id: String
    var name: String
    var version: String
    var metric: String
    /// Short name of the score. Every axis, column and warning takes its wording from this.
    var metricLabel: String
    var metricUnit: String
    var taskCount: Int
    var harnessSummary: String
    var costCurrency: String
    var costDenominator: String
    var costMethodology: String
    var snapshotDate: String
    var sources: [Source]
    var attribution: String
    var entries: [CompanionBenchmarkEntry]
    var title: String { "\(name) \(version)" }
}

nonisolated struct CompanionBenchmarkEntry: Decodable, Identifiable, Sendable, Equatable {
    enum CostBasis: String, Decodable, Sendable {
        case measured = "measured-api-equivalent"
        case estimated = "estimated-api-equivalent"
        case unavailable
        var label: String {
            switch self {
            case .measured: "Measured API-equivalent cost"
            case .estimated: "Estimated API-equivalent cost"
            case .unavailable: "Unavailable"
            }
        }
    }
    var provider: String
    var modelFamily: String
    var modelVersion: String
    var canonicalModelID: String
    var aliases: [String]
    var effort: String
    var isDefaultEffort: Bool
    var harness: String
    /// `successRatePct` on the wire, whatever the dataset measures. Name it with the dataset's `metricLabel`.
    var scorePct: Double?
    var uncertaintyPct: Double?
    var costUSDPerTask: Double?
    var costBasis: CostBasis
    var sourceURL: String
    var notes: String
    /// The normalized canonical ID and aliases, parsed once.
    let modelBases: Set<String>

    var id: String { [provider, canonicalModelID, effort, harness].joined(separator: "|") }

    private enum CodingKeys: String, CodingKey {
        case provider, modelFamily, modelVersion, aliases, effort, isDefaultEffort, harness, uncertaintyPct, costBasis, notes
        case canonicalModelID = "canonicalModelId", scorePct = "successRatePct", costUSDPerTask = "costUsdPerTask", sourceURL = "sourceUrl"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        provider = try values.decode(String.self, forKey: .provider)
        modelFamily = try values.decode(String.self, forKey: .modelFamily)
        modelVersion = try values.decode(String.self, forKey: .modelVersion)
        canonicalModelID = try values.decode(String.self, forKey: .canonicalModelID)
        aliases = try values.decode([String].self, forKey: .aliases)
        effort = try values.decode(String.self, forKey: .effort)
        isDefaultEffort = try values.decode(Bool.self, forKey: .isDefaultEffort)
        harness = try values.decode(String.self, forKey: .harness)
        scorePct = try values.decode(Double?.self, forKey: .scorePct)
        uncertaintyPct = try values.decode(Double?.self, forKey: .uncertaintyPct)
        costUSDPerTask = try values.decode(Double?.self, forKey: .costUSDPerTask)
        costBasis = try values.decode(CostBasis.self, forKey: .costBasis)
        sourceURL = try values.decode(String.self, forKey: .sourceURL)
        notes = try values.decode(String.self, forKey: .notes)
        let patterns = CompanionModelIdentity.Patterns()
        modelBases = Set(([canonicalModelID] + aliases).compactMap { CompanionModelIdentity($0, using: patterns)?.modelBase })
    }

    /// Scores from different harnesses, or costs worked out differently, are never ranked against each other.
    func isComparable(to other: Self) -> Bool { harness == other.harness && costBasis == other.costBasis }
}

/// A model ID split into family, version, qualifier and effort, so spellings can be compared without prefix guesses.
nonisolated struct CompanionModelIdentity: Sendable, Equatable {
    var modelBase: String
    var family: String
    var version: String?
    var qualifier: String?
    var embeddedEffort: String?
    /// "opus" alone names a family, not a version, so it never matches one observation.
    var isBareClaudeAlias: Bool {
        version == nil && qualifier == nil && (family.hasPrefix("claude-") || Self.claudeFamilies.contains(family))
    }
    var claudeFamily: String { family.hasPrefix("claude-") ? family : "claude-\(family)" }

    private static let claudeFamilies: Set<String> = ["opus", "sonnet", "haiku", "fable"]

    // One set of regexes per synchronous batch. No global Regex state.
    struct Patterns {
        let contextSize = #/\[[0-9]+[km]\]$/#
        let spelling = #/[a-z][a-z0-9]*(?:[-.][a-z0-9]+)*/#
        let effort = #/-(low|medium|high|xhigh|max|minimal|fast)$/#
        let claudeFamily = #/claude-(?:opus|sonnet|haiku|fable)(?=-|$)/#
        let version = #/([0-9]+(?:[-.][0-9]+)*)(?:-(.+))?/#
    }

    init?(_ modelID: String, using patterns: Patterns = Patterns()) {
        var id = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        id = id.replacing(patterns.contextSize, with: "").replacingOccurrences(of: "_", with: "-")
        guard id.wholeMatch(of: patterns.spelling) != nil else { return nil }
        if let suffix = id.firstMatch(of: patterns.effort) {
            embeddedEffort = String(suffix.1)
            id = String(id[..<suffix.range.lowerBound])
        }
        if let claude = id.prefixMatch(of: patterns.claudeFamily) {
            family = String(claude.0)
        } else {
            family = String(id.prefix { $0 != "-" && $0 != "." })
        }
        let remainder = String(id.dropFirst(family.count + 1))
        if let numeric = remainder.wholeMatch(of: patterns.version) {
            version = String(numeric.1).replacingOccurrences(of: "-", with: ".")
            qualifier = numeric.2.map(String.init)
        } else {
            qualifier = remainder.isEmpty ? nil : remainder
        }
        modelBase = [family, version, qualifier].compactMap { $0 }.joined(separator: "-")
    }
}

nonisolated extension CompanionBenchmarkCatalog {
    fileprivate static let providers: Set<String> = ["claude-code", "codex-cli", "copilot-cli", "antigravity-cli"]

    /// The desktop's catalog rules that decoding can't enforce. Empty means the catalog is usable.
    func validationErrors() -> [String] {
        var errors: [String] = []
        let patterns = CompanionModelIdentity.Patterns()
        func check(_ valid: Bool, _ message: @autoclosure () -> String) { if !valid { errors.append(message()) } }
        func hasText(_ value: String) -> Bool { !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        func isDate(_ value: String) -> Bool { value.wholeMatch(of: #/[0-9]{4}-(?:0[1-9]|1[0-2])-(?:0[1-9]|[12][0-9]|3[01])/#) != nil }
        func isHTTPS(_ value: String) -> Bool {
            guard let url = URL(string: value) else { return false }
            return url.scheme == "https" && url.host()?.isEmpty == false && url.user() == nil
        }
        func inRange(_ value: Double?, max: Double = .infinity) -> Bool { value.map { $0.isFinite && $0 >= 0 && $0 <= max } ?? true }

        check(schemaVersion == 1, "schemaVersion must be 1")
        check(hasText(catalogRevision), "catalogRevision must be non-empty text")
        check(isDate(asOf), "asOf must be a date")
        check(!benchmarks.isEmpty, "benchmarks must not be empty")
        check(Set(benchmarks.map(\.id)).count == benchmarks.count, "benchmark IDs must be unique")
        for item in benchmarks {
            for (field, value) in ["id": item.id, "name": item.name, "version": item.version, "metric": item.metric,
                                   "metricLabel": item.metricLabel, "harnessSummary": item.harnessSummary,
                                   "costDenominator": item.costDenominator, "costMethodology": item.costMethodology,
                                   "attribution": item.attribution] {
                check(hasText(value), "\(item.id).\(field) must be non-empty text")
            }
            check(item.metricUnit == "percent", "\(item.id).metricUnit must be percent")
            check(item.costCurrency == "USD", "\(item.id).costCurrency must be USD")
            check(item.taskCount >= 1, "\(item.id).taskCount must be positive")
            check(isDate(item.snapshotDate), "\(item.id).snapshotDate must be a date")
            check(!item.sources.isEmpty && item.sources.allSatisfy { hasText($0.label) && isHTTPS($0.url) }, "\(item.id).sources need a label and an HTTPS URL")
            var seen: Set<String> = []
            var aliases: [String: String] = [:]
            for entry in item.entries {
                let at = "\(item.id)/\(entry.id)"
                check(Self.providers.contains(entry.provider), "\(at) has an unknown provider")
                check(hasText(entry.effort) && hasText(entry.harness), "\(at) needs an effort and a harness")
                check(isHTTPS(entry.sourceURL), "\(at) needs an HTTPS source")
                check(inRange(entry.scorePct, max: 100), "\(at) has a score outside 0 to 100")
                check(inRange(entry.uncertaintyPct) && inRange(entry.costUSDPerTask), "\(at) has a negative or infinite value")
                check((entry.costUSDPerTask == nil) == (entry.costBasis == .unavailable), "\(at).costBasis must agree with its cost")
                guard let canonical = CompanionModelIdentity(entry.canonicalModelID, using: patterns),
                      canonical.embeddedEffort == nil, !canonical.isBareClaudeAlias, canonical.family == entry.modelFamily,
                      [canonical.version, canonical.qualifier].compactMap({ $0 }).joined(separator: "-") == entry.modelVersion else {
                    errors.append("\(at).canonicalModelId must agree with its family and version")
                    continue
                }
                check(seen.insert([entry.provider, canonical.modelBase, entry.effort, entry.harness].joined(separator: "|")).inserted, "\(at) is a duplicate")
                check(entry.aliases.allSatisfy { alias in
                    guard let identity = CompanionModelIdentity(alias, using: patterns), !identity.isBareClaudeAlias else { return false }
                    return identity.embeddedEffort.map { $0 == entry.effort } ?? true
                }, "\(at) has an invalid alias")
                for base in entry.modelBases {
                    let previous = aliases.updateValue(canonical.modelBase, forKey: [entry.provider, entry.effort, base].joined(separator: "|"))
                    check(previous == nil || previous == canonical.modelBase, "\(at) has a conflicting alias")
                }
            }
        }
        return errors
    }
}

nonisolated enum CompanionBenchmarkMatch: Sendable, Equatable {
    enum Kind: Sendable { case exact, alias, effortDefault }
    enum Reason: Sendable { case noEffectiveModel, unknownProvider, modelNotInBenchmark, effortNotBenchmarked, ambiguous }
    case matched(Kind, CompanionBenchmarkEntry)
    case unbenchmarked(Reason)

    var entry: CompanionBenchmarkEntry? { if case .matched(_, let entry) = self { entry } else { nil } }

    /// How the observation was found, or why there is nothing to plot.
    func provenance(metricLabel: String) -> String {
        switch self {
        case .matched(let kind, let entry):
            let name = switch kind {
            case .exact: "Exact match"
            case .alias: "Alias match"
            case .effortDefault: "Documented effort default"
            }
            if entry.scorePct == nil { return "\(name) · Measured \(metricLabel.lowercased()) is unavailable" }
            return entry.costUSDPerTask == nil ? "\(name) · Approximate cost is unavailable" : name
        case .unbenchmarked(let reason):
            let text = switch reason {
            case .noEffectiveModel: "No effective model is available for this level"
            case .unknownProvider: "This provider has no supported benchmark identity"
            case .modelNotInBenchmark: "The effective model has no match in this benchmark"
            case .effortNotBenchmarked: "The effective effort has no match in this benchmark"
            case .ambiguous: "The model or effort matches more than one possible observation"
            }
            return "Not benchmarked · \(text)"
        }
    }
}

nonisolated extension CompanionBenchmarkDataset {
    /// Parse a model once for all its offered efforts. The ID reported by the CLI
    /// wins over the selectable name. Either can supply a missing effort.
    struct Selection {
        let name: String
        let identity: CompanionModelIdentity
        let embeddedEffort: String?

        init?(_ model: String?, resolvedID: String? = nil, using patterns: CompanionModelIdentity.Patterns = .init()) {
            let selected = model.flatMap { CompanionModelIdentity($0, using: patterns) }
            if let resolvedID, let live = CompanionModelIdentity(resolvedID, using: patterns) {
                name = resolvedID
                identity = live
            } else if let model, let selected {
                name = model
                identity = selected
            } else {
                return nil
            }
            embeddedEffort = identity.embeddedEffort ?? selected?.embeddedEffort
        }
    }

    func match(provider: String, model: Selection?, effort: String?) -> CompanionBenchmarkMatch {
        guard CompanionBenchmarkCatalog.providers.contains(provider) else { return .unbenchmarked(.unknownProvider) }
        guard let model else { return .unbenchmarked(.noEffectiveModel) }
        let identity = model.identity
        let effort = effort ?? model.embeddedEffort
        if identity.isBareClaudeAlias {
            let family = identity.claudeFamily
            let versions = Set(entries.lazy.filter { $0.provider == provider && $0.modelFamily == family }.map(\.modelVersion))
            return .unbenchmarked(versions.count > 1 ? .ambiguous : .modelNotInBenchmark)
        }
        var hasModel = false
        var match: CompanionBenchmarkEntry?
        for entry in entries where entry.provider == provider && entry.modelBases.contains(identity.modelBase) {
            hasModel = true
            guard effort == nil ? entry.isDefaultEffort : entry.effort == effort else { continue }
            guard match == nil else { return .unbenchmarked(.ambiguous) }
            match = entry
        }
        guard let entry = match else { return .unbenchmarked(hasModel ? .effortNotBenchmarked : .modelNotInBenchmark) }
        return .matched(effort == nil ? .effortDefault : model.name == entry.canonicalModelID ? .exact : .alias, entry)
    }
}

/// Auto's five levels, cheapest first. Minimum and maximum follow easy and hard until someone sets them.
nonisolated enum CompanionHelperLevel: String, CaseIterable, Identifiable, Sendable {
    case minimum, easy, medium, hard, maximum
    var id: Self { self }
    var title: String { rawValue.capitalized }
}

/// One dataset laid over one computer's presets and offered models.
nonisolated struct CompanionHelperParetoView: Sendable, Equatable {
    struct Preset: Identifiable, Sendable, Equatable {
        var provider: String
        var level: CompanionHelperLevel
        var model: String?
        var effort: String?
        var match: CompanionBenchmarkMatch
        var id: String { "\(provider)|\(level.rawValue)" }
        var modelText: String { model.map { "\($0) · \(effort.map { "\($0) effort" } ?? "CLI default effort")" } ?? "No valid choice" }
    }
    /// One plotted observation. Presets that resolve to the same observation share it.
    struct Mark: Identifiable, Sendable, Equatable {
        var entry: CompanionBenchmarkEntry
        var score: Double
        var cost: Double
        var levels: [CompanionHelperLevel]
        var id: String { entry.id }
        var isAssigned: Bool { !levels.isEmpty }
        var levelText: String { levels.map(\.title).joined(separator: ", ") }
        var name: String { "\(CompanionProviderIdentity.label(entry.provider)) \(entry.canonicalModelID) · \(entry.effort)" }

        func isDominated(by other: Self) -> Bool {
            entry.isComparable(to: other.entry) && other.cost <= cost && other.score >= score && (other.cost < cost || other.score > score)
        }
    }
    /// A step to the next level that costs more without a better score.
    struct Regression: Sendable, Equatable {
        var provider: String
        var from: CompanionHelperLevel
        var to: CompanionHelperLevel
        var isFlat: Bool
    }

    let dataset: CompanionBenchmarkDataset
    let presets: [Preset]
    let marks: [Mark]
    /// One line per harness and cost basis, cheapest first: the marks no comparable mark beats.
    let frontiers: [[Mark]]
    let regressions: [Regression]

    init(routing: CompanionHelperRouting, dataset: CompanionBenchmarkDataset, hiddenProviders: Set<String> = []) {
        self.dataset = dataset
        var presets: [Preset] = []
        var marks: [Mark] = []
        var regressions: [Regression] = []
        lazy var patterns = CompanionModelIdentity.Patterns()
        for (id, provider) in Self.providers(in: routing) where !hiddenProviders.contains(id) {
            let supported = CompanionBenchmarkCatalog.providers.contains(id)
            func selection(_ name: String) -> CompanionBenchmarkDataset.Selection? {
                .init(name, resolvedID: provider.resolvedModelIDs[name], using: patterns)
            }
            let own = CompanionHelperLevel.allCases.map { level in
                let choice = provider.cells[level.rawValue]?.effective
                // Unknown providers only need parsing to fill in a missing effort label.
                let model = choice.flatMap { supported || $0.effort == nil ? selection($0.model) : nil }
                let effort = choice?.effort ?? model?.embeddedEffort
                return Preset(provider: id, level: level, model: choice?.model, effort: effort,
                              match: dataset.match(provider: id, model: model, effort: effort))
            }
            presets += own
            guard supported else { continue }
            var indexes: [String: Int] = [:]
            func plot(_ match: CompanionBenchmarkMatch, level: CompanionHelperLevel?) {
                guard let entry = match.entry, let score = entry.scorePct, let cost = entry.costUSDPerTask else { return }
                let index = indexes[entry.id] ?? marks.count
                if index == marks.count {
                    marks.append(.init(entry: entry, score: score, cost: cost, levels: []))
                    indexes[entry.id] = index
                }
                if let level { marks[index].levels.append(level) }
            }
            for preset in own { plot(preset.match, level: preset.level) }
            for model in provider.models {
                let selected = selection(model.id)
                let efforts: [String?] = model.efforts.isEmpty ? [nil] : model.efforts
                for effort in efforts {
                    plot(dataset.match(provider: id, model: selected, effort: effort), level: nil)
                }
            }

            for (from, to) in zip(own, own.dropFirst()) {
                guard let previous = from.match.entry, let next = to.match.entry, previous.isComparable(to: next),
                      let oldScore = previous.scorePct, let newScore = next.scorePct,
                      let oldCost = previous.costUSDPerTask, let newCost = next.costUSDPerTask,
                      newCost > oldCost, newScore <= oldScore else { continue }
                regressions.append(.init(provider: id, from: from.level, to: to.level, isFlat: newScore == oldScore))
            }
        }
        self.presets = presets
        self.marks = marks
        self.regressions = regressions
        let best = marks.filter { mark in !marks.contains { mark.isDominated(by: $0) } }
            .sorted { ($0.cost, $0.score, $0.id) < ($1.cost, $1.score, $1.id) }
        var frontiers: [[Mark]] = []
        for mark in best {
            if let index = frontiers.firstIndex(where: { $0[0].entry.isComparable(to: mark.entry) }) { frontiers[index].append(mark) }
            else { frontiers.append([mark]) }
        }
        self.frontiers = frontiers
    }

    /// Providers with presets, in a fixed order so a filter never changes a provider's place.
    static func providers(in routing: CompanionHelperRouting) -> [(id: String, provider: CompanionHelperRouting.Provider)] {
        let order = ["claude-code", "codex-cli", "antigravity-cli", "copilot-cli"]
        func rank(_ id: String) -> Int { order.firstIndex(of: id) ?? order.count }
        return routing.providers.filter { $0.value.autoEligible }.map { ($0.key, $0.value) }
            .sorted { (rank($0.0), $0.0) < (rank($1.0), $1.0) }
    }

    func isOnFrontier(_ mark: Mark) -> Bool { frontiers.contains { $0.contains { $0.id == mark.id } } }
    func mark(for preset: Preset) -> Mark? { preset.match.entry.flatMap { entry in marks.first { $0.id == entry.id } } }

    /// Every preset that beats this mark, and otherwise only the strongest offered model, to keep the list readable.
    func warnings(for mark: Mark) -> [String] {
        let metric = dataset.metricLabel.lowercased()
        let steps = regressions.filter { $0.provider == mark.entry.provider && mark.levels.contains($0.to) }
            .map { "Higher cost; no measured \(metric) gain (\($0.from.title) → \($0.to.title))." }
        let better = marks.filter { mark.isDominated(by: $0) }
        let assigned = better.filter(\.isAssigned).map { "\(CompanionProviderIdentity.label($0.entry.provider)) \($0.levelText)" }
        let offered = better.filter { !$0.isAssigned }.max { ($0.score, -$0.cost) < ($1.score, -$1.cost) }.map { "\($0.name), which isn’t assigned" }
        return steps + (assigned + [offered].compactMap { $0 }).map { "Strictly dominated on \(metric) and cost by \($0)." }
    }

    /// A spoken and visible description of the plot.
    var summary: String {
        guard !marks.isEmpty else {
            return "No visible model has both a measured \(dataset.metricLabel.lowercased()) and a known cost."
        }
        let plotted = presets.filter { mark(for: $0) != nil }.count
        let flagged = marks.filter { $0.isAssigned && !warnings(for: $0).isEmpty }.flatMap(\.levels).count
        var parts = ["\(marks.count) \(marks.count == 1 ? "model setting" : "model settings") plotted",
                     "\(plotted) of \(presets.count) presets have results"]
        if let top = marks.max(by: { ($0.score, -$0.cost) < ($1.score, -$1.cost) }) {
            parts.append("Highest \(dataset.metricLabel.lowercased()): \(top.name) at \(CompanionBenchmarkFormat.score(top.entry)) for \(CompanionBenchmarkFormat.cost(top.cost))")
        }
        if flagged > 0 { parts.append("\(flagged) \(flagged == 1 ? "preset has" : "presets have") a warning") }
        return parts.joined(separator: ". ") + "."
    }
}

/// US number formats, as the benchmarks publish them and the desktop shows them.
nonisolated enum CompanionBenchmarkFormat {
    private static let locale = Locale(identifier: "en_US")
    static func cost(_ value: Double?) -> String {
        value.map { $0.formatted(.currency(code: "USD").precision(.fractionLength(2...5)).locale(locale)) } ?? "Unavailable"
    }
    static func score(_ entry: CompanionBenchmarkEntry?) -> String {
        guard let entry, let score = entry.scorePct else { return "Unavailable" }
        return "\(number(score))%" + (entry.uncertaintyPct.map { " ± \(number($0)) pp" } ?? "")
    }
    private static func number(_ value: Double) -> String { value.formatted(.number.precision(.significantDigits(1...5)).locale(locale)) }
}
