import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// Behavioral mutation-efficacy tests for progressive snapshot sync, user preferences persistence,
/// and auto-quota decoding contracts (`CompanionProgressiveSnapshot`, `CompanionPreferences`,
/// `CompanionAutoQuotaDecoding`).
@Suite struct CompanionSyncAndPrefsMutationEfficacyTests {

    // MARK: - Helpers

    private static func agentRow(
        _ id: String,
        status: String = "sleeping",
        name: String? = nil,
        extra: [String: AnnexJSON] = [:]
    ) -> AnnexJSON {
        .object([
            "id": .string(id),
            "name": .string(name ?? id),
            "status": .string(status),
            "kind": .string("durable")
        ].merging(extra) { _, new in new })
    }

    private static func projectRow(_ id: String, name: String? = nil, extra: [String: AnnexJSON] = [:]) -> AnnexJSON {
        .object([
            "id": .string(id),
            "name": .string(name ?? id)
        ].merging(extra) { _, new in new })
    }

    @MainActor private static func makeIsolatedDefaults(prefix: String = "companion-mut-m3") throws -> (UserDefaults, String) {
        let suite = "\(prefix)-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    private static func makeTheme(id: String, name: String) -> CompanionDesktopTheme {
        var theme = CompanionDesktopTheme.clubhouse
        theme.id = id
        theme.name = name
        return theme
    }

    // MARK: - CompanionProgressiveSnapshot

    @Test func entityPatchValidatesVersionNonEmptyIDsTypeAndDeletionFlag() {
        // Non-v1 patchVersion must be rejected even when the entity payload itself is otherwise valid.
        for version: AnnexJSON in [.integer(0), .integer(2), .string("1"), .null] {
            let upsert = CompanionEntityPatch(type: "agent:updated", payload: .object([
                "patchVersion": version,
                "projectId": .string("p1"),
                "agentId": .string("a1"),
                "agent": Self.agentRow("a1", status: "running"),
                "deleted": .bool(false)
            ]))
            #expect(upsert == nil)

            let deleted = CompanionEntityPatch(type: "agent:updated", payload: .object([
                "patchVersion": version,
                "projectId": .string("p1"),
                "agentId": .string("a1"),
                "deleted": .bool(true)
            ]))
            #expect(deleted == nil)
        }

        // Empty projectId must be rejected even with deleted=true or a matching row id.
        #expect(CompanionEntityPatch(type: "project:updated", payload: .object([
            "patchVersion": .integer(1),
            "projectId": .string(""),
            "project": Self.projectRow(""),
            "deleted": .bool(false)
        ])) == nil)
        #expect(CompanionEntityPatch(type: "project:updated", payload: .object([
            "patchVersion": .integer(1),
            "projectId": .string(""),
            "deleted": .bool(true)
        ])) == nil)
        #expect(CompanionEntityPatch(type: "agent:updated", payload: .object([
            "patchVersion": .integer(1),
            "projectId": .string(""),
            "agentId": .string("a1"),
            "deleted": .bool(true)
        ])) == nil)

        // Empty agentId must be rejected even with deleted=true or a matching empty-id row.
        #expect(CompanionEntityPatch(type: "agent:updated", payload: .object([
            "patchVersion": .integer(1),
            "projectId": .string("p1"),
            "agentId": .string(""),
            "agent": Self.agentRow(""),
            "deleted": .bool(false)
        ])) == nil)
        #expect(CompanionEntityPatch(type: "agent:updated", payload: .object([
            "patchVersion": .integer(1),
            "projectId": .string("p1"),
            "agentId": .string(""),
            "deleted": .bool(true)
        ])) == nil)

        // Unknown patch type is rejected.
        #expect(CompanionEntityPatch(type: "workspace:updated", payload: .object([
            "patchVersion": .integer(1),
            "projectId": .string("p1"),
            "deleted": .bool(true)
        ])) == nil)

        // Explicit deleted=false keeps the row; deleted=true clears it.
        let validUpsert = CompanionEntityPatch(type: "agent:updated", payload: .object([
            "patchVersion": .integer(1),
            "projectId": .string("p1"),
            "agentId": .string("a1"),
            "agent": Self.agentRow("a1", status: "running"),
            "deleted": .bool(false)
        ]))
        #expect(validUpsert?.entity == .agent(project: "p1", id: "a1"))
        #expect(validUpsert?.row?["id"] == .string("a1"))

        let validDelete = CompanionEntityPatch(type: "project:updated", payload: .object([
            "patchVersion": .integer(1),
            "projectId": .string("p1"),
            "deleted": .bool(true)
        ]))
        #expect(validDelete?.entity == .project("p1"))
        #expect(validDelete?.row == nil)
    }

    @Test func entityPatchAppliedCleansAgentsMetaOnAgentPatchAndProjectDeletion() throws {
        let catalog: AnnexJSON = .object([
            "projects": .array([Self.projectRow("p1"), Self.projectRow("p2")]),
            "agents": .object([
                "p1": .array([Self.agentRow("a1", status: "running"), Self.agentRow("a2", status: "idle")]),
                "p2": .array([Self.agentRow("b1", status: "running")])
            ]),
            "agentsMeta": .object([
                "a1": .object(["detailedStatus": .object(["state": .string("working")])]),
                "a2": .object(["detailedStatus": .object(["state": .string("waiting")])]),
                "b1": .object(["detailedStatus": .object(["state": .string("working")])])
            ])
        ])

        // Updating a1 removes stale agentsMeta["a1"] while keeping a2 and b1 metadata intact.
        let updateA1 = try #require(CompanionEntityPatch(type: "agent:updated", payload: .object([
            "patchVersion": .integer(1),
            "projectId": .string("p1"),
            "agentId": .string("a1"),
            "agent": Self.agentRow("a1", status: "idle", name: "Alpha"),
            "deleted": .bool(false)
        ])))
        let afterA1 = updateA1.applied(to: catalog)
        #expect(afterA1["agentsMeta"]?["a1"] == nil)
        #expect(afterA1["agentsMeta"]?["a2"] != nil)
        #expect(afterA1["agentsMeta"]?["b1"] != nil)

        // Updating project p1 must preserve its existing agents list.
        let renameP1 = try #require(CompanionEntityPatch(type: "project:updated", payload: .object([
            "patchVersion": .integer(1),
            "projectId": .string("p1"),
            "project": Self.projectRow("p1", name: "Renamed"),
            "deleted": .bool(false)
        ])))
        let afterRename = renameP1.applied(to: afterA1)
        #expect(afterRename["agents"]?["p1"].arrayValue.count == 2)

        // Deleting project p1 removes p1, removes agents["p1"], and cleans agentsMeta for all agents in p1.
        let deleteP1 = try #require(CompanionEntityPatch(type: "project:updated", payload: .object([
            "patchVersion": .integer(1),
            "projectId": .string("p1"),
            "deleted": .bool(true)
        ])))
        let afterDelete = deleteP1.applied(to: afterRename)
        #expect(afterDelete["projects"].arrayValue.map { $0["id"]?.string } == ["p2"])
        #expect(afterDelete["agents"]?["p1"] == nil)
        #expect(afterDelete["agentsMeta"]?["a1"] == nil)
        #expect(afterDelete["agentsMeta"]?["a2"] == nil)
        #expect(afterDelete["agentsMeta"]?["b1"] != nil)

        // A catalog without agentsMeta must not gain a synthetic agentsMeta key after patching.
        let noMetaCatalog: AnnexJSON = .object([
            "projects": .array([Self.projectRow("p1")]),
            "agents": .object(["p1": .array([Self.agentRow("a1")])])
        ])
        #expect(updateA1.applied(to: noMetaCatalog)["agentsMeta"] == nil)
    }

    @Test func catalogPatchesNoteEvictsStaleStatusAndDeletedProjectAgentPatches() throws {
        // 1. Noting an agent patch evicts any previously buffered status for that agent,
        //    so replaying onto a catalog (including quickAgents or out-of-order sequences) cannot apply stale status.
        var statusEvict = CompanionCatalogPatches()
        statusEvict.note(
            status: ["status": .string("running"), "detailedStatus": .object(["state": .string("stale")])],
            agentID: "a1",
            sequence: 15
        )
        let agentPatch = try #require(CompanionEntityPatch(type: "agent:updated", payload: .object([
            "patchVersion": .integer(1),
            "projectId": .string("p1"),
            "agentId": .string("a1"),
            "agent": Self.agentRow("a1", status: "sleeping"),
            "deleted": .bool(false)
        ])))
        statusEvict.note(agentPatch, sequence: 12)
        let baseCatalog: AnnexJSON = .object([
            "projects": .array([Self.projectRow("p1")]),
            "agents": .object(["p1": .array([Self.agentRow("a1", status: "idle")])]),
            "quickAgents": .object(["p1": .array([Self.agentRow("a1", status: "idle")])]),
            "agentsMeta": .object([:])
        ])
        let appliedEvict = statusEvict.applied(to: baseCatalog)
        #expect(appliedEvict["agents"]?["p1"].arrayValue.first?["status"] == .string("sleeping"))
        #expect(appliedEvict["quickAgents"]?["p1"].arrayValue.first?["status"] == .string("idle"))

        // 2. Noting a project deletion drops buffered agent patches for that project,
        //    so if the project is subsequently recreated its old buffered agents never resurrect.
        var projectDelete = CompanionCatalogPatches()
        let oldAgentInP1 = try #require(CompanionEntityPatch(type: "agent:updated", payload: .object([
            "patchVersion": .integer(1),
            "projectId": .string("p1"),
            "agentId": .string("ghost"),
            "agent": Self.agentRow("ghost", status: "running"),
            "deleted": .bool(false)
        ])))
        let otherProjectAgent = try #require(CompanionEntityPatch(type: "agent:updated", payload: .object([
            "patchVersion": .integer(1),
            "projectId": .string("p2"),
            "agentId": .string("survivor"),
            "agent": Self.agentRow("survivor", status: "running"),
            "deleted": .bool(false)
        ])))
        let deleteP1 = try #require(CompanionEntityPatch(type: "project:updated", payload: .object([
            "patchVersion": .integer(1),
            "projectId": .string("p1"),
            "deleted": .bool(true)
        ])))
        let recreateP1 = try #require(CompanionEntityPatch(type: "project:updated", payload: .object([
            "patchVersion": .integer(1),
            "projectId": .string("p1"),
            "project": Self.projectRow("p1", name: "Recreated"),
            "deleted": .bool(false)
        ])))
        projectDelete.note(oldAgentInP1, sequence: 10)
        projectDelete.note(otherProjectAgent, sequence: 10)
        projectDelete.note(deleteP1, sequence: 11)
        projectDelete.note(recreateP1, sequence: 12)

        let emptyCatalog: AnnexJSON = .object([
            "projects": .array([Self.projectRow("p2")]),
            "agents": .object(["p2": .array([])])
        ])
        let replayed = projectDelete.applied(to: emptyCatalog)
        #expect(replayed["agents"]?["p1"].arrayValue.isEmpty == true)
        #expect(replayed["agents"]?["p2"].arrayValue.map { $0["id"]?.string } == ["survivor"])

        // 3. forgetStatus removes only the targeted agent's buffered status.
        var forgettable = CompanionCatalogPatches()
        forgettable.note(status: ["status": .string("running")], agentID: "a1", sequence: 1)
        forgettable.note(status: ["status": .string("running")], agentID: "a2", sequence: 2)
        forgettable.forgetStatus(agentID: "a1")
        let twoAgents: AnnexJSON = .object([
            "projects": .array([Self.projectRow("p1")]),
            "agents": .object(["p1": .array([Self.agentRow("a1", status: "idle"), Self.agentRow("a2", status: "idle")])])
        ])
        let afterForget = forgettable.applied(to: twoAgents)
        #expect(afterForget["agents"]?["p1"].arrayValue.first { $0["id"] == .string("a1") }?["status"] == .string("idle"))
        #expect(afterForget["agents"]?["p1"].arrayValue.first { $0["id"] == .string("a2") }?["status"] == .string("running"))
    }

    @Test func catalogPatchesSettleRespectsExactMarkBoundaryAndAgentSubset() throws {
        var patches = CompanionCatalogPatches()
        // Statuses at exact mark 10 for a1 and a2, and above mark at 11 for a3.
        patches.note(status: ["status": .string("running")], agentID: "a1", sequence: 10)
        patches.note(status: ["status": .string("running")], agentID: "a2", sequence: 10)
        patches.note(status: ["status": .string("running")], agentID: "a3", sequence: 11)

        // Entity patches at exact mark 10 for b1 (settled), b2 (not in subset), and project p1, plus b3 at 11.
        let b1Patch = try #require(CompanionEntityPatch(type: "agent:updated", payload: .object([
            "patchVersion": .integer(1), "projectId": .string("p1"), "agentId": .string("b1"),
            "agent": Self.agentRow("b1", name: "B1-Patched"), "deleted": .bool(false)
        ])))
        let b2Patch = try #require(CompanionEntityPatch(type: "agent:updated", payload: .object([
            "patchVersion": .integer(1), "projectId": .string("p1"), "agentId": .string("b2"),
            "agent": Self.agentRow("b2", name: "B2-Patched"), "deleted": .bool(false)
        ])))
        let b3Patch = try #require(CompanionEntityPatch(type: "agent:updated", payload: .object([
            "patchVersion": .integer(1), "projectId": .string("p1"), "agentId": .string("b3"),
            "agent": Self.agentRow("b3", name: "B3-Patched"), "deleted": .bool(false)
        ])))
        let p1Patch = try #require(CompanionEntityPatch(type: "project:updated", payload: .object([
            "patchVersion": .integer(1), "projectId": .string("p1"),
            "project": Self.projectRow("p1", name: "P1-Patched"), "deleted": .bool(false)
        ])))
        patches.note(b1Patch, sequence: 10)
        patches.note(b2Patch, sequence: 10)
        patches.note(b3Patch, sequence: 11)
        patches.note(p1Patch, sequence: 10)

        // Settle through mark 10 for subset ["a1", "b1"] only.
        patches.settle(through: 10, agents: ["a1", "b1"])

        let base: AnnexJSON = .object([
            "projects": .array([Self.projectRow("p1", name: "P1-Base")]),
            "agents": .object(["p1": .array([
                Self.agentRow("a1", status: "idle"),
                Self.agentRow("a2", status: "idle"),
                Self.agentRow("a3", status: "idle"),
                Self.agentRow("b1", name: "B1-Base"),
                Self.agentRow("b2", name: "B2-Base"),
                Self.agentRow("b3", name: "B3-Base")
            ])])
        ])
        let afterSubset = patches.applied(to: base)
        let rows = afterSubset["agents"]?["p1"].arrayValue ?? []
        func field(_ id: String, _ key: String) -> String? { rows.first { $0["id"]?.string == id }?[key]?.string }

        // Settled at exact mark 10 -> dropped.
        #expect(field("a1", "status") == "idle")
        #expect(field("b1", "name") == "B1-Base")
        // Outside settled agent subset -> retained even at mark 10.
        #expect(field("a2", "status") == "running")
        #expect(field("b2", "name") == "B2-Patched")
        #expect(afterSubset["projects"].arrayValue.first?["name"] == .string("P1-Patched"))
        // Strictly above mark 10 -> retained.
        #expect(field("a3", "status") == "running")
        #expect(field("b3", "name") == "B3-Patched")

        // Full settle through 10 (agents == nil) drops remaining mark-10 entries but keeps mark-11.
        patches.settle(through: 10)
        let afterFull = patches.applied(to: base)
        let fullRows = afterFull["agents"]?["p1"].arrayValue ?? []
        func fullField(_ id: String, _ key: String) -> String? { fullRows.first { $0["id"]?.string == id }?[key]?.string }
        #expect(fullField("a2", "status") == "idle")
        #expect(fullField("b2", "name") == "B2-Base")
        #expect(afterFull["projects"].arrayValue.first?["name"] == .string("P1-Base"))
        #expect(fullField("a3", "status") == "running")
        #expect(fullField("b3", "name") == "B3-Patched")
    }

    @Test func tier1MergePreservesPriorQuickAgentsAndDemotesSleepingExecutionMode() {
        let last: AnnexJSON = .object([
            "projects": .array([Self.projectRow("p1")]),
            "agents": .object([
                "p1": .array([
                    Self.agentRow("a1", status: "running", extra: [
                        "detailedStatus": .object(["state": .string("working")]),
                        "executionMode": .string("headless")
                    ])
                ])
            ]),
            "quickAgents": .object([
                "p1": .array([Self.agentRow("q1", status: "running")])
            ])
        ])
        // Tier 1 omits quickAgents and does not list a1 as active.
        let tier1: AnnexJSON = .object([
            "projects": .array([Self.projectRow("p1")]),
            "activeAgents": .object(["p1": .array([])]),
            "agentsMeta": .object([:])
        ])

        let merged = CompanionProgressiveSnapshot.catalog(tier1: tier1, over: last)
        #expect(merged["quickAgents"] == last["quickAgents"])
        let demoted = merged["agents"]?["p1"].arrayValue.first
        #expect(demoted?["id"] == .string("a1"))
        #expect(demoted?["status"] == .string("sleeping"))
        #expect(demoted?["detailedStatus"] == nil)
        #expect(demoted?["executionMode"] == nil)
    }

    @Test func tier2CompletingSkipsRereadProjectsAndKeepsActiveTier1Rows() {
        let catalog: AnnexJSON = .object([
            "projects": .array([Self.projectRow("p1"), Self.projectRow("p2")]),
            "agents": .object([
                "p1": .array([Self.agentRow("fresh-1", status: "running")]),
                "p2": .array([Self.agentRow("active-2", status: "running", name: "Tier1-Active")])
            ]),
            "agentsMeta": .object([:])
        ])
        let tier2: AnnexJSON = .object([
            "sleepingAgents": .object([
                "p1": .array([Self.agentRow("stale-1", status: "sleeping")]),
                "p2": .array([
                    Self.agentRow("active-2", status: "sleeping", name: "Stale-Tier2"),
                    Self.agentRow("sleep-2", status: "sleeping")
                ])
            ]),
            "agentsMeta": .object([
                "sleep-2": .object(["detailedStatus": .object(["state": .string("idle")])])
            ])
        ])
        let pending = CompanionPendingTier2(
            snapshotID: "s1",
            revision: UUID(),
            activeIDs: ["active-2"],
            point: nil,
            rereadProjects: ["p1"]
        )

        let completed = CompanionProgressiveSnapshot.completing(catalog, with: tier2, pending: pending)
        // p1 was reread since Tier 1, so Tier 2 must not overwrite it.
        #expect(completed["agents"]?["p1"].arrayValue.map { $0["id"]?.string } == ["fresh-1"])
        // p2 keeps active-2 from Tier 1 and appends sleep-2 + its metadata.
        let p2Rows = completed["agents"]?["p2"].arrayValue ?? []
        #expect(p2Rows.map { $0["id"]?.string } == ["active-2", "sleep-2"])
        #expect(p2Rows.first?["name"] == .string("Tier1-Active"))
        #expect(completed["agentsMeta"]?["sleep-2"] != nil)
    }

    @Test func patchingMetaRemovesNullDetailedStatusKeyInsteadOfStoringNull() {
        let catalog: AnnexJSON = .object([
            "agentsMeta": .object([
                "a1": .object([
                    "detailedStatus": .object(["state": .string("working")]),
                    "preserved": .string("keep")
                ])
            ])
        ])

        let cleared = CompanionProgressiveSnapshot.patchingMeta(
            catalog,
            agentID: "a1",
            status: ["detailedStatus": .null]
        )
        // Must delete the key completely rather than writing `.null` into the dictionary.
        if case .object(let meta)? = cleared["agentsMeta"],
           case .object(let entry)? = meta["a1"] {
            #expect(entry["detailedStatus"] == nil)
            #expect(entry["preserved"] == .string("keep"))
        } else {
            Issue.record("Expected agentsMeta.a1 object")
        }

        let updated = CompanionProgressiveSnapshot.patchingMeta(
            cleared,
            agentID: "a1",
            status: ["detailedStatus": .object(["state": .string("thinking")])]
        )
        #expect(updated["agentsMeta"]?["a1"]?["detailedStatus"]?["state"] == .string("thinking"))
    }

    @Test func projectStatePatchedHandlesSingleFlagAndActivityChangeIdleRule() {
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_003_600)
        let wasIdle = CompanionProjectState(pinned: false, inactive: false, idle: true, lastActivity: t1)

        // Row with neither pinned nor inactive preserves previous state.
        #expect(CompanionProjectState.patched(.object(["name": .string("App")]), was: wasIdle) == wasIdle)

        // Single-flag patch containing only "pinned": true clears idle.
        let pinnedOnly = CompanionProjectState.patched(.object(["pinned": .bool(true)]), was: wasIdle)
        #expect(pinnedOnly?.pinned == true)
        #expect(pinnedOnly?.idle == false)

        // Single-flag patch containing only "inactive": true marks idle.
        let inactiveOnly = CompanionProjectState.patched(
            .object(["inactive": .bool(true)]),
            was: CompanionProjectState(pinned: false, inactive: false, idle: false, lastActivity: t1)
        )
        #expect(inactiveOnly?.inactive == true)
        #expect(inactiveOnly?.idle == true)

        // Same lastActivityAt retains idle when pinned=false and idle is omitted.
        let unchangedActivity = CompanionProjectState.patched(.object([
            "pinned": .bool(false),
            "lastActivityAt": .integer(Int64(t1.timeIntervalSince1970 * 1_000))
        ]), was: wasIdle)
        #expect(unchangedActivity?.idle == true)

        // Newer lastActivityAt clears idle when idle is omitted.
        let changedActivity = CompanionProjectState.patched(.object([
            "pinned": .bool(false),
            "lastActivityAt": .integer(Int64(t2.timeIntervalSince1970 * 1_000))
        ]), was: wasIdle)
        #expect(changedActivity?.idle == false)
    }

    // MARK: - CompanionPreferences

    @MainActor @Test func projectSortAndIdleExpandedPersistAndInvalidSortFallsBack() throws {
        let (defaults, suite) = try Self.makeIsolatedDefaults(prefix: "prefs-sort-idle")
        defer { defaults.removePersistentDomain(forName: suite) }

        let prefs = CompanionPreferences(defaults: defaults, systemDeviceName: "Test Phone")
        #expect(prefs.projectSort == .recent)
        #expect(prefs.idleExpanded == false)

        prefs.projectSort = .alphabetical
        prefs.idleExpanded = true
        let reloaded = CompanionPreferences(defaults: defaults, systemDeviceName: "Test Phone")
        #expect(reloaded.projectSort == .alphabetical)
        #expect(reloaded.idleExpanded == true)

        reloaded.projectSort = .custom
        reloaded.idleExpanded = false
        let reloadedAgain = CompanionPreferences(defaults: defaults, systemDeviceName: "Test Phone")
        #expect(reloadedAgain.projectSort == .custom)
        #expect(reloadedAgain.idleExpanded == false)

        defaults.set("unknown-sort-mode", forKey: "companion.projectSort")
        #expect(CompanionPreferences(defaults: defaults, systemDeviceName: "Test Phone").projectSort == .recent)
    }

    @MainActor @Test func initCapsPreStoredRecentAgentsAtThreeAndRewritesLegacyAgentsTab() throws {
        let (defaults, suite) = try Self.makeIsolatedDefaults(prefix: "prefs-init-migrate")
        defer { defaults.removePersistentDomain(forName: suite) }

        let fiveTargets = (0..<5).map { CompanionTarget(hostID: "h1", projectID: "p1", agentID: "a\($0)") }
        defaults.set(try JSONEncoder().encode(fiveTargets), forKey: "companion.recentAgents")
        defaults.set("agents", forKey: "companion.lastTab")

        let prefs = CompanionPreferences(defaults: defaults, systemDeviceName: "Test Phone")
        #expect(prefs.recentAgents == Array(fiveTargets.prefix(3)))
        #expect(prefs.lastTab == .search)
        #expect(defaults.string(forKey: "companion.lastTab") == CompanionTab.search.rawValue)
    }

    @MainActor @Test func retainAppearancePrunesStaleClearedAppearanceHostIDs() throws {
        let (defaults, suite) = try Self.makeIsolatedDefaults(prefix: "prefs-retain-cleared")
        defer { defaults.removePersistentDomain(forName: suite) }

        let prefs = CompanionPreferences(defaults: defaults, systemDeviceName: "Test Phone")
        prefs.clearAppearance(hostID: "h1")
        prefs.clearAppearance(hostID: "h2")
        #expect(prefs.clearedAppearanceHostIDs == ["h1", "h2"])

        prefs.retainAppearance(on: ["h1"])
        #expect(prefs.clearedAppearanceHostIDs == ["h1"])
    }

    @MainActor @Test func themeResolutionPrefersCachedThemeWhenDisconnectedAcrossAllOverloads() throws {
        let (defaults, suite) = try Self.makeIsolatedDefaults(prefix: "prefs-theme-cache")
        defer { defaults.removePersistentDomain(forName: suite) }

        let cachedTheme = Self.makeTheme(id: "cached-theme", name: "Cached")
        let liveTheme = Self.makeTheme(id: "live-theme", name: "Live")
        let dispatcherTheme = Self.makeTheme(id: "dispatcher-theme", name: "Dispatcher")

        let prefs = CompanionPreferences(defaults: defaults, systemDeviceName: "Test Phone")
        prefs.appearanceCache.remember(hostID: "h1", theme: cachedTheme, icons: .init())
        prefs.appearanceCache.remember(hostID: "h2", theme: dispatcherTheme, icons: .init())
        prefs.refreshAppearanceCache()

        var disconnected = CompanionHost(id: "h1", name: "Mac", endpoint: "", connection: .reconnecting, projects: [])
        disconnected.theme = liveTheme
        var connected = disconnected
        connected.connection = .connected

        // theme(forHost:hosts:) uses cache when host exists but is not connected, and live theme when connected.
        #expect(prefs.theme(forHost: "h1", hosts: [disconnected]).id == "cached-theme")
        #expect(prefs.theme(forHost: "h1", hosts: [connected]).id == "live-theme")

        // theme(forHost:metadata:) uses cache when metadata is disconnected, and live theme when connected.
        #expect(prefs.theme(forHost: "h1", metadata: CompanionHostMetadata(disconnected)).id == "cached-theme")
        #expect(prefs.theme(forHost: "h1", metadata: CompanionHostMetadata(connected)).id == "live-theme")

        // sharedTheme(hostThemes:) uses cache when entry is disconnected, live theme when connected,
        // and respects lastDispatcherHostID on the dispatcher tab.
        prefs.lastTab = .home
        prefs.lastHostID = "h1"
        prefs.lastDispatcherHostID = "h2"
        #expect(prefs.sharedTheme(hostThemes: [CompanionHostThemeEntry(disconnected)]).id == "cached-theme")
        #expect(prefs.sharedTheme(hostThemes: [CompanionHostThemeEntry(connected)]).id == "live-theme")

        prefs.lastTab = .dispatcher
        #expect(prefs.sharedTheme(hostThemes: [CompanionHostThemeEntry(connected)]).id == "dispatcher-theme")
    }

    // MARK: - CompanionAutoQuotaDecoding

    @Test func helperAutoValueAndScopesValidateStrictStringsDropInvalidAndDecodeChoices() throws {
        #expect(CompanionHelperAuto.Value(json: .bool(true)) == .enabled(true))
        #expect(CompanionHelperAuto.Value(json: .bool(false)) == .enabled(false))
        #expect(CompanionHelperAuto.Value(json: .string("off")) == .off)
        #expect(CompanionHelperAuto.Value(json: .null) == .inherit)

        // Only exact lowercase "off" is valid for string values.
        for invalid: AnnexJSON in [.string("on"), .string("OFF"), .string("inherit"), .string(""), .integer(1), .array([])] {
            #expect(CompanionHelperAuto.Value(json: invalid) == nil)
        }

        let payload: AnnexJSON = .object([
            "effective": .bool(true),
            "source": .string("project"),
            "scopes": .object([
                "project": .object([
                    "value": .bool(true),
                    "editable": .bool(true),
                    "choices": .array([.bool(true), .bool(false), .string("off"), .null, .string("bogus")])
                ]),
                "malformed": .object([
                    "value": .string("unknown_mode"),
                    "editable": .bool(true),
                    "choices": .array([.bool(true)])
                ])
            ])
        ])
        let auto = try #require(CompanionHelperAuto(json: payload))
        #expect(auto.scopes["malformed"] == nil)
        let projectScope = try #require(auto.scopes["project"])
        #expect(projectScope.value == .enabled(true))
        #expect(projectScope.editable == true)
        #expect(projectScope.choices == [.enabled(true), .enabled(false), .off, .inherit])
    }

    @Test func quotaWindowAcceptsExactZeroAndHundredBoundsAndRejectsNonArrayModels() throws {
        let zeroInt = try #require(CompanionHelperQuota.Window(json: .object(["usedPercent": .integer(0)])))
        let zeroDouble = try #require(CompanionHelperQuota.Window(json: .object(["usedPercent": .number(0.0)])))
        let hundredInt = try #require(CompanionHelperQuota.Window(json: .object(["usedPercent": .integer(100)])))
        let hundredDouble = try #require(CompanionHelperQuota.Window(json: .object(["usedPercent": .number(100.0)])))
        #expect(zeroInt.usedPercent == 0)
        #expect(zeroDouble.usedPercent == 0)
        #expect(hundredInt.usedPercent == 100)
        #expect(hundredDouble.usedPercent == 100)

        for outOfBounds: AnnexJSON in [.number(-0.01), .number(100.01), .number(.nan), .number(.infinity)] {
            let window = try #require(CompanionHelperQuota.Window(json: .object(["usedPercent": outOfBounds])))
            #expect(window.usedPercent == nil)
        }

        // Non-array models must decode as nil (distinct from an explicit empty array).
        for nonArray: AnnexJSON in [.string("gemini"), .integer(1), .object([:]), .bool(true)] {
            let window = try #require(CompanionHelperQuota.Window(json: .object(["models": nonArray])))
            #expect(window.models == nil)
        }
        let explicitEmpty = try #require(CompanionHelperQuota.Window(json: .object(["models": .array([])])))
        #expect(explicitEmpty.models == [])
        let mixedModels = try #require(CompanionHelperQuota.Window(json: .object([
            "models": .array([.string("gemini-pro"), .integer(42), .string("claude")])
        ])))
        #expect(mixedModels.models == ["gemini-pro", "claude"])
    }

    @Test func autoBudgetPolicyEnforcesClosedSchemaVersionProvidersAndReserveBounds() throws {
        // Exact boundary reserves 0 and 100 are valid.
        let boundary = try #require(CompanionAutoBudgetPolicy(json: .object([
            "version": .integer(1),
            "enabled": .bool(true),
            "reserves": .object(["claude-code": .integer(0), "codex-cli": .integer(100)])
        ])))
        #expect(boundary.ceiling(for: "claude-code") == 100)
        #expect(boundary.ceiling(for: "codex-cli") == 0)
        #expect(boundary.ceiling(for: "antigravity-cli") == 90)

        // Optional antigravity-cli reserve is accepted.
        let withAntigravity = try #require(CompanionAutoBudgetPolicy(json: .object([
            "version": .integer(1),
            "enabled": .bool(true),
            "reserves": .object([
                "claude-code": .integer(10),
                "codex-cli": .integer(20),
                "antigravity-cli": .integer(25)
            ])
        ])))
        #expect(withAntigravity.ceiling(for: "antigravity-cli") == 75)

        // Closed top-level schema rejects extra unknown keys.
        #expect(CompanionAutoBudgetPolicy(json: .object([
            "version": .integer(1),
            "enabled": .bool(true),
            "reserves": .object(["claude-code": .integer(10), "codex-cli": .integer(20)]),
            "extra": .bool(false)
        ])) == nil)

        // Only version 1 is accepted.
        for badVersion: AnnexJSON in [.integer(0), .integer(2), .string("1")] {
            #expect(CompanionAutoBudgetPolicy(json: .object([
                "version": badVersion,
                "enabled": .bool(true),
                "reserves": .object(["claude-code": .integer(10), "codex-cli": .integer(20)])
            ])) == nil)
        }

        // Both claude-code and codex-cli are required.
        #expect(CompanionAutoBudgetPolicy(json: .object([
            "version": .integer(1),
            "enabled": .bool(true),
            "reserves": .object(["claude-code": .integer(10)])
        ])) == nil)
        #expect(CompanionAutoBudgetPolicy(json: .object([
            "version": .integer(1),
            "enabled": .bool(true),
            "reserves": .object(["codex-cli": .integer(10)])
        ])) == nil)

        // Unknown provider keys in reserves are rejected.
        #expect(CompanionAutoBudgetPolicy(json: .object([
            "version": .integer(1),
            "enabled": .bool(true),
            "reserves": .object([
                "claude-code": .integer(10),
                "codex-cli": .integer(20),
                "copilot-cli": .integer(15)
            ])
        ])) == nil)

        // Out-of-range reserves (<0 or >100) reject the entire policy, including on antigravity-cli.
        for invalidReserve: AnnexJSON in [.integer(-1), .integer(101), .number(50.5), .string("10")] {
            #expect(CompanionAutoBudgetPolicy(json: .object([
                "version": .integer(1),
                "enabled": .bool(true),
                "reserves": .object([
                    "claude-code": .integer(10),
                    "codex-cli": .integer(20),
                    "antigravity-cli": invalidReserve
                ])
            ])) == nil)
            #expect(CompanionAutoBudgetPolicy(json: .object([
                "version": .integer(1),
                "enabled": .bool(true),
                "reserves": .object([
                    "claude-code": invalidReserve,
                    "codex-cli": .integer(20)
                ])
            ])) == nil)
        }
    }

    @Test func helperQuotaDropsUnnamedModelWindowsAndStartWarningRejectsEmptyMessage() throws {
        let quota = try #require(CompanionHelperQuota(json: .object([
            "state": .string("known"),
            "modelWindows": .array([
                .object(["usedPercent": .integer(50)]),
                .object(["name": .integer(123), "usedPercent": .integer(60)]),
                .object(["name": .string("opus"), "usedPercent": .integer(75)])
            ])
        ])))
        #expect(quota.modelWindows.map(\.name) == ["opus"])
        #expect(quota.modelWindows.first?.window.usedPercent == 75)

        // Start warning requires a non-empty message and string code.
        #expect(CompanionHelperStartWarning(json: .object([
            "code": .string("quota_low"),
            "message": .string("")
        ])) == nil)
        #expect(CompanionHelperStartWarning(json: .object([
            "code": .string("quota_low")
        ])) == nil)
        #expect(CompanionHelperStartWarning(json: .object([
            "message": .string("Running low")
        ])) == nil)
        let validWarning = try #require(CompanionHelperStartWarning(json: .object([
            "code": .string("quota_low"),
            "message": .string("Running low")
        ])))
        #expect(validWarning.code == "quota_low" && validWarning.message == "Running low")
    }
}
