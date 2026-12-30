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

/// A structured review in plain words: labelled values, notes, and code shown whole.
struct CompanionGrantReviewSection: Identifiable, Equatable {
    struct Row: Equatable { let label: String, value: String }
    let id: String
    let title: String
    var rows: [Row] = []
    var notes: [String] = []
    var warnings: [String] = []
    var code: String?

    /// Every review the request carries, then the exact content the digest covers, so nothing is approved unseen.
    static func sections(for request: CompanionGrantRequest) -> [Self] {
        var sections: [Self] = []
        var reviewed: [String: AnnexJSON] = [:]
        func add(_ key: String, _ value: AnnexJSON?, _ build: (AnnexJSON) -> [Self]) {
            guard let value = CompanionGrantReview.present(value) else { return }
            reviewed[key] = value
            sections += build(value)
        }
        add("agentReview", request.agentReview) { [agent($0)] }
        add("importReview", request.importReview) { [repository($0)] }
        add("deleteReview", request.deleteReview, deletions)
        add("remoteCreateReview", request.remoteCreateReview) { [group($0)] }
        add("browserEvaluateReview", request.browserEvaluateReview) { [browser($0)] }
        add("grantChangeReview", request.grantChangeReview) { [permission($0)] }
        add("fileOfferReview", request.fileOfferReview) { [file($0)] }
        if !reviewed.isEmpty {
            sections.append(.init(id: "complete", title: "Complete review", code: shown(CompanionCanonicalJSON.readable(.object(reviewed)))))
        }
        return sections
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
    private static func strings(_ value: AnnexJSON?) -> [String] { value.arrayValue.compactMap(text) }

    private static func agent(_ review: AnnexJSON) -> Self {
        let settings = review["settings"]
        return .init(id: "agent", title: "New agent", rows: [
            row("Name", review["name"]),
            .init(label: "Template", value: text(review["templateName"]) ?? text(review["templateId"]) ?? "From scratch"),
            row("Project", review["projectPath"]),
            row("CLI", settings?["orchestrator"]), row("Model", settings?["model"]), row("Effort", settings?["effort"]),
            row("Access", settings?["access"]),
            .init(label: "Connect to Dispatcher", value: review["connectToDispatcher"].boolValue ? "Yes" : "No")
        ].compactMap { $0 }, notes: strings(review["effects"]))
    }

    private static func repository(_ review: AnnexJSON) -> Self {
        .init(id: "import", title: "Repository to import", rows: [
            row("Repository", review["url"]), row("Branch", review["branch"]), row("Commit", review["commit"]),
            row("Destination", review["destination"]), row("Parent folder", review["parent"]),
            row("Default branch", review["defaultBranch"]), row("Default branch commit", review["headCommit"])
        ].compactMap { $0 }, notes: strings(review["effects"]))
    }

    private static func deletions(_ review: AnnexJSON) -> [Self] {
        review["items"].arrayValue.enumerated().map { index, item in
            let target = item["target"], ready = item["status"] == .string("ready"), deletes = item["worktree"] == .string("delete")
            let name = text(target?["name"]) ?? text(item["requestedAgent"]) ?? "Agent"
            guard ready else {
                return .init(id: "delete-\(index)", title: "Won’t delete \(name)",
                             rows: [row("Project", item["requestedProject"]), row("Reason", item["reason"])].compactMap { $0 })
            }
            var warnings: [String] = []
            if item["mode"] == .string("save-patch") { warnings.append("Saves its work as a patch, then deletes the agent and its worktree.") }
            if item["force"].boolValue { warnings.append("Force is on: work that would be lost doesn’t stop this deletion.") }
            let helpers = item["helperTargets"].arrayValue
            for subject in [target].compactMap({ $0 }) + helpers {
                let who = text(subject["name"]) ?? text(subject["agentId"]) ?? "Agent", work = subject["work"]
                let files = work?["uncommittedFiles"].arrayValue.count ?? 0, commits = work?["unpushedCommits"].arrayValue.count ?? 0
                if let error = text(work?["checkError"]) { warnings.append("Couldn’t check \(who) for unsaved work: \(error)") }
                if files + commits > 0 {
                    warnings.append("\(who) has \(files) uncommitted \(files == 1 ? "file" : "files") and \(commits) unpushed \(commits == 1 ? "commit" : "commits").")
                }
            }
            return .init(id: "delete-\(index)", title: "Delete \(name)", rows: [
                row("Project", target?["project"] ?? item["requestedProject"]),
                .init(label: "Worktree", value: deletes ? "Delete" : "Keep"),
                row("Folder", target?["worktreePath"]), row("Branch", target?["branch"]),
                .init(label: "Helpers", value: item["helpers"] == .string("dispose") ? "Delete" : "Keep"),
                helpers.isEmpty ? nil : .init(label: "Its helpers", value: helpers.compactMap { text($0["name"]) ?? text($0["agentId"]) }.joined(separator: ", "))
            ].compactMap { $0 }, notes: deletes ? ["Ignored files and nested repositories aren’t checked, and can be deleted too."] : [], warnings: warnings)
        }
    }

    private static func group(_ review: AnnexJSON) -> Self {
        let excluded = strings(review["excluded"])
        return .init(id: "group", title: "New group project", rows: [
            row("Asked by", review["machineName"]), row("Name", review["name"]), row("Covers", review["scopeLabel"]),
            row("Members", review["membershipLabel"]), .init(label: "Left out", value: excluded.isEmpty ? "None" : excluded.joined(separator: ", "))
        ].compactMap { $0 })
    }

    private static func browser(_ review: AnnexJSON) -> Self {
        .init(id: "browser", title: "Code to run in the page", rows: [row("Page", review["url"]), row("Browser", review["widgetId"])].compactMap { $0 },
              warnings: ["This code can read cookies and saved data on the page and make network requests. Only allow it if you trust the agent and all of the code."],
              code: review["expression"]?.string.map(shown))
    }

    private static func permission(_ review: AnnexJSON) -> Self {
        func mode(_ value: AnnexJSON?) -> String {
            switch value?.string {
            case "off": "Off"
            case "ask": "Ask first"
            case "allow": "Allow"
            default: text(value) ?? "Unknown"
            }
        }
        return .init(id: "permission", title: "Permission change", rows: [
            .init(label: "Permission", value: text(review["actionLabel"]) ?? text(review["action"]) ?? "Unknown"),
            .init(label: "On", value: text(review["targetLabel"]) ?? text(review["target"]) ?? "Unknown"),
            .init(label: "Change", value: "\(mode(review["beforeMode"])) → \(mode(review["afterMode"]))")
        ], notes: text(review["widerAskLabel"]).map { ["Still asks first through \($0)."] } ?? [],
           warnings: review["triggeredByRemote"].boolValue ? ["Asked for during a turn started from another computer."] : [])
    }

    private static func file(_ review: AnnexJSON) -> Self {
        let file = review["file"], sender = review["sender"]
        let who = sender?["actor"] == .string("human") ? nil : text(sender?["name"])
        return .init(id: "file", title: "File offer", rows: [
            row("File", file?["name"]),
            file?["size"]?.int.map { .init(label: "Size", value: ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file)) },
            row("Type", file?["reportedType"]), who.map { .init(label: "Sent by", value: $0) }, row("From", review["machineName"])
        ].compactMap { $0 })
    }
}
