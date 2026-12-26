import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@Suite struct CompanionChatControlsMutationEfficacyTests {
    // MARK: - Live controls

    @Test func anUnnamedSessionCanOfferModelsBeforeItCanSwitchEffort() {
        var controls = CompanionChatControls(
            modelUnknown: true, effort: "veryHigh", effortReported: true,
            models: [.init(id: "custom", label: "Custom")], modelSwitch: .perTurn, effortSwitch: .restart,
            effortDefault: true
        )
        #expect(controls.showsModelMenu)
        #expect(controls.showsEffortChip)
        #expect(controls.effortLabel == "VeryHigh effort")
        #expect(controls.keptEffort == nil)
        controls.efforts = ["veryHigh"]
        #expect(!controls.showsEffortMenu)
        controls.apply(type: "session_info", data: .object(["model": .string("custom")]))
        #expect(controls.showsEffortMenu)
        #expect(controls.chosenEffort == "veryHigh")
        #expect(controls.keptEffort == .set("veryHigh"))
        #expect(controls.switchNote == "Model changes apply from the next message; effort changes the next time the agent starts.")
    }

    @Test func aLiveListOfferingOnlyTheCurrentLevelAllowsNoChange() {
        let controls = CompanionChatControls(liveLevels: [.ask])
        #expect(controls.levels == [.ask])
        #expect(!controls.canChangeLevel)
    }

    @Test func emptyIDsCannotProveAModelChangeOrNameTheNextLaunch() {
        var controls = CompanionChatControls(model: "", startModel: "first")
        #expect(controls.modelDifference(savedModel: "saved") == nil)
        controls.model = "live"
        controls.startModel = ""
        #expect(controls.modelDifference(savedModel: "saved") == nil)
        controls.startModel = "first"
        #expect(controls.modelDifference(savedModel: "", savedLabel: "stale") ==
            .init(sessionLabel: "live", savedLabel: "Default model"))
    }

    @Test func sessionCatalogLabelsTakePrecedenceOverProviderFallbacks() {
        let controls = CompanionChatControls(model: "now", models: [
            .init(id: "now", label: "Live"), .init(id: "later", label: "Next")
        ])
        #expect(controls.modelDifference(savedModel: "later", savedLabel: "Fallback", sessionLabel: "Fallback") ==
            .init(sessionLabel: "Live", savedLabel: "Next"))
    }

    @Test func aChangeToOnlyOneDisplayedFactInvalidatesControlsEquality() {
        let initial = CompanionChatControls(effort: "high", models: [.init(id: "m", label: "Model")])
        var changed = initial
        changed.models[0].costHint = "2x"
        #expect(changed != initial)
        changed = initial
        changed.effortReported = true
        #expect(changed != initial)
        changed = initial
        changed.awaitingEfforts = true
        #expect(changed != initial)
        changed = initial
        changed.context = .init(note: "Provider limit")
        #expect(changed != initial)
    }

    // MARK: - Snapshots and session updates

    @Test func snapshotLimitsCountWireEntriesEvenWhenSomeAreDiscarded() throws {
        // The budgets of 100 and 20 apply to the raw arrays, before validation.
        let models: [AnnexJSON] = [.object(["id": .string("")])] + (1...100).map {
            .object(["id": .string("m\($0)")])
        }
        let efforts: [AnnexJSON] = [.null] + (1...20).map { .string("e\($0)") }
        let controls = try #require(CompanionChatControls(snapshot: .object([
            "models": .array(models), "efforts": .array(efforts)
        ])))
        #expect(controls.models.map(\.id) == (1...99).map { "m\($0)" })
        #expect(controls.efforts == (1...19).map { "e\($0)" })
        #expect(controls.modelLabel == nil)
        #expect(controls.isOnDefaultEffort)
    }

    @Test func partialCapabilitiesCanDisableOptionsWithoutErasingOtherFacts() {
        var controls = CompanionChatControls(
            models: [.init(id: "m", label: "Model")], levelNames: [.ask: "prompt"],
            liveLevels: [.auto], modelSwitch: .perTurn, effortSwitch: .live, effortDefault: true
        )
        controls.apply(type: "session_info", data: .object(["capabilities": .object([
            "effortSwitch": .string("none"), "effortDefault": .string("false"), "liveLevels": .array([])
        ])]))
        #expect(controls.effortSwitch == .none)
        #expect(controls.liveLevels.isEmpty)
        #expect(controls.effortDefault)
        #expect(controls.modelSwitch == .perTurn)
        #expect(controls.models.map(\.id) == ["m"])
        #expect(controls.levelNames == [.ask: "prompt"])
        controls.applyCapabilities(.object(["effortDefault": .bool(false)]))
        #expect(!controls.effortDefault)
    }

    @Test func restartWaitsForANewOpeningModelButCancelsThePreviousEffortWait() {
        var controls = CompanionChatControls(model: "previous", startModel: "first", awaitingEfforts: true)
        controls.apply(type: "session_started", data: .object([:]))
        #expect(controls.model == "previous")
        #expect(controls.startModel == nil && controls.awaitingStartModel)
        #expect(!controls.awaitingEfforts)
        controls.apply(type: "session_info", data: .object(["model": .null]))
        #expect(controls.modelUnknown)
        controls.apply(type: "session_started", data: .object([:]))
        #expect(!controls.modelUnknown)
        #expect(controls.modelLabel == nil)
    }

    @Test func invalidChangeEventsLeaveTheLastValidSessionIntact() {
        let before = CompanionChatControls(model: "m", effort: "low", level: .plan, context: .init(effectiveTokens: 800))
        var controls = before
        controls.apply(type: "model_changed", data: .object(["modelId": .integer(3), "effort": .string("high")]))
        #expect(controls == before)
        controls.apply(type: "mode_changed", data: .object(["level": .string("invalid")]))
        #expect(controls == before)
    }

    @Test func aModelChangeWithoutEffortRetiresTheOldValue() {
        var controls = CompanionChatControls(modelUnknown: true, effort: "high", effortIsDefault: true)
        controls.apply(type: "model_changed", data: .object(["modelId": .string("custom")]))
        #expect(!controls.modelUnknown)
        #expect(controls.effortReported)
        #expect(controls.effort == nil && !controls.effortIsDefault)
        #expect(controls.isOnDefaultEffort)
    }

    @Test func sessionInfoKeepsLimitsOnlyForTheSameModel() {
        let context = CompanionChatContext(effectiveTokens: 900, reservedTokens: 50)
        var controls = CompanionChatControls(model: "m", context: context)
        controls.apply(type: "session_info", data: .object(["model": .string("m")]))
        #expect(controls.context == context)
        controls.apply(type: "session_info", data: .object(["model": .string("other")]))
        #expect(controls.context == nil)
        controls.apply(type: "session_info", data: .object([
            "model": .string("new"), "contextLimits": .object(["reservedTokens": .integer(7)])
        ]))
        #expect(controls.context == .init(reservedTokens: 7))
    }

    @Test func invalidContextFieldsRejectTheWholeReportButAnEmptyNoteIsOmitted() {
        for key in ["effectiveTokens", "compactAtTokens", "reservedTokens"] {
            let raw = AnnexJSON.object([key: .integer(-1), "note": .string("Otherwise valid")])
            #expect(CompanionChatContext(json: raw) == nil, "\(key)")
        }
        #expect(CompanionChatContext(json: .object(["effectiveTokens": .integer(1), "note": .bool(false)])) == nil)
        #expect(CompanionChatContext(json: .object(["effectiveTokens": .integer(0), "note": .string("")])) ==
            .init(effectiveTokens: 0))
    }

    @Test func zeroUsageSizeClearsCapacityButPreservesAnIndependentNote() {
        let usage = AnnexJSON.object(["context": .object(["size": .integer(0)])])
        var controls = CompanionChatControls(context: .init(effectiveTokens: 500, note: "Variable"))
        controls.apply(type: "usage", data: usage)
        #expect(controls.context == .init(note: "Variable"))
        controls.context = .init(effectiveTokens: 500)
        controls.apply(type: "usage", data: usage)
        #expect(controls.context == nil)
    }

    // MARK: - Slash commands

    @Test func theFirstTwoHundredDistinctUsableCommandsSurviveInWireOrder() {
        // The command limit applies after validation and exact-name deduplication.
        let prefix: [AnnexJSON] = [
            .object(["name": .string("two\twords")]), .object(["name": .string("a\u{2003}b")]),
            .object(["name": .string("Build")]), .object(["name": .string("Build")]),
            .object(["name": .string("build")])
        ]
        let rest: [AnnexJSON] = (1...200).map { .object(["name": .string("task-\($0)")]) }
        let commands = CompanionSlashCommand.list(.array(prefix + rest))
        #expect(commands.map(\.name) == ["Build", "build"] + (1...198).map { "task-\($0)" })
    }

    @Test func commandMetadataAndReplacementRangeAffectEquality() {
        let command = CompanionSlashCommand(name: "review")
        #expect(command != CompanionSlashCommand(name: "review", inputHint: "<pr>"))
        #expect(command != CompanionSlashCommand(name: "review", startOnly: true))
        let short = CompanionSlashMenu.token(in: "/re", caret: 3)
        let long = CompanionSlashMenu.token(in: "/review", caret: 3)
        #expect(short != long)
    }

    @MainActor @Test func cacheUsesCharacterOffsetsAndClearsStaleTokensForInvalidCarets() {
        let cache = CompanionSlashTokenCache()
        let text = "👩🏽‍💻 /cafe\u{301}"
        let end = text.endIndex
        let middle = text.index(before: end)
        let atEnd = CompanionSlashTokenCache.Caret.selection(end..<end)
        let selection = CompanionSlashTokenCache.Caret.selection(middle..<end)
        #expect(cache.token(in: text, caret: atEnd) == .init(start: 2, end: 7, query: "cafe\u{301}"))
        for invalid in [selection, .unavailable] {
            let token = cache.token(in: text, caret: .selection(middle..<middle))
            #expect(token == .init(start: 2, end: 7, query: "caf"))
            #expect(cache.token(in: text, caret: invalid) == nil)
            #expect(cache.token(in: text, caret: invalid) == nil, "A cache hit must also return nil")
        }
    }

    @Test func aSecondSlashInvalidatesOnlyTheSameWord() {
        #expect(CompanionSlashMenu.token(in: "/usr/bin", caret: 2) == nil)
        let text = "\t\u{2003}/go\t/usr/bin"
        let token = CompanionSlashMenu.token(in: text, caret: 4)
        #expect(token == .init(start: 2, end: 5, query: "g"))
    }

    @Test func eightResultsAreCountedAfterFilteringAndKeepSessionOrder() throws {
        let hidden = (0..<8).map { CompanionSlashCommand(name: "go-\($0)", startOnly: true) }
        let names = ["go-z", "Go", "go-b", "go-a", "GO-5", "go-6", "go-7", "go-8", "go-9"]
        let commands = hidden + names.map { CompanionSlashCommand(name: $0) }
        let text = "please /go"
        let token = try #require(CompanionSlashMenu.token(in: text, caret: text.count))
        #expect(CompanionSlashMenu.matches(commands, text: text, token: token).map(\.name) == Array(names.prefix(8)))
        let leading = "\n\t\u{2003}/go"
        let first = try #require(CompanionSlashMenu.token(in: leading, caret: leading.count))
        #expect(CompanionSlashMenu.matches(commands, text: leading, token: first) == hidden)
    }

    @Test func pickingAUnicodeNameReusesJustOneSpaceAndKeepsTheCaretBeforeTheRest() throws {
        let command = CompanionSlashCommand(name: "Résumé🧑🏾‍💻")
        let text = "👋🏽 /rémainder   tail"
        let token = try #require(CompanionSlashMenu.token(in: text, caret: 5))
        let picked = CompanionSlashMenu.pick(command, text: text, token: token)
        #expect(picked.text == "👋🏽 /Résumé🧑🏾‍💻   tail")
        #expect(picked.caret == "👋🏽 /Résumé🧑🏾‍💻 ".count)
    }

    @Test func returnPicksACaseInsensitiveMatchUntilItsSpellingIsExact() throws {
        let command = CompanionSlashCommand(name: "Résumé🧑🏾‍💻")
        let typed = "/résumé🧑🏾‍💻"
        let complete = try #require(CompanionSlashMenu.token(in: typed, caret: typed.count))
        #expect(CompanionSlashMenu.matches([command], text: typed, token: complete) == [command])
        #expect(CompanionSlashMenu.returnPicks(complete, highlighted: command))
    }
}
