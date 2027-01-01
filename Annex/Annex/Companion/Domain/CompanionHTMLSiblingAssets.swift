import Foundation

/// Lets a foreground HTML preview read approved assets beside it on the paired desktop.
/// The page only ever names a path under its own throwaway origin. The desktop resolves that path (symlinks included),
/// and nothing is read unless the real path is still inside the HTML file's real folder.
///
/// Known limit: the desktop resolves a path and reads it in two requests. Something on the desktop that swaps the checked
/// path for a symlink between them could still supply an allowed asset from elsewhere to the isolated page.
/// Closing that window needs a desktop read that confines the path itself.
nonisolated enum CompanionHTMLSiblingLimits {
    static let concurrentReads = 5
    static let cachedBytes = 48 * 1024 * 1024
    /// Per opened page, repeats after cache eviction included, so a page can't keep the desktop reading forever.
    static let reads = 1024
    static let readBytes = 512 * 1024 * 1024
    static let pathLength = 1024
    static let fontBytes = 4 * 1024 * 1024
    /// A chat card loads without a tap, so it gets a few small stylesheets and little time for them.
    static let stylesheets = 4
    static let stylesheetBytes = 256 * 1024
    static let stylesheetWait = Duration.seconds(3)
}

/// What a page may take from the files beside it.
nonisolated enum CompanionHTMLSiblingScope: Equatable, Sendable {
    /// A page the person opened.
    case foreground
    /// A chat card, which renders on its own as it scrolls into view.
    case stylesheetsOnly

    /// WebKit content-rule names.
    var resourceTypes: [String] {
        switch self {
        case .foreground: ["image", "media", "font", "style-sheet", "script"]
        case .stylesheetsOnly: ["style-sheet"]
        }
    }
    func permits(_ type: CompanionHTMLSiblingAsset.FileType) -> Bool { self == .foreground || type == .stylesheet }
}

/// The throwaway origin of one admitted page.
nonisolated struct CompanionHTMLSiblingOrigin: Equatable, Sendable {
    /// WebKit resolves `../` before asking for a file. A folder in the URL keeps an escape visible: it loses this prefix.
    private static let folder = "/page/"
    let value: String
    let documentURL: URL
    var folderURL: String { value + Self.folder }

    init(id: UUID = UUID()) {
        value = "\(CompanionHTMLPreviewPolicy.scheme)://\(id.uuidString.lowercased())"
        documentURL = URL(string: value + Self.folder + "document")!
    }

    /// The path beside the HTML file that this URL names, percent-decoded once; nil for anything else.
    func relativePath(for url: URL) -> String? {
        let text = url.absoluteString
        guard text.utf8.starts(with: folderURL.utf8) else { return nil }
        let raw = String(text.dropFirst(folderURL.count).prefix { $0 != "?" && $0 != "#" })
        guard !Self.containsDisallowedPercentEncoding(raw, malformed: false),
              let path = raw.removingPercentEncoding, Self.isSafe(path) else { return nil }
        return path
    }

    /// The desktop tries a link literally and then percent-decoded, so every decoding must be a plain descending path.
    static func isSafe(_ path: String) -> Bool {
        guard path.utf16.count <= CompanionHTMLSiblingLimits.pathLength else { return false }
        var form = path
        for _ in 0..<4 {
            guard form != "document", CompanionHTMLSiblingFolder.isDescending(form.utf8, windows: false),
                  !form.utf8.contains(UInt8(ascii: ":")) else { return false }
            let decoded = form.removingPercentEncoding
            guard !Self.containsDisallowedPercentEncoding(form, malformed: decoded == nil) else { return false }
            guard let decoded else { return true } // A stray `%` (`100%.png`) is only a name.
            guard !decoded.utf8.elementsEqual(form.utf8) else { return true }
            form = decoded
        }
        return false
    }

    private static func containsDisallowedPercentEncoding(_ value: String, malformed: Bool) -> Bool {
        let bytes = Array(value.utf8)
        let disallowed: Set<UInt8> = [0x2F, 0x3A, 0x5C, 0x7F]
        func hex(_ byte: UInt8) -> UInt8? {
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
            default: nil
            }
        }
        for index in bytes.indices where bytes[index] == UInt8(ascii: "%") && index + 2 < bytes.count {
            guard let hi = hex(bytes[index + 1]), let lo = hex(bytes[index + 2]) else { continue }
            let decoded = (hi << 4) | lo
            if decoded < 0x20 || disallowed.contains(decoded) { return true }
            // A malformed escape must also leave no ambiguity about encoded dots or further decoding.
            if malformed && (decoded == 0x25 || decoded == 0x2E) { return true }
        }
        return false
    }
}

/// The HTML file's real folder on the desktop, from the desktop's own symlink-free answer.
nonisolated struct CompanionHTMLSiblingFolder: Equatable, Sendable {
    let document: String
    let windows: Bool
    /// Ends with the separator, so `/a/site-private/x` is never inside `/a/site`.
    let base: String

    init?(document: String, windows: Bool) {
        let validRoot = windows
            ? Self.hasWindowsDrivePrefix(document)
            : (document.hasPrefix("/") && !document.hasPrefix("//"))
        guard validRoot, CompanionContentReference.isAbsolute(document),
              Self.survivesDesktopCleaning(document),
              let separator = document.utf8.lastIndex(where: { Self.isSeparator($0, windows: windows) }) else { return nil }
        let prefixLength = windows ? 3 : 1
        let base = document.utf8[...separator]
        // A file at the top of a disk would make the whole disk its folder, and the document name itself must be descending.
        guard Self.isDescending(base.dropFirst(prefixLength).dropLast(), windows: windows),
              Self.isDescending(document.utf8.dropFirst(prefixLength), windows: windows) else { return nil }
        self.document = document; self.windows = windows; self.base = String(decoding: base, as: UTF8.self)
    }

    private static func hasWindowsDrivePrefix(_ path: String) -> Bool {
        let bytes = Array(path.utf8.prefix(3))
        guard bytes.count == 3 else { return false }
        let letter = bytes[0]
        let isASCIILetter = (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(letter)
            || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(letter)
        return isASCIILetter && bytes[1] == UInt8(ascii: ":") && isSeparator(bytes[2], windows: true)
    }

    /// Where to ask the desktop to look. Its answer still has to pass `contains`.
    func path(of relative: String) -> String {
        let slash = UInt8(ascii: "/"), backslash = UInt8(ascii: "\\")
        return base + (windows ? String(decoding: relative.utf8.map { $0 == slash ? backslash : $0 }, as: UTF8.self) : relative)
    }

    /// Whether a desktop-resolved path is a file strictly inside this folder, other than the HTML file itself.
    /// Bytes, because String treats two spellings of an accented letter as equal and a file system may not.
    func contains(_ real: String) -> Bool {
        guard real.utf8.starts(with: base.utf8), !real.utf8.elementsEqual(document.utf8), Self.survivesDesktopCleaning(real) else { return false }
        return Self.isDescending(real.utf8.dropFirst(base.utf8.count), windows: windows)
    }

    private static func isSeparator(_ byte: UInt8, windows: Bool) -> Bool {
        byte == UInt8(ascii: "/") || (windows && byte == UInt8(ascii: "\\"))
    }

    /// Named folders and a name, with no empty, `.` or `..` part, control character or (except on Windows) backslash.
    /// Bytes, because a combining mark after a separator makes one Character that no longer equals the separator.
    static func isDescending(_ path: some Collection<UInt8>, windows: Bool) -> Bool {
        guard !String(decoding: path, as: UTF8.self).unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
              windows || !path.contains(UInt8(ascii: "\\")) else { return false }
        let dot = UInt8(ascii: ".")
        return path.split(omittingEmptySubsequences: false, whereSeparator: { isSeparator($0, windows: windows) })
            .allSatisfy { !$0.isEmpty && !$0.elementsEqual([dot]) && !$0.elementsEqual([dot, dot]) }
    }

    /// The desktop trims a path and drops a `:line` suffix before reading it. A real name that this would change could
    /// be checked as one file and read as another, so it is refused.
    private static func survivesDesktopCleaning(_ path: String) -> Bool {
        path.utf16.count <= CompanionHTMLSiblingLimits.pathLength
            && path.trimmingCharacters(in: .whitespacesAndNewlines).utf8.elementsEqual(path.utf8)
            && path.unicodeScalars.last?.value != 0xFEFF
            && path.range(of: #":[0-9]+$"#, options: .regularExpression) == nil
    }
}

nonisolated enum CompanionHTMLSiblingError: Error, Equatable {
    /// Not a file inside the page's folder, or not a kind a page may show. One answer, so a page can't tell them apart.
    case refused
    case limit
}

nonisolated struct CompanionHTMLSiblingAsset: Equatable, Sendable {
    let mimeType: String
    let bytes: Data
    private let type: FileType

    private static let images: Set<String> = ["image/png", "image/jpeg", "image/gif", "image/webp", "image/svg+xml"]
    private static let media: Set<String> = [
        "video/webm", "video/mp4", "video/ogg",
        "audio/mpeg", "audio/mp4", "audio/aac", "audio/wav", "audio/ogg", "audio/flac", "audio/webm"
    ]
    private static let fontMIMEByExtension = ["woff2": "font/woff2", "woff": "font/woff", "ttf": "font/ttf",
                                              "otf": "font/otf", "ttc": "font/collection", "otc": "font/collection"]
    static let scriptMIMEType = "text/javascript; charset=utf-8"

    private static func filename(_ path: String) -> NSString {
        (path.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent as NSString
    }

    static func fontMIMEType(for path: String) -> String? {
        fontMIMEByExtension[filename(path).pathExtension.lowercased()]
    }

    /// Require the filename and the desktop preview kind to agree before requesting `/content` and again before serving it.
    nonisolated enum FileType: Equatable, Sendable {
        case script, stylesheet, image, media, font

        init?(_ name: String) {
            let filename = CompanionHTMLSiblingAsset.filename(name)
            switch filename.pathExtension.lowercased() {
            case "js", "mjs": self = .script
            case "css": self = .stylesheet
            case "apng", "png", "jpg", "jpeg", "jpe", "jfif", "gif", "webp", "svg": self = .image
            // Desktop detects images from their bytes. A suffix-free name can use that same check.
            case "" where filename.length > 0 && !filename.contains("."): self = .image
            case "mp4", "m4v", "webm", "mov", "ogv", "mp3", "m4a", "aac", "wav", "ogg", "oga", "flac", "opus": self = .media
            case let ext where CompanionHTMLSiblingAsset.fontMIMEByExtension[ext] != nil: self = .font
            default: return nil
            }
        }

        @MainActor func admits(kind: String, size: Int?) -> Bool {
            let limit = self == .font ? CompanionHTMLSiblingLimits.fontBytes : CompanionContent.maximumPreviewBytes
            guard (0...limit).contains(size ?? 0) else { return false }
            switch self {
            case .script: return kind == "text" || kind == "script"
            case .stylesheet: return kind == "text"
            case .image: return kind == "image"
            case .media: return kind == "video" || kind == "audio"
            case .font: return kind == "font" || kind == "other"
            }
        }
    }

    @MainActor init(_ content: CompanionContent) throws {
        guard !content.tooLarge, !content.truncated, content.folder == nil, content.zipListing == nil,
              let type = FileType(content.name), type.admits(kind: content.kind, size: content.size) else {
            throw CompanionHTMLSiblingError.refused
        }
        self.type = type
        switch type {
        case .script, .stylesheet:
            let source: Data
            if content.kind == "script", let bytes = content.bytes {
                guard bytes.count <= CompanionContent.maximumPreviewBytes, String(data: bytes, encoding: .utf8) != nil else {
                    throw CompanionHTMLSiblingError.refused
                }
                source = bytes
            } else if let text = content.text, text.utf8.count <= CompanionContent.maximumPreviewBytes {
                source = Data(text.utf8)
            } else { throw CompanionHTMLSiblingError.refused }
            guard (content.size ?? 0) <= source.count else { throw CompanionHTMLSiblingError.refused }
            mimeType = type == .script ? Self.scriptMIMEType : "text/css; charset=utf-8"
            bytes = source
        case .image, .media:
            let allowed = type == .image ? Self.images : Self.media
            guard let mime = content.mimeType, allowed.contains(mime), let bytes = content.bytes, !bytes.isEmpty,
                  bytes.count <= CompanionContent.maximumPreviewBytes else { throw CompanionHTMLSiblingError.refused }
            mimeType = mime
            self.bytes = bytes
        case .font:
            guard let mime = content.mimeType, mime == Self.fontMIMEType(for: content.name), let bytes = content.bytes,
                  !bytes.isEmpty, bytes.count <= CompanionHTMLSiblingLimits.fontBytes,
                  (content.size ?? 0) <= bytes.count else { throw CompanionHTMLSiblingError.refused }
            mimeType = mime
            self.bytes = bytes
        }
    }

    /// Media players read a file in byte ranges; other requests get all of it.
    func response(range header: String?) -> (status: Int, headers: [String: String], body: Data) {
        var headers = ["Content-Type": mimeType, "Cache-Control": "no-store",
                       "Referrer-Policy": "no-referrer", "X-Content-Type-Options": "nosniff"]
        // Modules and fonts use CORS from the sandbox's opaque origin. The document still forbids connections.
        if type == .script || type == .font { headers["Access-Control-Allow-Origin"] = "*" }
        if type == .media { headers["Accept-Ranges"] = "bytes" }
        let result: (status: Int, body: Data)
        if type == .media, let header {
            if let range = Self.byteRange(header, count: bytes.count) {
                headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(bytes.count)"
                let start = bytes.startIndex
                result = (206, bytes[(start + range.lowerBound)..<(start + range.upperBound)])
            } else {
                headers["Content-Range"] = "bytes */\(bytes.count)"
                result = (416, Data())
            }
        } else { result = (200, bytes) }
        headers["Content-Length"] = String(result.body.count)
        return (result.status, headers, result.body)
    }

    /// One satisfiable `bytes=` range; nil for several, malformed, reversed or out-of-file ranges.
    static func byteRange(_ header: String, count: Int) -> Range<Int>? {
        let prefix = "bytes="
        guard count > 0, header.lowercased().hasPrefix(prefix) else { return nil }
        let ends = header.dropFirst(prefix.count).split(separator: "-", omittingEmptySubsequences: false)
        guard ends.count == 2, ends.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        if ends[0].isEmpty {
            guard !ends[1].isEmpty else { return nil }
            let suffix = Int(ends[1]) ?? .max
            return suffix > 0 ? (count - min(suffix, count))..<count : nil
        }
        guard let first = Int(ends[0]), first < count else { return nil }
        let last = ends[1].isEmpty ? count - 1 : min(Int(ends[1]) ?? .max, count - 1)
        return first <= last ? first..<(last + 1) : nil
    }
}

/// How one page's loader reaches the desktop. `read` must read exactly the path that `admit` accepted.
struct CompanionHTMLSiblingSource {
    typealias Admit = @MainActor (CompanionLinkTarget) throws -> Void
    /// The HTML file as the chat or folder named it.
    let document: String
    let windows: Bool
    let resolve: @MainActor (String) async throws -> CompanionLinkTarget
    let read: @MainActor (_ path: String, _ admit: Admit) async throws -> CompanionContent
}

/// Reads one page's siblings: a few at a time, each path once at a time, within the page's budget.
/// A page with no siblings never asks the desktop anything.
@MainActor final class CompanionHTMLSiblingLoader {
    typealias Completion = @MainActor (Result<CompanionHTMLSiblingAsset, any Error>) -> Void
    private struct Pending {
        let token = UUID()
        var waiters: [UUID: Completion]
        var task: Task<Void, Never>?
    }
    private let source: CompanionHTMLSiblingSource
    private let scope: CompanionHTMLSiblingScope
    private let cacheLimit: Int
    private var folder: Task<CompanionHTMLSiblingFolder, any Error>?
    private var pending: [String: Pending] = [:]
    private var queue: [String] = []
    private var cache: [String: CompanionHTMLSiblingAsset] = [:]
    private var cacheOrder: [String] = []
    private(set) var cachedBytes = 0
    private(set) var running = 0
    private var readsLeft: Int
    private var bytesLeft: Int
    private var retired = false
    // Waiting completions hold WebKit's tasks, so an unretired loader's are released on the main actor (docs/isolated-deinit.md).
    nonisolated deinit {
        Task { @MainActor [source, pending] in withExtendedLifetime((source, pending)) {} }
    }

    init(_ source: CompanionHTMLSiblingSource, cachedBytes: Int = CompanionHTMLSiblingLimits.cachedBytes,
         reads: Int = CompanionHTMLSiblingLimits.reads, readBytes: Int = CompanionHTMLSiblingLimits.readBytes) {
        self.source = source; scope = .foreground; cacheLimit = cachedBytes; readsLeft = reads; bytesLeft = readBytes
    }
    init(stylesheetsFrom source: CompanionHTMLSiblingSource) {
        self.source = source; scope = .stylesheetsOnly; cacheLimit = CompanionHTMLSiblingLimits.stylesheetBytes
        readsLeft = CompanionHTMLSiblingLimits.stylesheets; bytesLeft = CompanionHTMLSiblingLimits.stylesheetBytes
    }

    /// `completion` runs once, unless `cancel` or `retire` comes first; then never.
    func load(_ relative: String, id: UUID, completion: @escaping Completion) {
        guard !retired else { completion(.failure(CancellationError())); return }
        guard CompanionHTMLSiblingOrigin.isSafe(relative) else { completion(.failure(CompanionHTMLSiblingError.refused)); return }
        if let asset = cache[relative] {
            cacheOrder.removeAll { $0 == relative }; cacheOrder.append(relative)
            completion(.success(asset)); return
        }
        if pending[relative] != nil { pending[relative]?.waiters[id] = completion; return }
        guard readsLeft > 0, bytesLeft > 0 else { completion(.failure(CompanionHTMLSiblingError.limit)); return }
        readsLeft -= 1
        pending[relative] = Pending(waiters: [id: completion])
        queue.append(relative)
        startReads()
    }

    func cancel(_ id: UUID) {
        guard let relative = pending.first(where: { $0.value.waiters[id] != nil })?.key else { return }
        pending[relative]?.waiters[id] = nil
        guard pending[relative]?.waiters.isEmpty == true, let abandoned = pending.removeValue(forKey: relative) else { return }
        abandoned.task?.cancel()
        queue.removeAll { $0 == relative }
    }

    func retire() {
        retired = true
        folder?.cancel(); folder = nil
        for entry in pending.values { entry.task?.cancel() }
        pending = [:]; queue = []; cache = [:]; cacheOrder = []; cachedBytes = 0
    }

    /// The desktop path of a link the person tapped, for the app's own file viewer.
    func file(_ relative: String) async throws -> String {
        guard CompanionHTMLSiblingOrigin.isSafe(relative) else { throw CompanionHTMLSiblingError.refused }
        let folder = try await resolvedFolder()
        let target = try await source.resolve(folder.path(of: relative))
        guard !retired else { throw CancellationError() }
        switch target {
        case .file(let real, _, _, _) where folder.contains(real): return real
        case .missing: throw CompanionLinkError.missing(hostName: "your computer")
        default: throw CompanionHTMLSiblingError.refused
        }
    }

    private func startReads() {
        while !retired, running < CompanionHTMLSiblingLimits.concurrentReads, !queue.isEmpty {
            let relative = queue.removeFirst()
            guard let token = pending[relative]?.token else { continue }
            running += 1
            pending[relative]?.task = Task { [weak self] in
                let result: Result<CompanionHTMLSiblingAsset, any Error>
                do {
                    guard let asset = try await self?.read(relative) else { return }
                    result = .success(asset)
                } catch { result = .failure(error) }
                self?.finish(relative, token: token, result: result)
            }
        }
    }

    private func read(_ relative: String) async throws -> CompanionHTMLSiblingAsset {
        guard let type = CompanionHTMLSiblingAsset.FileType(relative), scope.permits(type) else { throw CompanionHTMLSiblingError.refused }
        let folder = try await resolvedFolder()
        try Task.checkCancellation()
        let sizeLimit = scope == .stylesheetsOnly ? CompanionHTMLSiblingLimits.stylesheetBytes : Int.max
        let content = try await source.read(folder.path(of: relative)) { target in
            guard case .file(let real, let name, let kind, let size) = target, folder.contains(real),
                  CompanionHTMLSiblingAsset.FileType(real) == type, CompanionHTMLSiblingAsset.FileType(name) == type,
                  type.admits(kind: kind, size: size), (size ?? 0) <= sizeLimit else { throw CompanionHTMLSiblingError.refused }
        }
        guard CompanionHTMLSiblingAsset.FileType(content.name) == type else { throw CompanionHTMLSiblingError.refused }
        return try CompanionHTMLSiblingAsset(content)
    }

    private func resolvedFolder() async throws -> CompanionHTMLSiblingFolder {
        if let folder { return try await folder.value }
        guard !retired else { throw CancellationError() }
        let task = Task { [source] in
            guard case .file(let real, _, _, _) = try await source.resolve(source.document),
                  let folder = CompanionHTMLSiblingFolder(document: real, windows: source.windows) else { throw CompanionHTMLSiblingError.refused }
            return folder
        }
        folder = task
        do { return try await task.value }
        catch {
            // A dropped connection shouldn't break every later picture on the page.
            if folder == task { folder = nil }
            throw error
        }
    }

    private func finish(_ relative: String, token: UUID, result: Result<CompanionHTMLSiblingAsset, any Error>) {
        running -= 1
        var result = result
        if case .success(let asset) = result {
            // A card's total is exact; an opened page may finish the read that reaches its budget.
            if scope == .stylesheetsOnly, asset.bytes.count > bytesLeft { result = .failure(CompanionHTMLSiblingError.limit) }
            else { bytesLeft -= asset.bytes.count }
        }
        if !retired, pending[relative]?.token == token, let done = pending.removeValue(forKey: relative) {
            if case .success(let asset) = result { remember(asset, for: relative) }
            for waiter in done.waiters.values { waiter(result) }
        }
        startReads()
    }

    private func remember(_ asset: CompanionHTMLSiblingAsset, for relative: String) {
        guard asset.bytes.count <= cacheLimit else { return }
        cache[relative] = asset; cacheOrder.append(relative); cachedBytes += asset.bytes.count
        while cachedBytes > cacheLimit, let oldest = cacheOrder.first {
            cacheOrder.removeFirst()
            cachedBytes -= cache.removeValue(forKey: oldest)?.bytes.count ?? 0
        }
    }
}

/// Stylesheets fetched and checked before a chat card renders. The card's page can only be answered from these,
/// so nothing it contains can make the desktop read anything more.
nonisolated struct CompanionHTMLStylesheets: Equatable, Sendable {
    private(set) var assets: [String: CompanionHTMLSiblingAsset] = [:]
    /// A file didn't arrive in time or the connection failed, so a later try may do better.
    private(set) var isIncomplete = false

    init() {}

    @MainActor static func load(_ paths: [String], from source: CompanionHTMLSiblingSource,
                                within limit: Duration = CompanionHTMLSiblingLimits.stylesheetWait) async -> Self {
        let loader = CompanionHTMLSiblingLoader(stylesheetsFrom: source)
        defer { loader.retire() }
        var sheets = Self()
        let wanted = Set(paths.prefix(CompanionHTMLSiblingLimits.stylesheets))
        var waiting = wanted.count
        for path in paths where wanted.contains(path) {
            loader.load(path, id: UUID()) { result in
                waiting -= 1
                switch result {
                case .success(let asset): sheets.assets[path] = asset
                case .failure(let error): if !(error is CompanionHTMLSiblingError || error is CompanionLinkError) { sheets.isIncomplete = true }
                }
            }
        }
        // Polled: cancelling this task has no callback into the loader.
        let deadline = ContinuousClock.now.advanced(by: limit)
        while waiting > 0, !Task.isCancelled, ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(20)) } catch { break }
        }
        if waiting > 0 { sheets.isIncomplete = true }
        return sheets
    }
}
