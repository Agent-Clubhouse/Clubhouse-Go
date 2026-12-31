import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

// What a person reviews before allowing a Clubhouse grant request, and the digest that binds the answer to it. The desktop
// computes the same digest over its own copy (`src/shared/approval-routing.ts`, `canonical.ts`, `delete-agents.ts`) and
// refuses an answer whose digest differs, so every byte here has to match its JavaScript.

/// The desktop's `canonical()`: `JSON.stringify` with object keys sorted by UTF-16 code unit.
nonisolated enum CompanionCanonicalJSON {
    static func string(_ value: AnnexJSON) -> String {
        var out = ""
        write(value, indent: nil, to: &out)
        return out
    }
    /// The same content on indented lines, for reading. Never hashed.
    static func readable(_ value: AnnexJSON) -> String {
        var out = ""
        write(value, indent: 0, to: &out)
        return out
    }
    /// JavaScript's default `sort()` order.
    static func precedes(_ lhs: String, _ rhs: String) -> Bool { lhs.utf16.lexicographicallyPrecedes(rhs.utf16) }

    private static func write(_ value: AnnexJSON, indent: Int?, to out: inout String) {
        func list(_ open: String, _ close: String, count: Int, _ item: (Int, Int?, inout String) -> Void) {
            out += open
            for index in 0..<count {
                if index > 0 { out += "," }
                if let indent { out += "\n" + String(repeating: "  ", count: indent + 1) }
                item(index, indent.map { $0 + 1 }, &out)
            }
            if let indent, count > 0 { out += "\n" + String(repeating: "  ", count: indent) }
            out += close
        }
        switch value {
        case .null: out += "null"
        case .bool(let value): out += value ? "true" : "false"
        // JavaScript has one number type, so a whole number past 2^53 rounds there too.
        case .integer(let value): out += number(Double(value))
        case .number(let value): out += number(value)
        case .string(let value): quote(value, to: &out)
        case .array(let values):
            list("[", "]", count: values.count) { write(values[$0], indent: $1, to: &$2) }
        case .object(let fields):
            let keys = fields.keys.sorted(by: precedes)
            list("{", "}", count: keys.count) {
                quote(keys[$0], to: &$2)
                $2 += $1 == nil ? ":" : ": "
                write(fields[keys[$0]] ?? .null, indent: $1, to: &$2)
            }
        }
    }

    /// `JSON.stringify` of a string: `/` and characters outside ASCII stay as they are.
    private static func quote(_ value: String, to out: inout String) {
        out += "\""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x08: out += "\\b"
            case 0x09: out += "\\t"
            case 0x0A: out += "\\n"
            case 0x0C: out += "\\f"
            case 0x0D: out += "\\r"
            case 0..<0x20: out += "\\u00" + (scalar.value < 0x10 ? "0" : "") + String(scalar.value, radix: 16)
            default: out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
    }

    /// `Number.prototype.toString()`. Swift and JavaScript both pick the shortest digits that read back exactly, so only
    /// their layout differs.
    static func number(_ value: Double) -> String {
        guard value.isFinite else { return "null" }
        guard value != 0 else { return "0" }
        let parts = "\(value.magnitude)".split(separator: "e")
        let mantissa = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        var digits = mantissa.joined()[...]
        // Where the decimal point falls, counted from the first digit.
        var point = mantissa[0].count + (parts.count > 1 ? Int(parts[1]) ?? 0 : 0)
        while digits.first == "0" { digits.removeFirst(); point -= 1 }
        while digits.last == "0" { digits.removeLast() }
        let count = digits.count
        let text: String
        if point >= count, point <= 21 {
            text = digits + String(repeating: "0", count: point - count)
        } else if point > 0, point <= 21 {
            text = digits.prefix(point) + "." + digits.dropFirst(point)
        } else if point > -6, point <= 0 {
            text = "0." + String(repeating: "0", count: -point) + digits
        } else {
            let exponent = point - 1
            text = digits.prefix(1) + (count > 1 ? "." + digits.dropFirst() : "") + "e" + (exponent < 0 ? "-" : "+") + String(abs(exponent))
        }
        return (value < 0 ? "-" : "") + text
    }
}

/// One request's review, worked out once: the digest its answer carries, and which answers this device may send.
struct CompanionGrantReview: Equatable {
    /// The desktop's `GRANT_REQUEST_DETAILS_MAX` and `CONNECTION_APPROVAL_ARGUMENTS_MAX`.
    nonisolated static let maximumBytes = 20_000, maximumConnectionArguments = 4_000, maximumEndLength = 400
    nonisolated static let connectionTools: Set<String> = ["connect_agents", "disconnect_agents", "set_connection_tools"]
    /// The desktop's `CONNECTION_SWITCHES`.
    nonisolated static let connectionSwitches: Set<String> = ["get_status", "read_output", "check_connectivity", "send_message", "send_file",
                                                               "clear_agent", "compact_agent", "wake_agent"]

    /// A review the desktop asks for. A nil `canonical` means it can't be reviewed here.
    struct View: Equatable { var canonical: String? }

    /// The desktop refuses any answer to this request without the digest.
    let requiresDigest: Bool
    /// Bare lowercase hex, without the `sha256:` that `chat.permission` takes.
    let digest: String?
    let canAllow: Bool
    let canDecline: Bool

    init(_ request: CompanionGrantRequest) {
        let review = Self.reviewView(for: request), connection = Self.connectionView(for: request)
        let isFileOffer = Self.present(request.fileOfferReview) != nil
        requiresDigest = review != nil || (connection != nil && request.isRelayed)
        // The desktop refuses a digest on a file offer.
        digest = isFileOffer ? nil : (review ?? connection)?.canonical.map { CompanionManagedHookDigest.sha256(Data($0.utf8)) }
        canAllow = request.allowAnswer != nil && !request.reviewUnavailable && request.fileOfferOutcome == nil && (!requiresDigest || digest != nil)
        canDecline = request.canDecline && request.fileOfferOutcome == nil
    }

    /// It can only be allowed on the computer: this device wasn't sent the whole request, or can't bind it.
    func needsComputer(_ request: CompanionGrantRequest) -> Bool {
        request.fileOfferOutcome == nil && (request.reviewUnavailable || (requiresDigest && digest == nil))
    }

    /// The desktop's `reviewApprovalView`.
    static func reviewView(for request: CompanionGrantRequest) -> View? {
        let deleteReview = present(request.deleteReview)
        if request.reviewUnavailable || !isValid(deleteReview: deleteReview, toolName: request.toolName) { return View() }
        var body: [String: AnnexJSON] = [:]
        body["deleteReview"] = deleteReview.map(normalized(deleteReview:))
        body["remoteCreateReview"] = present(request.remoteCreateReview)
        body["browserEvaluateReview"] = present(request.browserEvaluateReview)
        body["grantChangeReview"] = present(request.grantChangeReview)
        if body.isEmpty {
            body["importReview"] = present(request.importReview)
            body["agentReview"] = present(request.agentReview)
            guard !body.isEmpty else { return nil }
            // An empty `details` is never sent; empty `arguments` count.
            body["details"] = request.details.flatMap { $0.isEmpty ? nil : .string($0) }
            body["arguments"] = request.rawArguments.map(AnnexJSON.string)
        }
        body["requestId"] = .string(request.id)
        let canonical = CompanionCanonicalJSON.string(.object(body))
        return View(canonical: canonical.utf8.count <= maximumBytes ? canonical : nil)
    }

    /// The desktop's `connectionApprovalView`: the operation and every exact argument.
    static func connectionView(for request: CompanionGrantRequest) -> View? {
        guard request.kind == .call, request.actions.contains("connection.manage"),
              let tool = request.toolName, connectionTools.contains(tool) else { return nil }
        guard let raw = request.rawArguments, raw.utf16.count <= maximumConnectionArguments,
              let args = try? JSONDecoder().decode(AnnexJSON.self, from: Data(raw.utf8)), case .object = args,
              isValidEnd(args["from"]), isValidEnd(args["to"]) else { return View() }
        let twoWay = [args["twoWay"], args["two_way"]].compactMap { $0 }
        guard twoWay.allSatisfy({ if case .bool = $0 { true } else { false } }), Set(twoWay.map(CompanionCanonicalJSON.string)).count <= 1,
              isValidTools(args["allow"]), isValidTools(args["allow_back"]),
              tool != "set_connection_tools" || args["allow"] != nil else { return View() }
        let actions = request.actions.sorted(by: CompanionCanonicalJSON.precedes).map(AnnexJSON.string)
        return View(canonical: CompanionCanonicalJSON.string(.object(["tool": .string(tool), "actions": .array(actions), "args": args])))
    }

    /// The desktop's `deleteReviewError`. An item's `mode` is allowed only where the desktop can act on it.
    nonisolated static func isValid(deleteReview: AnnexJSON?, toolName: String?) -> Bool {
        guard let deleteReview else { return true }
        guard case .array(let items)? = deleteReview["items"] else { return false }
        return items.allSatisfy { item in
            switch item {
            case .array: return true   // JavaScript counts a list as an object without a mode.
            case .object: break
            default: return false
            }
            guard let mode = item["mode"] else { return true }
            guard item["worktree"] == .string("delete") else { return false }
            return mode == .string("delete") || (mode == .string("save-patch") && toolName == "agent.deleteWithPatch")
        }
    }

    /// The desktop's `normalizedDeleteReview`: an explicit delete is the same review as no mode.
    nonisolated static func normalized(deleteReview: AnnexJSON) -> AnnexJSON {
        guard case .object(var review) = deleteReview, case .array(let items)? = review["items"] else { return deleteReview }
        review["items"] = .array(items.map { item in
            guard case .object(var fields) = item, fields["mode"] == .string("delete") else { return item }
            fields["mode"] = nil
            return .object(fields)
        })
        return .object(review)
    }

    /// The desktop skips a review JavaScript reads as false.
    nonisolated static func present(_ value: AnnexJSON?) -> AnnexJSON? {
        switch value {
        case nil, .null, .bool(false), .string(""), .integer(0), .number(0): nil
        default: value
        }
    }

    nonisolated private static func isValidEnd(_ value: AnnexJSON?) -> Bool {
        guard let text = value?.string, text.utf16.count <= maximumEndLength else { return false }
        let scalars = text.unicodeScalars
        // JavaScript's `trim()`; its other whitespace is under 32 and refused below.
        let isBlank = scalars.allSatisfy { $0.properties.generalCategory == .spaceSeparator || [0xFEFF, 0x2028, 0x2029].contains($0.value) }
        return !isBlank && scalars.allSatisfy { $0.value >= 32 && $0.value != 127 }
    }

    nonisolated private static func isValidTools(_ value: AnnexJSON?) -> Bool {
        guard let value else { return true }
        guard case .array(let tools) = value, tools.count <= connectionSwitches.count else { return false }
        return tools.allSatisfy { $0.string.map(connectionSwitches.contains) == true }
    }
}

extension CompanionGrantRequest {
    /// Listed by this computer for another one.
    var isRelayed: Bool { originMachine != nil || originName != nil || originRequestID != nil }
    var requiresReviewedDigest: Bool { CompanionGrantReview(self).requiresDigest }
    var reviewedDigest: String? { CompanionGrantReview(self).digest }
    /// Allow needs a review this device can show whole and bind.
    var canAllowGrant: Bool { CompanionGrantReview(self).canAllow }
    /// Declining is never held back by a review this device can't show.
    var canDeclineGrant: Bool { CompanionGrantReview(self).canDecline }
    /// The `reviewedDigest` an answer carries. Check `canAllowGrant` before sending an Allow.
    func digestToSend(for answer: Answer) -> String? {
        let review = CompanionGrantReview(self)
        return answer.allows && !review.canAllow ? nil : review.digest
    }
    /// `details` when it says more than the detail and arguments shown beside it.
    var additionalDetails: String? {
        guard let details, !details.isEmpty else { return nil }
        let shown = [detail, arguments].compactMap { $0 }
        return shown.contains(details) || details == shown.joined(separator: "\n\n") ? nil : details
    }
}

/// A structured review in plain words: labelled values, notes, and code shown whole. It is what a person reads before
/// Allow, so every field that matters is here and the raw request can stay closed. A field this version doesn't know
/// is shown under its own name rather than left to the raw request.
struct CompanionGrantReviewSection: Identifiable, Equatable {
    struct Row: Equatable { let label: String, value: String }
    let id: String
    let title: String
    var rows: [Row] = []
    var notes: [String] = []
    var warnings: [String] = []
    var code: String?

    /// The structured reviews a request carries, or the connection change it asks for.
    static func sections(for request: CompanionGrantRequest) -> [Self] {
        var sections: [Self] = []
        for (key, value) in reviews(in: request) {
            guard case .object = value else {
                sections.append(.init(id: key, title: "Review", rows: [row("Review", value)].compactMap { $0 }))
                continue
            }
            switch key {
            case "agentReview": sections.append(agent(value))
            case "importReview": sections.append(repository(value))
            case "deleteReview": sections += deletions(value)
            case "remoteCreateReview": sections.append(group(value))
            case "browserEvaluateReview": sections.append(browser(value))
            case "grantChangeReview": sections.append(permission(value))
            default: sections.append(file(value))
            }
        }
        if sections.isEmpty, let connection = connection(request) { sections.append(connection) }
        return sections
    }

    /// Every review as sent, on indented lines: the exact content behind the summary.
    static func rawReview(for request: CompanionGrantRequest) -> String? {
        let reviewed = Dictionary(uniqueKeysWithValues: reviews(in: request))
        return reviewed.isEmpty ? nil : shown(CompanionCanonicalJSON.readable(.object(reviewed)))
    }

    private static func reviews(in request: CompanionGrantRequest) -> [(String, AnnexJSON)] {
        [("agentReview", request.agentReview), ("importReview", request.importReview), ("deleteReview", request.deleteReview),
         ("remoteCreateReview", request.remoteCreateReview), ("browserEvaluateReview", request.browserEvaluateReview),
         ("grantChangeReview", request.grantChangeReview), ("fileOfferReview", request.fileOfferReview)]
            .compactMap { key, value in CompanionGrantReview.present(value).map { (key, $0) } }
    }

    /// Hidden and reordering characters are spelled out, so a name or script can't look like another.
    private static func shown(_ text: String) -> String { CompanionManagedHookText.inline(text) }
    private static func text(_ value: AnnexJSON?) -> String? {
        switch value {
        case nil, .null, .string(""): nil
        case .string(let text): shown(text)
        case .some(let other): shown(CompanionCanonicalJSON.string(other))
        }
    }
    private static func row(_ label: String, _ value: AnnexJSON?) -> Row? { text(value).map { .init(label: label, value: $0) } }
    /// A list's items. Something else where a list belongs is one item, so it is still shown.
    private static func items(_ value: AnnexJSON?) -> [AnnexJSON] {
        switch value {
        case nil, .null: []
        case .array(let values): values
        case .some(let other): [other]
        }
    }
    private static func strings(_ value: AnnexJSON?) -> [String] { items(value).compactMap(text) }
    private static func listRow(_ label: String, _ value: AnnexJSON?) -> Row? {
        guard value != nil, value != .null else { return nil }
        let entries = strings(value)
        return .init(label: label, value: entries.isEmpty ? "None" : entries.joined(separator: ", "))
    }
    private static func yesNo(_ label: String, _ value: AnnexJSON?) -> Row? {
        if case .bool(let flag)? = value { return .init(label: label, value: flag ? "Yes" : "No") }
        return row(label, value)
    }
    private static func named(_ label: String, _ value: AnnexJSON?, _ names: [String: String]) -> Row? {
        text(value).map { .init(label: label, value: names[$0] ?? $0) }
    }
    /// Fields `known` doesn't list, under their own names.
    private static func others(_ value: AnnexJSON?, _ known: Set<String>, under label: String = "") -> [Row] {
        guard case .object(let fields)? = value else { return [row(label.isEmpty ? "Value" : label, value)].compactMap { $0 } }
        return fields.keys.filter { !known.contains($0) }.sorted(by: CompanionCanonicalJSON.precedes)
            .compactMap { row(shown(label.isEmpty ? $0 : "\(label): \($0)"), fields[$0]) }
    }

    // The desktop's labels for these settings.
    private static let accessNames = ["plan": "Plan", "ask": "Ask first", "auto_edit": "Auto-accept edits", "auto": "Auto",
                                      "full_access": "Full access", "bypass": "Full access"]
    private static let sandboxNames = ["read-only": "Read only", "workspace-write": "Workspace write", "danger-full-access": "No sandbox"]
    private static let approvalNames = ["untrusted": "Ask for untrusted commands", "on-request": "Ask when needed", "never": "Never ask"]

    private static func agent(_ review: AnnexJSON) -> Self {
        let settings = review["settings"], setup = review["setup"]
        var rows = [
            row("Name", review["name"]),
            .init(label: "Template", value: text(review["templateName"]) ?? text(review["templateId"]) ?? "From scratch"),
            row("Project", review["projectPath"]) ?? row("Project", review["projectId"])
        ].compactMap { $0 }
        var warnings: [String] = []
        if let settings {
            let access = settings["access"].flatMap { text($0) == nil ? nil : $0 }
            let freeAgent = access == nil && settings["freeAgentMode"] == .bool(true)
            rows += [row("CLI", settings["orchestrator"]), row("Model", settings["model"]), row("Effort", settings["effort"]),
                     row("Context window", settings["contextWindow"]),
                     freeAgent ? .init(label: "Access", value: "Free Agent Mode") : named("Access", access, accessNames),
                     named("Sandbox", settings["sandbox"], sandboxNames),
                     named("Approval policy", settings["approvalPolicy"], approvalNames),
                     idleSleep(settings["idleSleep"]),
                     row("Helper template", settings["helperTemplateId"])].compactMap { $0 }
            if freeAgent { warnings.append("Free Agent Mode: the agent may act without asking for permission.") }
            if access == .string("full_access") || access == .string("bypass") {
                warnings.append("Full access: the agent acts without asking for permission.")
            }
            if settings["sandbox"] == .string("danger-full-access") {
                warnings.append("No sandbox: its commands can reach everything on the computer.")
            }
            if settings["approvalPolicy"] == .string("never") { warnings.append("It never asks before running commands.") }
            if let policy = settings["orchestration"], policy != .null {
                rows += orchestration(policy)
                if policy["access"] == .string("bypass") || policy["access"] == .string("full_access") {
                    warnings.append("Its helpers can get full access.")
                }
            }
            rows += items(settings["grants"]).map(grant)
            rows += others(settings, ["orchestrator", "model", "effort", "contextWindow", "access", "freeAgentMode", "sandbox",
                                      "approvalPolicy", "idleSleep", "helperTemplateId", "orchestration", "grants"], under: "Setting")
        }
        if let setup, setup != .null {
            rows += [listRow("MCP servers", setup["mcps"]), listRow("Skills", setup["skills"]),
                     listRow("Instruction blocks", setup["blocks"]), plugins(setup["plugins"])].compactMap { $0 }
            rows += others(setup, ["version", "mcps", "skills", "blocks", "plugins", "templateId", "updatedAt"], under: "Setup")
        }
        rows.append(.init(label: "Connect to Dispatcher", value: review["connectToDispatcher"].boolValue ? "Yes" : "No"))
        rows += others(review, ["importId", "projectId", "projectPath", "name", "templateId", "templateName", "settings", "setup",
                                "connectToDispatcher", "effects"])
        return .init(id: "agent", title: "New agent", rows: rows, notes: strings(review["effects"]), warnings: warnings)
    }

    private static func idleSleep(_ value: AnnexJSON?) -> Row? {
        if value == .string("never") { return .init(label: "Auto-sleep", value: "Never") }
        if let minutes = value?.int { return .init(label: "Auto-sleep", value: "After \(minutes) minutes idle") }
        return row("Auto-sleep", value)
    }

    private static func orchestration(_ policy: AnnexJSON) -> [Row] {
        [yesNo("Can start helpers", policy["orchestrate"]),
         named("Helper access", policy["access"], accessNames.merging(["same": "Same as this agent", "standard": "Ask first"]) { $1 }),
         named("Helper approvals", policy["control"], ["hands-off": "None", "ask-before-start": "Ask before starting",
                                                       "ask-everything": "Ask before starting and disposing"]),
         row("Max helpers", policy["maxHelpers"]), yesNo("Helpers in other projects", policy["crossProjectHelpers"]),
         yesNo("Auto provider for helpers", policy["autoHelpers"]), yesNo("Dispatcher setting", policy["connectToDispatcher"])]
            .compactMap { $0 }
            + others(policy, ["orchestrate", "access", "control", "maxHelpers", "crossProjectHelpers", "autoHelpers",
                              "connectToDispatcher"], under: "Orchestration")
    }

    private static func grant(_ grant: AnnexJSON) -> Row {
        guard case .object(let fields) = grant else { return .init(label: "Permission", value: text(grant) ?? "Unknown") }
        let target = fields["target"]
        var on = text(target?["kind"]) ?? text(target) ?? "unknown"
        if case .object = target {
            let detail = others(target, ["kind"]).map { "\($0.label) \($0.value)" }
            if !detail.isEmpty { on += " (\(detail.joined(separator: ", ")))" }
        }
        let mode = fields["mode"] == .null ? "Removed" : mode(fields["mode"])
        let rest = others(grant, ["action", "target", "mode"]).map { ", \($0.label) \($0.value)" }.joined()
        return .init(label: "Permission", value: "\(text(fields["action"]) ?? "Unknown") on \(on) → \(mode)\(rest)")
    }

    private static func mode(_ value: AnnexJSON?) -> String {
        switch value?.string {
        case "off": "Off"
        case "ask": "Ask first"
        case "allow": "Allow"
        default: text(value) ?? "Unknown"
        }
    }

    /// The enabled plugins, and what each leaves out.
    private static func plugins(_ value: AnnexJSON?) -> Row? {
        guard value != nil, value != .null else { return nil }
        let enabled = items(value).filter { $0["enabled"] != .bool(false) }.map { plugin in
            var name = text(plugin["id"]) ?? text(plugin) ?? "Plugin"
            let excluded = strings(plugin["excludedConstituents"])
            if !excluded.isEmpty { name += " (without \(excluded.joined(separator: ", ")))" }
            if case .object = plugin { name += others(plugin, ["id", "enabled", "excludedConstituents"]).map { ", \($0.label) \($0.value)" }.joined() }
            return name
        }
        return .init(label: "Plugins", value: enabled.isEmpty ? "None" : enabled.joined(separator: ", "))
    }

    private static func repository(_ review: AnnexJSON) -> Self {
        .init(id: "import", title: "Repository to import", rows: [
            row("Repository", review["url"]), row("Branch", review["branch"]), row("Commit", review["commit"]),
            row("Destination", review["destination"]), row("Parent folder", review["parent"]),
            row("Default branch", review["defaultBranch"]), row("Default branch commit", review["headCommit"])
        ].compactMap { $0 } + others(review, ["url", "branch", "commit", "destination", "parent", "defaultBranch", "headCommit",
                                              "effects", "id", "agentId", "createdAt", "expiresAt", "parentIdentity"]),
              notes: strings(review["effects"]))
    }

    private static func deletions(_ review: AnnexJSON) -> [Self] {
        var sections: [Self] = items(review["items"]).enumerated().map { index, item in
            let target = item["target"], ready = item["status"] == .string("ready"), deletes = item["worktree"] == .string("delete")
            let name = text(target?["name"]) ?? text(item["requestedAgent"]) ?? "Agent"
            guard ready else {
                return .init(id: "delete-\(index)", title: "Won’t delete \(name)",
                             rows: [row("Project", item["requestedProject"]), row("Reason", item["reason"])].compactMap { $0 })
            }
            var warnings: [String] = []
            if item["mode"] == .string("save-patch") { warnings.append("Saves its work as a patch, then deletes the agent and its worktree.") }
            if item["force"].boolValue { warnings.append("Force is on: work that would be lost doesn’t stop this deletion.") }
            let helpers = items(item["helperTargets"]), disposesHelpers = item["helpers"] == .string("dispose")
            // Each agent with whether its own worktree goes: disposing a helper deletes its folder even when the parent's is kept.
            for (subject, losesWorktree) in [target].compactMap({ $0 }).map({ ($0, deletes) }) + helpers.map({ ($0, disposesHelpers) }) {
                let who = text(subject["name"]) ?? text(subject["agentId"]) ?? "Agent", work = subject["work"]
                let files = items(work?["uncommittedFiles"]).count, commits = items(work?["unpushedCommits"]).count
                if let error = text(work?["checkError"]) { warnings.append("Couldn’t check \(who) for unsaved work: \(error)") }
                else if work?["isValid"] == .bool(false) { warnings.append("Couldn’t check \(who) for unsaved work.") }
                if files + commits > 0 {
                    warnings.append("\(who) has \(files) uncommitted \(files == 1 ? "file" : "files") and \(commits) unpushed \(commits == 1 ? "commit" : "commits").")
                }
                if losesWorktree, work?["hasRemote"] == .bool(false), work?["plainFolder"] != .bool(true) {
                    warnings.append("\(who) has no remote, so its commits are only on this computer.")
                }
                if work?["plainFolder"] == .bool(true) { warnings.append("\(who) works in a plain folder, not a git worktree.") }
            }
            let helperList = helpers.map { helper in
                let place = [text(helper["branch"]), text(helper["worktreePath"])].compactMap { $0 }.joined(separator: ", ")
                let who = text(helper["name"]) ?? text(helper["agentId"]) ?? text(helper) ?? "Agent"
                return place.isEmpty ? who : "\(who) (\(place))"
            }
            var rows: [Row] = [
                row("Project", target?["project"] ?? item["requestedProject"]),
                .init(label: "Worktree", value: deletes ? "Delete" : "Keep"),
                row("Folder", target?["worktreePath"]), row("Branch", target?["branch"]),
                .init(label: "Helpers", value: disposesHelpers ? "Delete" : "Keep"),
                helperList.isEmpty ? nil : .init(label: "Its helpers", value: helperList.joined(separator: ", "))
            ].compactMap { $0 }
            let agentFields: Set = ["project", "agentId", "name", "worktreePath", "branch", "work"]
            if let target { rows += others(target, agentFields, under: "Agent") }
            for helper in helpers {
                guard case .object = helper else { continue }
                rows += others(helper, agentFields, under: "Helper \(text(helper["name"]) ?? text(helper["agentId"]) ?? "Agent")")
            }
            rows += others(item, ["index", "requestedProject", "requestedAgent", "status", "reason", "target", "worktree", "helpers",
                                  "force", "helperTargets", "mode"])
            return .init(id: "delete-\(index)", title: "Delete \(name)", rows: rows,
                         notes: deletes || (disposesHelpers && !helpers.isEmpty) ? ["Ignored files and nested repositories aren’t checked, and can be deleted too."] : [], warnings: warnings)
        }
        let rest = others(review, ["items"])
        if !rest.isEmpty { sections.append(.init(id: "delete-other", title: "Delete agents", rows: rest)) }
        return sections
    }

    private static func group(_ review: AnnexJSON) -> Self {
        let excluded = strings(review["excluded"])
        return .init(id: "group", title: "New group project", rows: [
            row("Asked by", review["machineName"]), row("Computer ID", review["machine"]), row("Name", review["name"]),
            row("Covers", review["scopeLabel"]), row("Members", review["membershipLabel"]),
            .init(label: "Left out", value: excluded.isEmpty ? "None" : excluded.joined(separator: ", "))
        ].compactMap { $0 } + others(review, Set(["machineName", "name", "scopeLabel", "membershipLabel", "excluded"]).union(["machine"])))
    }

    private static func browser(_ review: AnnexJSON) -> Self {
        .init(id: "browser", title: "Code to run in the page",
              rows: [row("Page", review["url"]), row("Browser", review["widgetId"])].compactMap { $0 }
                  + others(review, ["url", "widgetId", "expression", "agentId", "webContentsId", "uniqueContextId"]),
              warnings: ["This code can read cookies and saved data on the page and make network requests. Only allow it if you trust the agent and all of the code."],
              code: text(review["expression"]))
    }

    private static func permission(_ review: AnnexJSON) -> Self {
        .init(id: "permission", title: "Permission change", rows: [
            .init(label: "Permission", value: text(review["actionLabel"]) ?? text(review["action"]) ?? "Unknown"),
            .init(label: "On", value: text(review["targetLabel"]) ?? text(review["target"]) ?? "Unknown"),
            .init(label: "Change", value: "\(mode(review["beforeMode"])) → \(mode(review["afterMode"]))")
        ] + others(review, ["action", "actionLabel", "target", "targetLabel", "beforeMode", "afterMode", "direction",
                            "widerAskLabel", "triggeredByRemote"]),
              notes: text(review["widerAskLabel"]).map { ["Still asks first through \($0)."] } ?? [],
              warnings: review["triggeredByRemote"].boolValue ? ["Asked for during a turn started from another computer."] : [])
    }

    private static func file(_ review: AnnexJSON) -> Self {
        let file = review["file"], sender = review["sender"]
        var rows: [Row] = [
            row("File", file?["name"]),
            file?["size"]?.int.map { .init(label: "Size", value: ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file)) }
                ?? row("Size", file?["size"]),
            row("Type", file?["reportedType"]), row("Sent by", sender?["name"]),
            named("Sender is", sender?["actor"], ["human": "A person", "agent": "An agent", "dispatcher": "The Dispatcher"]),
            row("From", review["machineName"]), row("Computer ID", review["machine"]), expiry(review["offerExpiresAt"])
        ].compactMap { $0 }
        if let file { rows += others(file, ["name", "size", "reportedType"], under: "File") }
        if let sender { rows += others(sender, ["name", "actor"], under: "Sender") }
        rows += others(review, Set(["offerId", "machineName", "sender", "file", "offerExpiresAt"]).union(["machine"]))
        return .init(id: "file", title: "File offer", rows: rows)
    }

    private static func expiry(_ value: AnnexJSON?) -> Row? {
        guard let raw = value?.string, let date = try? Date(raw, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: raw.contains("."))) else {
            return row("Expires", value)
        }
        return .init(label: "Expires", value: date.formatted(date: .abbreviated, time: .shortened))
    }

    /// A connection change whose arguments read cleanly, in words. Anything else leaves them shown as sent.
    private static func connection(_ request: CompanionGrantRequest) -> Self? {
        guard let tool = request.toolName, CompanionGrantReview.connectionView(for: request)?.canonical != nil,
              let raw = request.rawArguments, let args = try? JSONDecoder().decode(AnnexJSON.self, from: Data(raw.utf8)) else { return nil }
        let action = ["connect_agents": "Connect agents", "disconnect_agents": "Disconnect agents",
                      "set_connection_tools": "Change what a connection allows"][tool] ?? shown(tool)
        let rows: [Row] = [
            .init(label: "Action", value: action), row("From", args["from"]), row("To", args["to"]),
            yesNo("Two-way", args["twoWay"] ?? args["two_way"]), listRow("Allow", args["allow"]), listRow("Allow back", args["allow_back"])
        ].compactMap { $0 }
        return .init(id: "connection", title: "Connection",
                     rows: rows + others(args, ["from", "to", "twoWay", "two_way", "allow", "allow_back"]))
    }
}
