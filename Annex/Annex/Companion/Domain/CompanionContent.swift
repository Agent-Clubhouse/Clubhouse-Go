import Foundation

/// Values name content on the paired desktop. They are never URLs to load on iOS.
nonisolated enum CompanionContentReference: Hashable, Sendable, Identifiable {
    case image(String)
    case file(String)
    /// A Markdown href, resolved only after a tap; code-span paths stay literal.
    case link(String)
    /// An image this phone sent, shown from its own copy (`CompanionMessageImage.id`).
    case localImage(String)
    var id: String { switch self { case .image(let v): "image:" + v; case .file(let v): "file:" + v; case .link(let v): "link:" + v; case .localImage(let v): "local-image:" + v } }
    var label: String { switch self { case .image, .localImage: "View image"; case .file(let p), .link(let p): p } }

    /// Display-only parts. The original label and byte-exact ID still identify what to open.
    var displayPath: (title: String, directory: String?) {
        let rawPath: String
        var decodeEscapes: Bool
        switch self {
        case .image, .localImage: return (label, nil)
        case .file(let path): rawPath = path; decodeEscapes = false
        case .link(let path): rawPath = path; decodeEscapes = true
        }

        var path = rawPath[...]
        if path.prefix(7).lowercased() == "file://" {
            path = path.dropFirst(7)
            if path.prefix(10).lowercased() == "localhost/" || path.lowercased() == "localhost" {
                path = path.dropFirst(9)
            }
            decodeEscapes = true
        }
        if decodeEscapes, let decoded = path.removingPercentEncoding { path = decoded[...] }

        let isFolder = path.last == "/" || path.last == "\\"
        let parts = path.split { $0 == "/" || $0 == "\\" }
        guard let name = parts.last else { return (isFolder ? "/" : "File", nil) }
        var parents = parts.dropLast()
        if path.hasPrefix("/Users/"), parents.count >= 2 {
            parents = parents.dropFirst(2)
        } else if parents.first == "." {
            parents = parents.dropFirst()
        }
        let tail = parents.suffix(2).joined(separator: "/")
        let directory = parents.count > 2 ? "…/" + tail : tail
        return (String(name) + (isFolder ? "/" : ""), directory.isEmpty ? nil : directory)
    }

    static func validMediaReference(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 2 && parts[0].count == 64 && parts[0].allSatisfy { $0.isASCII && ($0.isNumber || ("a"..."f").contains(String($0))) }
            && ["png", "jpg", "gif", "webp", "svg"].contains(String(parts[1]))
    }
    private static let filePattern = try? NSRegularExpression(pattern: #"`([^`\n]{1,1024})`|\]\(([^)\n]{1,1024})\)|([^\s\"'`<>()\[\]{}|,;]+)"#)
    private static let locationPattern = try? NSRegularExpression(pattern: #"^(.+?)(?::[0-9]{1,7}(?:(?::|-)[0-9]{1,7})?|#L[0-9]{1,7}(?:-L?[0-9]{1,7})?)$"#)
    /// Precompiled constant patterns for lexical file-path screening (#1223); avoids per-token `.regularExpression` compilation.
    private static let versionPattern = try? NSRegularExpression(pattern: #"^[vV]?\d+(\.\d+)+([-+][0-9A-Za-z.-]+)?$"#)
    private static let fileNamePattern = try? NSRegularExpression(pattern: #"^[A-Za-z_][\w.-]*[^\/.]\.[A-Za-z][A-Za-z0-9]{1,9}\z"#)
    private static let extensionPattern = try? NSRegularExpression(pattern: #"[^\\/]\.[A-Za-z][A-Za-z0-9]{0,9}$"#)
    private static let leadingDigitsPattern = try? NSRegularExpression(pattern: #"^\d+[\\/]\d+"#)
    private static let referenceCache = CompanionContentReferenceCache()

    private static func matches(_ regex: NSRegularExpression?, in value: String) -> Bool {
        guard let regex else { return false }
        let ns = value as NSString
        return regex.firstMatch(in: value, range: NSRange(location: 0, length: ns.length)) != nil
    }
    /// Bounded path candidates in prose, code spans and Markdown links. The desktop must confirm
    /// metadata before a candidate becomes a chip; preview bytes still require an explicit tap.
    static func files(in text: String) -> [Self] {
        let limit = 64 * 1024
        let sample = text.utf8.count <= limit ? text : String(text.prefix(limit))
        // The byte scan only rules out impossible candidates. Check the likely
        // marker first. If it belongs to a larger grapheme, keep the original
        // whole-message check for another marker, even beyond the scan limit.
        guard let marker = likelyFileMarker(in: sample),
              sample.contains(marker) || hasFileMarker(text),
              let regex = filePattern else { return [] }
        let bounded = sample as NSString
        struct Candidate: Hashable {
            let syntax: Int
            let bytes: [UInt8]
        }
        var seen = Set<String>()
        var checked = Set<Candidate>()
        var result: [Self] = []
        // Count filtered tokens too. Stop at the existing limit so long outputs
        // don't allocate thousands of unused match objects.
        var remaining = 4096
        regex.enumerateMatches(in: sample, range: NSRange(location: 0, length: bounded.length)) { match, _, stop in
            guard let match else { return }
            remaining -= 1
            if remaining == 0 { stop.pointee = true }
            let isLink = match.range(at: 2).location != NSNotFound
            let index = isLink ? 2 : (match.range(at: 1).location != NSNotFound ? 1 : 3)
            // A path always has a separator or an extension, so most words need no String or path checks.
            guard isLink || hasPathCharacter(bounded, in: match.range(at: index)) else { return }
            var value = bounded.substring(with: match.range(at: index))
            if index == 3 {
                var token = value[...]
                while token.first == "*" { token.removeFirst() }
                while let last = token.last, ".,:;!?*".contains(last) { token.removeLast() }
                value = String(token)
            }
            // Logs often repeat a path; the same text in the same syntax always gets the same answer. Bytes, because
            // String treats two spellings of an accented letter as equal and the file name pattern doesn't.
            guard checked.insert(.init(syntax: index, bytes: Array(value.utf8))).inserted else { return }
            let reference: Self
            if isLink {
                guard !linkPaths(value).isEmpty else { return }
                reference = .link(value)
            } else {
                let path = Self.pathWithoutLocation(value)
                guard isValidFilePath(path), isInsideAgentFolders(path) || isAbsolute(path) || isHomeRelative(path),
                      Self.looksLikePath(path, explicit: index == 1) else { return }
                reference = .file(Self.file(value).markdownLineTarget == nil ? path : value)
            }
            guard seen.insert(reference.id).inserted else { return }
            result.append(reference)
        }
        return result
    }

    private static func hasFileMarker(_ text: String) -> Bool {
        text.contains(".") || text.contains("/") || text.contains("\\") || text.contains("`") || text.contains("](")
    }

    /// File paths need a separator or a dot followed by an ASCII letter.
    /// Markdown links can also point to files without an extension.
    private static func likelyFileMarker(in text: String) -> String? {
        var previous: UInt8 = 0
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "/"): return "/"
            case UInt8(ascii: "\\"): return "\\"
            case UInt8(ascii: "(") where previous == UInt8(ascii: "]"): return "]("
            case 65...90, 97...122:
                if previous == UInt8(ascii: ".") { return "." }
            default: break
            }
            previous = byte
        }
        return nil
    }

    private static func hasPathCharacter(_ text: NSString, in range: NSRange) -> Bool {
        (range.location..<NSMaxRange(range)).contains {
            switch text.character(at: $0) { case 0x2E, 0x2F, 0x5C: true; default: false } // . / \
        }
    }
    /// A bare code span (no path separator) is a file name only when its extension starts with a letter (the desktop's
    /// findFilePaths rule, Clubhouse#4318).
    /// Version numbers and tags (`v0.43.0-beta.10`, `1.2.3`), numeric suffixes (`notes.10`), issue refs and
    /// commit hashes stay plain text instead of becoming chips that resolve to nothing on the desktop.
    private static func looksLikeFileName(_ name: String) -> Bool {
        // Semantic-version shaped (`v1.2.3`, `1.2.3-rc.1+build.5`) even when a later part has letters.
        !matches(versionPattern, in: name) && matches(fileNamePattern, in: name)
    }
    static func pathWithoutLocation(_ value: String) -> String {
        guard value.contains(":") || value.contains("#L"), let regex = locationPattern,
              let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
              let range = Range(match.range(at: 1), in: value) else { return value }
        let path = String(value[range])
        return path.count == 1 && path.first?.isLetter == true ? value : path
    }
    private static func looksLikePath(_ path: String, explicit: Bool) -> Bool {
        if explicit { return path.contains("/") || path.contains("\\") || isHomeRelative(path) || looksLikeFileName(path) }
        let parts = path.split(whereSeparator: { $0 == "/" || $0 == "\\" })
        if isAbsolute(path) || isHomeRelative(path) || path.hasPrefix("./") || path.hasPrefix("../") {
            return parts.count >= 2 || matches(extensionPattern, in: path)
        }
        if parts.count >= 2 {
            return path.contains(where: { $0.isASCII && $0.isLetter })
                && !matches(leadingDigitsPattern, in: path)
                && (parts.count >= 3 || matches(extensionPattern, in: path))
        }
        return looksLikeFileName(path)
    }

    /// A relative-path candidate, resolved by the desktop against the agent's base folder.
    /// Absolute and home-relative paths need any-path.
    static func isInsideAgentFolders(_ path: String) -> Bool {
        guard let first = path.first, first != "/", first != "\\", first != "~" else { return false }
        let drive = path.prefix(3)
        return !(drive.count == 3 && drive.first!.isLetter && drive.dropFirst().first == ":" && ["/", "\\"].contains(drive.last!))
    }
    /// `/a/x` or `C:\a\x`. Network shares (`//host/share`, `\\host\share`) don't count.
    static func isAbsolute(_ path: String) -> Bool {
        if path.hasPrefix("//") || path.hasPrefix("\\\\") { return false }
        if path.hasPrefix("/") || path.hasPrefix("\\") { return true }
        let drive = path.prefix(3)
        return drive.count == 3 && drive.first!.isLetter && drive.dropFirst().first == ":" && ["/", "\\"].contains(drive.last!)
    }
    /// Forward unchanged: the desktop expands its own home, never the phone's home.
    static func isHomeRelative(_ path: String) -> Bool {
        path.hasPrefix("~/") || path.hasPrefix("~\\")
    }
    /// Lexical guards only, never a phone filesystem lookup. Discovery has no host platform;
    /// eligibility and direct fetches additionally apply the POSIX `/net` automount refusal.
    static func isValidFilePath(_ path: String, windows: Bool? = nil) -> Bool {
        guard !path.isEmpty, path.utf16.count <= 1024, !path.contains("\0"), !path.contains("\r"), !path.contains("\n"),
              (path.first != "~" || isHomeRelative(path)), !hasURLScheme(path) else { return false }
        // UNC shares and device prefixes (`\\?\`, `\\.\`), including mixed separators.
        let start = path.prefix(2)
        guard !(start.count == 2 && start.allSatisfy { $0 == "/" || $0 == "\\" }) else { return false }
        if windows == false, path.hasPrefix("/") {
            if path == "/net" || path.hasPrefix("/net/") { return false }
            // Reject `/net` even behind lexical dot segments; the desktop resolves them before IO.
            var parts: [Substring] = []
            for part in path.split(separator: "/") {
                if part == "." { continue }
                if part == ".." { _ = parts.popLast() } else { parts.append(part) }
            }
            if parts.first == "net" { return false }
        }
        return true
    }
    /// What a timeline item could open on the desktop, once each, in a stable order.
    /// Cached per item ID + exact raw UTF-8 text so settled transcript rows are not re-scanned on every streaming delta (#1223).
    static func references(in item: CompanionTimelineItem, cache: CompanionContentReferenceCache = referenceCache) -> [Self] {
        switch item {
        case .message(let message) where message.role == .assistant:
            return cache.references(key: "msg:\(message.id)", text: message.text, images: [], streaming: message.isStreaming) {
                // The scanner already deduplicates. Keep the first mention order for image paging.
                files(in: message.text)
            }
        case .tool(let tool):
            let output = tool.output ?? ""
            return cache.references(key: "tool:\(tool.id)", text: output, images: tool.images, streaming: false) {
                unique(tool.images + files(in: output))
            }
        default: return []
        }
    }
    static func references(in row: CompanionTimelineRow) -> [Self] {
        switch row {
        case .item(let item): references(in: item)
        case .tools(let tools): unique(tools.flatMap { references(in: .tool($0)) })
        case .activity: [] // Hidden detail is not scanned for links or Markdown.
        case .routed, .desktopQuestions: []
        }
    }
    /// Without the desktop's Rich chat content setting every fetch fails, so no link is offered.
    /// Absolute and home-relative paths need any-path.
    static func offered(_ references: [Self], richContentAvailable: Bool, rules: CompanionFileLinkRules = .init()) -> [Self] {
        richContentAvailable ? references.filter { $0.isOffered(rules: rules) } : []
    }
    func isOffered(rules: CompanionFileLinkRules) -> Bool {
        if let target = markdownLineTarget { return target.reference.isOffered(rules: rules) }
        switch self {
        case .link(let href): return Self.linkPaths(href, windows: rules.windows).contains { Self.file($0).isOffered(rules: rules) }
        case .file(let path):
            guard Self.isValidFilePath(path, windows: rules.windows) else { return false }
            return Self.isInsideAgentFolders(path) || (rules.anyPath && (Self.isAbsolute(path) || Self.isHomeRelative(path)))
        case .image, .localImage: return true
        }
    }

    /// The spellings the desktop tries (#3192): literal, decoded, then anchor-free. The phone only screens a link with them,
    /// to decide whether it is local and offered; the chat-link route resolves it on the desktop. File URLs are converted without ever consulting the phone's filesystem or home.
    static func linkPaths(_ href: String, windows: Bool = false) -> [String] {
        guard href.utf16.count <= 1024 else { return [] }
        if let target = Self.link(href).markdownLineTarget, case .link(let path) = target.reference {
            return linkPaths(path, windows: windows)
        }
        let href = href.trimmingCharacters(in: .whitespaces)
        guard !href.isEmpty, href.utf16.count <= 1024, !href.contains(where: { "\0\r\n".contains($0) }),
              href.first != "#", href.first != "?" else { return [] }
        var forms = [href, href.removingPercentEncoding].compactMap { $0 }
        if let hash = href.firstIndex(of: "#") {
            let path = String(href[..<hash])
            forms += [path, path.removingPercentEncoding].compactMap { $0 }
        }
        var seen = Set<String>()
        return forms.compactMap { form in
            var path = form
            if form.lowercased().hasPrefix("file://") {
                guard let url = URLComponents(string: form), url.scheme?.lowercased() == "file",
                      url.host == nil || url.host == "" || url.host?.lowercased() == "localhost",
                      url.user == nil, url.password == nil, url.port == nil,
                      !url.percentEncodedPath.lowercased().contains("%2f"),
                      !windows || !url.percentEncodedPath.lowercased().contains("%5c"),
                      let decoded = url.percentEncodedPath.removingPercentEncoding, decoded.hasPrefix("/") else { return nil }
                path = decoded
                if windows, path.count >= 4 {
                    let drive = path.dropFirst().prefix(3)
                    if drive.first!.isLetter, drive.dropFirst().first == ":", ["/", "\\"].contains(drive.last!) { path.removeFirst() }
                }
            }
            guard isValidFilePath(path, windows: windows), seen.insert(path).inserted else { return nil }
            return path
        }
    }

    private static func hasURLScheme(_ path: String) -> Bool {
        // Drive paths are desktop paths, not URI schemes.
        if isAbsolute(path) { return false }
        // Equivalent to `^[A-Za-z][A-Za-z0-9+.-]*:` without per-token regex compilation (#1223).
        var iterator = path.utf8.makeIterator()
        guard let first = iterator.next(),
              (first >= 65 && first <= 90) || (first >= 97 && first <= 122) else { return false }
        while let byte = iterator.next() {
            if byte == 58 { return true }
            let allowed = (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)
                || (byte >= 48 && byte <= 57) || byte == 43 || byte == 45 || byte == 46
            if !allowed { return false }
        }
        return false
    }

    /// The `/content` route answers a missing file, an unreadable one and a folder alike.
    static func unavailableLinkMessage(hostName: String) -> String {
        "This target can't be previewed from \(hostName). It may be missing, unreadable, a folder, or unavailable for sharing. Open it on your computer to check."
    }

    static func richContentUnavailableMessage(hostName: String, enabled: Bool?) -> String {
        if enabled == false {
            return "Rich chat content is off on \(hostName). Turn it on in Settings > Agents & providers > Rich chat content on your computer."
        }
        return "Rich previews aren't available from \(hostName). Check Settings > Agents & providers > Rich chat content on your computer, and update Clubhouse if needed."
    }
    private static func unique(_ references: [Self]) -> [Self] {
        Array(Set(references)).sorted { $0.id < $1.id }
    }
}

nonisolated extension String {
    /// Byte for byte, where `hasPrefix` treats two spellings of an accented letter as the same. A memory compare is
    /// tens of times faster than walking both `utf8` views, and this runs for every message on every redraw.
    func hasExactPrefix(_ prefix: String) -> Bool {
        guard utf8.count >= prefix.utf8.count else { return false }
        let same: Bool?? = utf8.withContiguousStorageIfAvailable { text in
            prefix.utf8.withContiguousStorageIfAvailable { prefix in
                guard let base = text.baseAddress, let other = prefix.baseAddress else { return prefix.isEmpty }
                return memcmp(base, other, prefix.count) == 0
            }
        }
        return (same ?? nil) ?? utf8.starts(with: prefix.utf8)
    }
}

/// A row in either transcript cache. Each cache still owns its dictionary and lock.
nonisolated protocol CompanionTranscriptCacheEntry {
    var cost: Int { get }

    /// Remove one row to admit this one. Return its cost or nil if all candidates are protected.
    func evict(from rows: inout [String: Self]) -> Int?
}

extension Dictionary where Key == String, Value: CompanionTranscriptCacheEntry {
    /// Call under the cache lock. If a row outgrows its budget or the key changes
    /// spelling, remove it before applying the usual limits and eviction policy.
    nonisolated mutating func updateTranscript<Result>(
        _ key: String, default make: @autoclosure () -> Value,
        bytes: inout Int, maxBytes: Int, maxEntries: Int,
        _ body: (inout Value) -> Result
    ) -> Result {
        let result: Result
        var entry: Value
        if let i = index(forKey: key) {
            bytes -= values[i].cost
            result = body(&values[i])
            let cost = values[i].cost
            if bytes <= maxBytes - cost, keys[i].hasSameScalars(as: key) {
                bytes += cost
                return result
            }
            entry = remove(at: i).value
        } else {
            entry = make()
            result = body(&entry)
        }

        guard maxEntries > 0, entry.cost <= maxBytes else { return result }
        while count >= maxEntries || bytes > maxBytes - entry.cost {
            guard let removed = entry.evict(from: &self) else { return result }
            bytes -= removed
        }
        self[key] = entry
        bytes += entry.cost
        return result
    }
}

/// Bounded LRU per-item cache of `CompanionContentReference.references(in:)` results (#1223).
/// Stores only Sendable value entries behind an `NSLock` so settled transcript rows are scanned once
/// rather than on every streaming update; exact UTF-8 byte equality guards against same-ID text reuse
/// and canonical-equivalence collisions.
nonisolated final class CompanionContentReferenceCache: @unchecked Sendable {
    nonisolated deinit {}
    private struct Entry: CompanionTranscriptCacheEntry {
        var text: String
        var images: [CompanionContentReference]
        var references: [CompanionContentReference]
        var streaming: Bool
        var cost: Int
        var lastAccess: UInt64

        /// Prefer settled rows. Only keep ranking fields while scanning the references.
        func evict(from rows: inout [String: Self]) -> Int? {
            var oldest: (key: String, streaming: Bool, access: UInt64)?
            for (key, entry) in rows {
                if let oldest {
                    if entry.streaming && !oldest.streaming { continue }
                    if entry.streaming == oldest.streaming && entry.lastAccess >= oldest.access { continue }
                }
                oldest = (key, entry.streaming, entry.lastAccess)
            }
            guard let oldest else { return nil }
            return rows.removeValue(forKey: oldest.key)?.cost
        }
    }
    private let lock: NSLock = NSLock()
    private var entries: [String: Entry] = [:]
    private var accessClock: UInt64 = 0
    private var retainedBytes: Int = 0
    private var hits: Int = 0
    private var misses: Int = 0
    private let maxBytes: Int
    private let maxEntries: Int

    init(maxBytes: Int = 4 * 1_024 * 1_024, maxEntries: Int = 512) {
        self.maxBytes = max(0, maxBytes)
        self.maxEntries = max(0, maxEntries)
    }

    var stats: (entries: Int, bytes: Int, hits: Int, misses: Int) {
        lock.withLock { (entries.count, retainedBytes, hits, misses) }
    }

    func clear() {
        lock.withLock {
            entries.removeAll()
            accessClock = 0
            retainedBytes = 0
            hits = 0
            misses = 0
        }
    }

    private static func referenceBytes(_ reference: CompanionContentReference) -> Int {
        switch reference {
        case .image(let value), .file(let value), .link(let value), .localImage(let value):
            value.utf8.count
        }
    }

    private static func sameReferences(_ lhs: [CompanionContentReference], _ rhs: [CompanionContentReference]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (a, b) in zip(lhs, rhs) {
            switch (a, b) {
            case (.image(let x), .image(let y)),
                 (.file(let x), .file(let y)),
                 (.link(let x), .link(let y)),
                 (.localImage(let x), .localImage(let y)):
                guard x.utf8.elementsEqual(y.utf8) else { return false }
            default:
                return false
            }
        }
        return true
    }

    func references(key: String, text: String, images: [CompanionContentReference], streaming: Bool,
                    compute: () -> [CompanionContentReference]) -> [CompanionContentReference] {
        if let cached = lock.withLock({ () -> [CompanionContentReference]? in
            guard let index = entries.index(forKey: key),
                  text.hasSameScalars(as: entries.values[index].text),
                  Self.sameReferences(entries.values[index].images, images) else { return nil }
            accessClock &+= 1
            entries.values[index].lastAccess = accessClock
            entries.values[index].streaming = streaming
            hits += 1
            return entries.values[index].references
        }) {
            return cached
        }
        let computed = compute()
        let cost = key.utf8.count + text.utf8.count
            + images.reduce(0) { $0 + Self.referenceBytes($1) }
            + computed.reduce(0) { $0 + Self.referenceBytes($1) }
        lock.withLock {
            misses += 1
            if maxEntries > 0, cost <= maxBytes { accessClock &+= 1 }
            let row = Entry(text: text, images: images, references: computed,
                            streaming: streaming, cost: cost, lastAccess: accessClock)
            entries.updateTranscript(key, default: row, bytes: &retainedBytes,
                                     maxBytes: maxBytes, maxEntries: maxEntries) { $0 = row }
        }
        return computed
    }
}

extension CompanionContentReference {
    /// While rich previews are unavailable, one hint replaces every link, under the latest eligible row.
    static func hintRowID(in rows: [CompanionTimelineRow], richContentAvailable: Bool) -> String? {
        guard !richContentAvailable else { return nil }
        return rows.last { row in
            switch row {
            case .item(.message(let message)) where message.role != .assistant || !mayContainFile(message.text): return false
            case .item(.tool(let tool)) where tool.images.isEmpty && !mayContainFile(tool.output ?? ""): return false
            default: return references(in: row).contains { $0.isOffered(rules: .init()) }
            }
        }?.id
    }

    /// The hint can walk much more history than fits in the row cache. Keep short prose
    /// out of that cache, even when sentences end in periods.
    private static func mayContainFile(_ text: String) -> Bool {
        // For long outputs prefer the cache's byte comparison over an extra full scan.
        text.utf8.count > 1_024 || likelyFileMarker(in: text) != nil
    }
}

/// One chat snapshot's content eligibility hints, for either a current or archived conversation.
/// The desktop still resolves and authorizes every path, symlinks included, and may refuse it.
nonisolated struct CompanionFileLinkRules: Hashable, Sendable {
    /// A Windows desktop (`ptyHost.platform == "win32"`): `/` and `\` are both separators.
    var windows = false
    /// Only literal `contentAnyPath: true` offers absolute and home-relative paths. The desktop leaves it off while Rich chat content is off.
    var anyPath = false
}

struct CompanionContent: Sendable {
    static let maximumPreviewBytes = 8 * 1024 * 1024
    /// A 512 KiB desktop text prefix can gain up to two UTF-8 bytes when its final partial scalar is replaced.
    static let maximumTextPreviewBytes = 512 * 1024 + 2
    var kind: String
    var name: String
    var mimeType: String?
    /// Total desktop file bytes, when declared; never inferred from a partial preview.
    var size: Int?
    var bytes: Data?
    var text: String?
    var truncated = false
    var tooLarge = false
    /// Trusted app origin flag; future received-artifact v1 envelopes must set this false.
    var permitsScriptedHTML = true
    /// Kind `folder`: the desktop's listing from the chat-link route.
    var folder: CompanionFolderListing?
    /// Present only after a declared ZIP-listing contract is validated.
    var zipListing: CompanionZIPListing?

    var loadedBytes: Int? { bytes?.count ?? text.map { $0.utf8.count } }
    var typeLabel: String {
        let ext = (name as NSString).pathExtension.uppercased()
        return ext.isEmpty ? kind.capitalized : ext
    }
    var sizeLabel: String {
        let total = size.flatMap { $0 >= 0 ? Self.byteLabel($0) : nil }
        let loaded = loadedBytes.map(Self.byteLabel)
        if tooLarge { return [total, "Preview limit: 8 MiB / image dimensions"].compactMap { $0 }.joined(separator: " • ") }
        if truncated { return [loaded.map { "\($0) loaded" }, total.map { "\($0) total" }, "Partial preview"].compactMap { $0 }.joined(separator: " • ") }
        return total ?? loaded.map { "\($0) preview" } ?? "Size unavailable"
    }
    nonisolated static func byteLabel(_ count: some BinaryInteger) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }

    /// Bytes the phone may give PDFKit: only a desktop `pdf` payload within the phone limit, never one picked by MIME or another kind.
    var pdfBytes: Data? {
        guard kind == "pdf", !tooLarge, !truncated, let bytes, bytes.count <= Self.maximumPreviewBytes else { return nil }
        return bytes
    }
}

/// A refusal the `/content` route answered as `content_unavailable`.
enum CompanionContentError: Error, LocalizedError {
    case unavailable(String)
    var errorDescription: String? { switch self { case .unavailable(let message): message } }
}
