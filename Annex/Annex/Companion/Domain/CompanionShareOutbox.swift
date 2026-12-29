import Foundation
#if !SHARE_EXTENSION
import ClubhouseTransport
#endif

/// Only routing and display values cross the App Group boundary. No endpoints, transport or credentials.
nonisolated struct CompanionShareTarget: Identifiable, Codable, Equatable, Sendable {
    struct Route: Codable, Hashable, Sendable {
        let hostID: String
        let dispatcherAgentID: String
        /// The existing opaque, local content-permission scope changes on re-pair.
        var permissionScope: String?
    }
    let id: Route
    let computer: String
    let dispatcher: String
    var online: Bool
}

nonisolated struct CompanionShareDirectory: Codable, Equatable, Sendable {
    var targets: [CompanionShareTarget] = []
    var lastUsed: CompanionShareTarget.Route?
    var preferredHostID: String?

    var selection: CompanionShareTarget? {
        targets.first { $0.id == lastUsed }
            ?? targets.first { $0.online && $0.id.hostID == preferredHostID }
            ?? targets.first { $0.online }
            ?? targets.first { $0.id.hostID == preferredHostID }
            ?? targets.first
    }

    /// Restoration can report an empty or partial catalog. Retain known destinations offline until a
    /// complete desktop report replaces them, or a confirmed unpair removes them.
    mutating func publish(_ current: [CompanionShareTarget], paired: Set<String>, resolved: Set<String>, preferred: String?) {
        let listed = Set(current.map(\.id.hostID))
        let retained = targets.filter {
            paired.contains($0.id.hostID) && !resolved.contains($0.id.hostID) && !listed.contains($0.id.hostID)
        }.map { target in
            var copy = target
            copy.online = false
            return copy
        }
        targets = current.filter { paired.contains($0.id.hostID) } + retained
        if !targets.contains(where: { $0.id == lastUsed }) { lastUsed = nil }
        preferredHostID = preferred
    }
}

nonisolated struct CompanionShareAttachment: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let filename: String
    let mimeType: String
    let bytes: Int

    init(filename: String, mimeType: String, bytes: Int) throws {
        guard bytes >= 0 else { throw CompanionShareIssue.invalidFile }
        guard bytes <= AnnexAttachmentFilename.maximumBytes else { throw CompanionShareIssue.tooLarge }
        self.id = UUID()
        self.filename = AnnexAttachmentFilename.sanitized(filename)
        let normalized = mimeType.lowercased()
        let parts = normalized.split(separator: "/", omittingEmptySubsequences: false)
        self.mimeType = parts.count == 2 && normalized.utf8.count <= 128 && parts.allSatisfy {
            !$0.isEmpty && $0.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || ".+-_".utf8.contains($0) }
        } ? normalized : "application/octet-stream"
        self.bytes = bytes
    }

    var isRaster: Bool {
        bytes > 0 && ["image/png", "image/jpeg", "image/gif", "image/webp"].contains(mimeType)
    }
}

nonisolated struct CompanionShareDraft: Sendable {
    /// The extension owns these private temporary copies until enqueue returns.
    struct File: Sendable, Identifiable {
        let attachment: CompanionShareAttachment
        let source: URL
        var id: UUID { attachment.id }
    }
    static let maximumCount = 10
    // Leaves room for command keys and even worst-case JSON escaping under the 1 MiB wire cap.
    static let maximumTextBytes = 128 * 1024
    var text = ""
    var files: [File] = []

    func message(note: String) throws -> String {
        guard files.count <= Self.maximumCount else { throw CompanionShareIssue.tooMany }
        guard Set(files.map(\.id)).count == files.count else { throw CompanionShareIssue.invalidFile }
        let value = [note, text].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
        guard !value.isEmpty || !files.isEmpty else { throw CompanionShareIssue.empty }
        guard value.utf8.count <= Self.maximumTextBytes else { throw CompanionShareIssue.textTooLong }
        guard !value.localizedCaseInsensitiveContains("clubhousego://pair"),
              !value.utf8.contains(0) else { throw CompanionShareIssue.privateLink }
        return value
    }
}

nonisolated enum CompanionShareIssue: String, Codable, Error, LocalizedError, Sendable {
    case tooMany, tooLarge, invalidFile, textTooLong, empty, privateLink, storage, destination
    case unsupported, refused, sleeping, unknown, unavailable, notChat

    var errorDescription: String? {
        switch self {
        case .tooMany: "Share up to 10 items at a time."
        case .tooLarge: "Choose a file no larger than 20 MB."
        case .invalidFile: "This file couldn’t be read. Choose a downloaded file and try again."
        case .textTooLong: "Shorten the shared text and note to 128 KB or less."
        case .empty: "Choose some text, a link or a file to share."
        case .privateLink: "Remove private pairing links or unsupported characters before sharing."
        case .storage: "Couldn’t access local shares. Check available storage and reopen Clubhouse Go."
        case .destination: "This Dispatcher is unavailable. Check the pairing in Clubhouse Go."
        case .unsupported: "This computer can’t accept these attachments. Update Clubhouse and retry."
        case .refused: "The computer declined this share. Check Dispatcher Chat before retrying."
        case .sleeping, .notChat: "Dispatcher didn’t wake. Open its chat and retry."
        case .unknown: "Delivery is unconfirmed. Check Dispatcher Chat before removing this share."
        case .unavailable: "Queued locally — will send when connected"
        }
    }
}

nonisolated enum CompanionShareState: Codable, Equatable, Sendable {
    case queued
    case sending
    case failed(CompanionShareIssue)
}

nonisolated struct CompanionShareItem: Codable, Equatable, Identifiable, Sendable {
    /// Stable local identity and original wire commandId, including for existing version 1 records.
    let idempotencyKey: UUID
    var id: UUID { idempotencyKey }
    /// Only a verified rejection permits a new command. All uncertain retries use the original attempt.
    var retryCommandID: UUID?
    var commandID: UUID { retryCommandID ?? idempotencyKey }
    let target: CompanionShareTarget
    let createdAt: Date
    let summary: String
    let attachments: [CompanionShareAttachment]
    var state: CompanionShareState = .queued
    /// Persist the desktop's Retry-After across notifications, app restarts and competing windows.
    var retryAfter: Date?

    /// Durable write-ahead record. Changing the session or re-uploading after a lost reply would
    /// change the desktop's idempotency fingerprint, even with the same commandId.
    struct Attempt: Codable, Equatable, Sendable {
        let epoch: String
        let sessionID: String
        let attachmentIDs: [String]
        let startedAt: Date
        let expiresAt: Date
    }
    var attempt: Attempt?
    var requiresRemovalConfirmation: Bool { attempt != nil }
}

nonisolated struct CompanionShareIndex: Codable, Equatable, Sendable {
    var version = 1
    var directory = CompanionShareDirectory()
    var items: [CompanionShareItem] = []

    /// FIFO per destination. An offline Mac must never divert or stall a different computer's chat.
    mutating func claim(online: Set<CompanionShareTarget.Route>, excluding: Set<UUID>, now: Date)
        -> (item: CompanionShareItem?, retryAfter: Date?) {
        var seen = Set<CompanionShareTarget.Route>()
        var earliest: Date?
        for position in items.indices {
            let item = items[position]
            guard seen.insert(item.target.id).inserted, online.contains(item.target.id), item.state == .queued else { continue }
            if let deadline = item.retryAfter, deadline > now {
                earliest = min(earliest ?? deadline, deadline)
                continue
            }
            guard !excluding.contains(item.id) else { continue }
            items[position].state = .sending
            items[position].retryAfter = nil
            return (items[position], nil)
        }
        return (nil, earliest)
    }
}

/// Linear-time HTML snippet-to-plain-text extractor for Share Extension intake.
/// Never loads a web view, scripts, stylesheets, comments or remote images.
nonisolated enum CompanionShareHTMLSnippet {
    /// WHATWG HTML5 §13.2.5.6 & §13.2.5.15–31 script data state machine.
    private enum ScriptState {
        case data
        case escaped
        case escapedDash
        case escapedDashDash
        case doubleEscaped
        case doubleEscapedDash
        case doubleEscapedDashDash
    }
    private enum AttrState { case beforeName, name, afterName, beforeValue, unquotedValue, quoted(Unicode.Scalar) }

    static func plainText(from html: String) -> String {
        let scalars = html.unicodeScalars
        let end = scalars.endIndex
        var out = String.UnicodeScalarView()
        out.reserveCapacity(scalars.count)
        var i = scalars.startIndex
        var inHead = false
        var rawTextTag: String?
        var scriptState: ScriptState = .data

        func matchASCII(_ token: StaticString, at start: String.UnicodeScalarView.Index) -> String.UnicodeScalarView.Index? {
            token.withUTF8Buffer { bytes in
                var cursor = start
                for byte in bytes {
                    guard cursor < end, scalars[cursor].value == UInt32(byte) else { return nil }
                    scalars.formIndex(after: &cursor)
                }
                return cursor
            }
        }

        func isASCIIWhitespace(_ scalar: Unicode.Scalar) -> Bool {
            scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r" || scalar.value == 0x0C
        }

        /// Matches `<script` or `</script` followed by a single HTML5 delimiter (ASCII whitespace, `/`, or `>`)
        /// and consumes ONLY through that delimiter byte (WHATWG §13.2.5.26 / §13.2.5.31).
        func matchScriptDelimiterTag(closing: Bool, at start: String.UnicodeScalarView.Index) -> String.UnicodeScalarView.Index? {
            var cursor = start
            guard cursor < end, scalars[cursor] == "<" else { return nil }
            scalars.formIndex(after: &cursor)
            if closing {
                guard cursor < end, scalars[cursor] == "/" else { return nil }
                scalars.formIndex(after: &cursor)
            }
            for byte in "script".utf8 {
                guard cursor < end else { return nil }
                let value = scalars[cursor].value
                let lower = (value >= 65 && value <= 90) ? value + 32 : value
                guard lower == UInt32(byte) else { return nil }
                scalars.formIndex(after: &cursor)
            }
            guard cursor < end else { return nil }
            let delimiter = scalars[cursor]
            guard delimiter == ">" || delimiter == "/" || isASCIIWhitespace(delimiter) else { return nil }
            scalars.formIndex(after: &cursor)
            return cursor
        }

        func matchRawCloseTag(_ tag: String, at start: String.UnicodeScalarView.Index) -> String.UnicodeScalarView.Index? {
            var cursor = start
            guard cursor < end, scalars[cursor] == "<" else { return nil }
            scalars.formIndex(after: &cursor)
            guard cursor < end, scalars[cursor] == "/" else { return nil }
            scalars.formIndex(after: &cursor)
            for byte in tag.utf8 {
                guard cursor < end else { return nil }
                let value = scalars[cursor].value
                let lower = (value >= 65 && value <= 90) ? value + 32 : value
                guard lower == UInt32(byte) else { return nil }
                scalars.formIndex(after: &cursor)
            }
            guard cursor < end else { return nil }
            let boundary = scalars[cursor]
            guard boundary == ">" || boundary == "/" || isASCIIWhitespace(boundary) else { return nil }
            while cursor < end, scalars[cursor] != ">" {
                scalars.formIndex(after: &cursor)
            }
            if cursor < end { scalars.formIndex(after: &cursor) }
            return cursor
        }

        while i < end {
            if let rawTag = rawTextTag {
                if rawTag == "script" {
                    let current = scalars[i]
                    switch scriptState {
                    case .data:
                        if current == "<" {
                            // §13.2.5.18–19: `<!--` enters scriptDataEscapedDashDash so `<!-->` and `<!--->` close back to .data.
                            if let afterOpen = matchASCII("<!--", at: i) {
                                scriptState = .escapedDashDash
                                i = afterOpen
                                continue
                            }
                            if let afterClose = matchRawCloseTag("script", at: i) {
                                rawTextTag = nil
                                scriptState = .data
                                i = afterClose
                                continue
                            }
                        }
                        scalars.formIndex(after: &i)
                    case .escaped:
                        if current == "-" {
                            scriptState = .escapedDash
                            scalars.formIndex(after: &i)
                        } else if current == "<" {
                            if let afterClose = matchRawCloseTag("script", at: i) {
                                rawTextTag = nil
                                scriptState = .data
                                i = afterClose
                            } else if let afterDoubleOpen = matchScriptDelimiterTag(closing: false, at: i) {
                                scriptState = .doubleEscaped
                                i = afterDoubleOpen
                            } else {
                                scalars.formIndex(after: &i)
                            }
                        } else {
                            scalars.formIndex(after: &i)
                        }
                    case .escapedDash:
                        if current == "-" {
                            scriptState = .escapedDashDash
                            scalars.formIndex(after: &i)
                        } else if current == "<" {
                            scriptState = .escaped
                        } else {
                            scriptState = .escaped
                            scalars.formIndex(after: &i)
                        }
                    case .escapedDashDash:
                        if current == "-" {
                            scalars.formIndex(after: &i)
                        } else if current == ">" {
                            scriptState = .data
                            scalars.formIndex(after: &i)
                        } else if current == "<" {
                            scriptState = .escaped
                        } else {
                            scriptState = .escaped
                            scalars.formIndex(after: &i)
                        }
                    case .doubleEscaped:
                        if current == "-" {
                            scriptState = .doubleEscapedDash
                            scalars.formIndex(after: &i)
                        } else if current == "<" {
                            if let afterDoubleClose = matchScriptDelimiterTag(closing: true, at: i) {
                                scriptState = .escaped
                                i = afterDoubleClose
                            } else {
                                scalars.formIndex(after: &i)
                            }
                        } else {
                            scalars.formIndex(after: &i)
                        }
                    case .doubleEscapedDash:
                        if current == "-" {
                            scriptState = .doubleEscapedDashDash
                            scalars.formIndex(after: &i)
                        } else if current == "<" {
                            scriptState = .doubleEscaped
                        } else {
                            scriptState = .doubleEscaped
                            scalars.formIndex(after: &i)
                        }
                    case .doubleEscapedDashDash:
                        if current == "-" {
                            scalars.formIndex(after: &i)
                        } else if current == ">" {
                            scriptState = .data
                            scalars.formIndex(after: &i)
                        } else if current == "<" {
                            scriptState = .doubleEscaped
                        } else {
                            scriptState = .doubleEscaped
                            scalars.formIndex(after: &i)
                        }
                    }
                    continue
                }
                if scalars[i] == "<", let afterClose = matchRawCloseTag(rawTag, at: i) {
                    rawTextTag = nil
                    i = afterClose
                } else {
                    scalars.formIndex(after: &i)
                }
                continue
            }

            let scalar = scalars[i]
            if scalar == "<" {
                // Strip HTML comments (including embedded '>' and unclosed comments) outside raw-text elements.
                if let afterOpen = matchASCII("<!--", at: i) {
                    i = afterOpen
                    if i < end, scalars[i] == ">" {
                        scalars.formIndex(after: &i)
                        continue
                    }
                    if let afterAbrupt = matchASCII("->", at: i) {
                        i = afterAbrupt
                        continue
                    }
                    while i < end {
                        if let afterClose = matchASCII("-->", at: i) ?? matchASCII("--!>", at: i) {
                            i = afterClose
                            break
                        }
                        scalars.formIndex(after: &i)
                    }
                    continue
                }
                // Parse a tag linearly, entering quoted-value mode only at the start of an attribute value
                // (after '=' + optional whitespace) so apostrophes inside unquoted values never open a quote.
                scalars.formIndex(after: &i)
                let tagStart = i
                var nameEnd = tagStart
                while nameEnd < end, !isASCIIWhitespace(scalars[nameEnd]),
                      scalars[nameEnd] != ">", scalars[nameEnd] != "<" {
                    scalars.formIndex(after: &nameEnd)
                }
                i = nameEnd
                var attrState: AttrState = .beforeName
                var closed = false
                while i < end {
                    let current = scalars[i]
                    switch attrState {
                    case .quoted(let activeQuote):
                        if current == activeQuote { attrState = .beforeName }
                    case .beforeValue:
                        if isASCIIWhitespace(current) {
                            break
                        } else if current == "\"" || current == "'" {
                            attrState = .quoted(current)
                        } else if current == ">" {
                            closed = true
                        } else if current == "<" {
                            break
                        } else {
                            attrState = .unquotedValue
                        }
                        if closed || current == "<" { break }
                    case .unquotedValue:
                        if isASCIIWhitespace(current) {
                            attrState = .beforeName
                        } else if current == ">" {
                            closed = true
                        }
                    case .beforeName:
                        if current == ">" {
                            closed = true
                        } else if !isASCIIWhitespace(current) && current != "/" && current != "<" {
                            attrState = .name
                        }
                    case .name:
                        if current == "=" {
                            attrState = .beforeValue
                        } else if isASCIIWhitespace(current) {
                            attrState = .afterName
                        } else if current == ">" {
                            closed = true
                        }
                    case .afterName:
                        if current == "=" {
                            attrState = .beforeValue
                        } else if current == ">" {
                            closed = true
                        } else if !isASCIIWhitespace(current) && current != "<" {
                            attrState = .name
                        }
                    }
                    if closed { break }
                    if case .quoted = attrState {
                        scalars.formIndex(after: &i)
                        continue
                    }
                    if current == "<" { break }
                    scalars.formIndex(after: &i)
                }
                guard closed else { continue }
                scalars.formIndex(after: &i)
                let name = String(scalars[tagStart..<nameEnd]).lowercased()
                if name == "script" || name == "style" {
                    rawTextTag = name
                    scriptState = .data
                } else if name == "head" {
                    inHead = true
                } else if name == "/head" {
                    inHead = false
                } else if !inHead && (name == "br" || name == "br/" || name == "/p" || name == "/div" || name == "/li") {
                    out.append("\n")
                }
            } else if !inHead {
                if scalar == "&" {
                    if let next = matchASCII("&nbsp;", at: i) { out.append(" "); i = next }
                    else if let next = matchASCII("&quot;", at: i) { out.append("\""); i = next }
                    else if let next = matchASCII("&apos;", at: i) ?? matchASCII("&#39;", at: i) { out.append("'"); i = next }
                    else if let next = matchASCII("&lt;", at: i) { out.append("<"); i = next }
                    else if let next = matchASCII("&gt;", at: i) { out.append(">"); i = next }
                    else if let next = matchASCII("&amp;", at: i) { out.append("&"); i = next }
                    else { out.append(scalar); scalars.formIndex(after: &i) }
                } else {
                    out.append(scalar)
                    scalars.formIndex(after: &i)
                }
            } else {
                scalars.formIndex(after: &i)
            }
        }
        return String(out)
    }
}

#if !SHARE_EXTENSION
/// Small, equality-checked projection so unrelated catalog/status churn cannot trigger more drains.
struct CompanionShareCatalog: Equatable, Sendable {
    var targets: [CompanionShareTarget] = []
    var resolved = Set<String>()
    var ready = Set<CompanionShareTarget.Route>()
    var sleeping = Set<CompanionShareTarget.Route>()

    init(hosts: [CompanionHost] = []) {
        for host in hosts {
            let online = host.connection.canOperate && !host.catalogRefreshFailed
            if online, host.hasLoadedCatalog, host.dispatcher?.isLoading != true { resolved.insert(host.id) }
            guard let agent = host.dispatcherAgent, agent.id.hostID == host.id,
                  !agent.id.agentID.isEmpty, host.isDispatcher(agent.id) else { continue }
            let route = CompanionShareTarget.Route(hostID: host.id, dispatcherAgentID: agent.id.agentID,
                                                   permissionScope: host.contentPermissionScope)
            targets.append(.init(id: route, computer: host.name, dispatcher: host.dispatcherDisplayName, online: online))
            // A busy chat without steer or queue cannot accept a send yet. Its transition to
            // ready should wake the drain without requiring a manual retry or another reconnect.
            let busy = agent.status == .working && agent.capabilities.intersection([.steer, .queue]).isEmpty
            if online, host.canControl, host.dispatcher?.voiceCallActive != true, agent.status != .starting, !busy {
                ready.insert(route)
                if agent.status == .sleeping || agent.status == .stopped { sleeping.insert(route) }
            }
        }
    }
}
#endif
