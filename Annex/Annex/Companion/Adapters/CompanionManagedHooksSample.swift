import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// The sample computer's hooks: one agent's review ledger, in memory, answering in the real route's JSON so the demo
/// and the tests go through the same decoding and checks as a paired computer. Runs nothing and contacts nothing.
nonisolated struct CompanionManagedHooksSample: Sendable {
    struct Hook: Sendable {
        var pluginID: String
        var constituentKey: String
        var event: String
        var script: String
        var isEligible: Bool
        fileprivate var state = "unapproved"
        fileprivate var reviewID: String?
        fileprivate var expiresAt: Int64?

        init(pluginID: String, constituentKey: String, event: String, script: String, isEligible: Bool) {
            self.pluginID = pluginID; self.constituentKey = constituentKey
            self.event = event; self.script = script; self.isEligible = isEligible
        }
        /// Stands in for the computer's plan digest: it changes whenever the reviewed content does.
        var digest: String { CompanionManagedHookDigest.sha256(Data("\(pluginID)/\(constituentKey)/\(event)/\(script)".utf8)) }
    }
    private struct Inspection: Sendable { var reviewID: String; var bytes: Data; var offset: Int; var expiresAt: Int64; var proof: String }

    var hooks: [Hook]
    var chunkBytes: Int
    private var inspections: [String: Inspection] = [:]
    private var issued = 0

    static let guardScript = """
        // Refuses a shell command that would delete files outside the worktree.
        const input = JSON.parse(require("fs").readFileSync(0, "utf8"));
        const blocked = input.toolName === "shell";
        console.log(JSON.stringify({ decision: blocked ? "deny" : "allow" }));

        """

    init(hooks: [Hook] = [
        .init(pluginID: "shell-guard", constituentKey: "guard", event: "permission.request", script: CompanionManagedHooksSample.guardScript, isEligible: true),
        .init(pluginID: "session-notes", constituentKey: "summary", event: "session.end",
              script: "console.log(JSON.stringify({ decision: \"allow\" }));\n", isEligible: false)
    ], chunkBytes: Int = CompanionManagedHookLimits.chunkBytes) {
        self.hooks = hooks
        self.chunkBytes = chunkBytes
    }

    mutating func respond(to body: Data, now: Date) -> AnnexHTTPResponse {
        let reply = self.reply(to: (try? JSONDecoder().decode(AnnexJSON.self, from: body)) ?? .null,
                          now: Int64(now.timeIntervalSince1970 * 1000))
        let json: AnnexJSON = .object(["version": .integer(1), "capabilities": CompanionManagedHookReply.capabilities, reply.0: reply.1])
        return .init(status: 200, data: (try? JSONEncoder().encode(json)) ?? Data())
    }

    private mutating func reply(to request: AnnexJSON, now: Int64) -> (String, AnnexJSON) {
        func error(_ code: String) -> (String, AnnexJSON) { ("error", .string(code)) }
        for index in hooks.indices where ["proposed", "reviewed"].contains(hooks[index].state) && (hooks[index].expiresAt ?? 0) <= now {
            hooks[index].state = "expired"
        }
        inspections = inspections.filter { $0.value.expiresAt > now }
        guard let action = request["action"]?.string else { return error("invalid") }
        if action == "status" { return ("statuses", .array(hooks.map(status))) }
        guard let index = hooks.firstIndex(where: {
            $0.pluginID == request["pluginId"]?.string && $0.constituentKey == request["constituentKey"]?.string
        }) else { return error("unavailable") }

        if action == "propose" {
            if hooks[index].state != "approved" {
                issued += 1
                hooks[index].state = "proposed"
                hooks[index].reviewID = "sample-review-\(issued)"
                hooks[index].expiresAt = now + 600_000
            }
            return ("status", status(hooks[index]))
        }
        let hook = hooks[index], isOpen = ["proposed", "reviewed"].contains(hook.state)
        guard let reviewID = hook.reviewID, reviewID == request["reviewId"]?.string,
              hook.digest == request["expectedDigest"]?.string else { return error("stale") }
        switch action {
        case "review":
            guard isOpen else { return error("stale") }
            hooks[index].state = "reviewed"
            guard let bytes = try? JSONEncoder().encode(review(hooks[index])) else { return error("unavailable") }
            issued += 1
            let id = "sample-inspection-\(issued)", expires = now + 600_000
            inspections[id] = .init(reviewID: reviewID, bytes: bytes, offset: 0, expiresAt: expires, proof: "sample-proof-\(issued)")
            return ("inspection", .object(["id": .string(id), "size": .integer(Int64(bytes.count)),
                "sha256": .string(CompanionManagedHookDigest.sha256(bytes)), "expiresAt": .integer(expires)]))
        case "chunk", "approve":
            guard hook.state == "reviewed", let id = request["inspectionId"]?.string, var inspection = inspections[id],
                  inspection.reviewID == reviewID else { return error("stale") }
            if action == "approve" {
                guard inspection.offset == inspection.bytes.count, request["contentProof"]?.string == inspection.proof else { return error("stale") }
                inspections[id] = nil
                guard hook.isEligible else { return error("unsupported") }
                hooks[index].state = "approved"
                return ("status", status(hooks[index]))
            }
            guard request["offset"]?.int == inspection.offset, inspection.offset < inspection.bytes.count else { return error("stale") }
            let start = inspection.offset, end = min(start + chunkBytes, inspection.bytes.count)
            inspection.offset = end
            inspections[id] = inspection
            var chunk: [String: AnnexJSON] = ["offset": .integer(Int64(start)), "nextOffset": .integer(Int64(end)),
                "data": .string(inspection.bytes.subdata(in: start..<end).base64EncodedString()), "complete": .bool(end == inspection.bytes.count)]
            if end == inspection.bytes.count { chunk["contentProof"] = .string(inspection.proof) }
            return ("chunk", .object(chunk))
        case "deny", "cancel":
            guard isOpen else { return error("stale") }
            hooks[index].state = action == "deny" ? "denied" : "retired"
        case "revoke": hooks[index].state = "revoked"
        default: return error("invalid")
        }
        inspections = inspections.filter { $0.value.reviewID != reviewID }
        return ("status", status(hooks[index]))
    }

    // MARK: Documents

    private func planDigest(_ hook: Hook) -> AnnexJSON {
        .object(["version": .integer(1), "algorithm": .string("sha256"), "sha256": .string(hook.digest)])
    }

    func status(_ hook: Hook) -> AnnexJSON {
        let isOpen = ["proposed", "reviewed"].contains(hook.state)
        return .object(["pluginId": .string(hook.pluginID), "constituentKey": .string(hook.constituentKey),
            "executionPlanDigest": planDigest(hook), "state": .string(hook.state),
            "registration": .string(["retired", "revoked", "stale"].contains(hook.state) ? "retired" : "not_registered"),
            "lastInvocation": .string("never"), "capability": .string(hook.isEligible ? "eligible" : "unsupported"),
            "reason": .string(hook.isEligible ? "needs_you_exact_plan" : "provider_confinement_evidence_unavailable"),
            "reviewId": hook.reviewID.map(AnnexJSON.string) ?? .null,
            "expiresAt": isOpen ? hook.expiresAt.map(AnnexJSON.integer) ?? .null : .null])
    }

    func review(_ hook: Hook) -> AnnexJSON {
        let script = Data(hook.script.utf8), asset = Data([0, 1, 2, 3])
        func shaBytes(_ data: Data) -> AnnexJSON { .string(CompanionManagedHookDigest.sha256(data)) }
        func sha(_ text: String) -> AnnexJSON { shaBytes(Data(text.utf8)) }
        func planFile(_ path: String, _ data: Data, executable: Bool) -> AnnexJSON {
            .object(["path": .string(path), "sha256": shaBytes(data), "bytes": .integer(Int64(data.count)),
                     "executable": .bool(executable), "mode": .string(executable ? "0500" : "0400")])
        }
        func file(_ path: String, _ data: Data, text: String?, executable: Bool) -> AnnexJSON {
            .object(["path": .string(path), "encoding": .string(text == nil ? "base64" : "utf8"),
                     "content": .string(text ?? data.base64EncodedString()), "sha256": shaBytes(data), "executable": .bool(executable)])
        }
        let everything: AnnexJSON = .object(["language": .string("all")])
        let plugin: AnnexJSON = .object(["id": .string(hook.pluginID), "revision": .integer(1), "scope": .string("project"),
            "integrity": .string("verified"),
            "constituents": .array([.object(["key": .string(hook.constituentKey), "kind": .string("hook"), "assetId": .string("\(hook.pluginID)-hook"),
                "revision": .integer(1), "sha256": sha(hook.script)])]),
            "inventory": .array([planFile("guard.js", script, executable: true), planFile("support/icon.bin", asset, executable: false)])])
        let handler: AnnexJSON = .object(["pluginId": .string(hook.pluginID), "constituentKey": .string(hook.constituentKey),
            "event": .string(hook.event), "nativeMapping": .null, "sourceContract": .string("clubhouse"), "commandSha256": sha("node"),
            "argsSha256": sha("guard.js"), "contractSha256": sha("contract"), "matcher": everything, "timeoutSeconds": .integer(30),
            "asynchronous": .bool(false), "cwd": .string("bundle-root"), "envNames": .array([]), "selected": .bool(true), "excluded": .bool(false)])
        let plan: AnnexJSON = .object(["version": .integer(1),
            "target": .object(["provider": .string("claude-code"), "runtime": .string("terminal"), "platform": .string("darwin"), "adapterVersion": .integer(1)]),
            "digestContext": .object(["previous": .null, "proposed": planDigest(hook)]),
            "provenance": .array([.object(["pluginId": .string(hook.pluginID), "format": .string("clubhouse"), "importerVersion": .integer(1),
                "manifestSha256": sha("manifest"), "sourceSnapshotSha256": sha(hook.script),
                "repositoryUrl": .string("https://example.com/plugins/\(hook.pluginID)"), "commit": .null])]),
            "selections": .array([.object(["id": .string(hook.pluginID), "enabled": .bool(true), "excludedConstituents": .array([])])]),
            "plugins": .array([plugin]),
            "projection": .object(["instructions": .object(["destination": .string("CLAUDE.md"), "bytes": .integer(0), "sha256": sha(""), "order": .array([])]),
                "skills": .array([]), "mcps": .array([]), "handlerOrder": .array([handler]), "blocked": .bool(false), "reasonCodes": .array([])]),
            "protectedComposition": .object(["version": .string("composition-v1"), "provider": .string("claude-code"), "mandatoryFirst": .bool(true),
                "pluginCanReplace": .bool(false), "pluginCanExclude": .bool(false), "pluginCanOverwriteArray": .bool(false),
                "callbackCredentials": .string("host-only"), "permissionEvent": .string("PermissionRequest"),
                "mandatoryHandlers": .array([.string("clubhouse-permission")]), "statusIsPermissionEnforcement": .bool(false),
                "failure": .string("deny"), "cleanup": .string("ownership-receipt-only")]),
            "nativeIsolation": .object(["version": .integer(1), "strategy": .string("isolate-or-refuse"),
                "reload": .string("recheck-every-launch-resume-dispatch"), "effectiveRuntime": .string("terminal"), "hostWitness": .string("required-host-only")])])
        return .object(["finalPlan": plan, "status": status(hook), "event": .string(hook.event), "cadence": .string(hook.event),
            "matcher": everything, "projectedMatcher": hook.isEligible ? everything : .null, "nativeMapping": .null,
            "sourceContract": .string("clubhouse"), "projectedInput": .string(hook.isEligible ? "closed-event-tool-name-v1" : "unsupported"),
            "projectedOutput": .string(hook.isEligible ? "decision-v1" : "unsupported"), "command": .string("node"),
            "args": .array([.string("guard.js")]), "interpreter": .string("node"), "timeoutSeconds": .integer(30), "asynchronous": .bool(false),
            "failure": .string("deny"), "cwd": .string("bundle-root"), "envNames": .array([]), "writableBindings": .array([]),
            "restrictions": .array([.string("no ambient environment"), .string("snapshot read-only"), .string("network denied")]),
            "files": .array([file("guard.js", script, text: hook.script, executable: true),
                             file("support/icon.bin", asset, text: nil, executable: false)])])
    }
}
