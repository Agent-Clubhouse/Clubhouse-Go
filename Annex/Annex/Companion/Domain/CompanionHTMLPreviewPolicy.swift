import Foundation

/// iOS mapping: desktop docs/html-preview-policy.md at b515840c; the phone renders local HTML in isolation.
nonisolated enum CompanionHTMLPreviewPolicy {
    static let maximumSourceBytes = 512 * 1024
    static let watchdogSeconds: Double = 5
    static let scheme = "clubhouse-html-preview"
    static var enabled: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("--companion-preview") && ProcessInfo.processInfo.arguments.contains("--companion-preview-html-sandbox")
        #else
        true
        #endif
    }
    static func isHTML(_ content: CompanionContent) -> Bool {
        content.kind == "text" && ["html", "htm"].contains((content.name as NSString).pathExtension.lowercased())
    }
    /// The preview never loads remote content; people leave the sandbox for the browser instead. Nothing can turn it on.
    static let csp = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; font-src data: blob:; media-src data: blob:; connect-src 'none'; frame-src 'none'; child-src 'none'; worker-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'; sandbox allow-scripts"
    /// With siblings, these resources may also come from this page's throwaway origin, which the app answers itself.
    static func csp(siblings origin: CompanionHTMLSiblingOrigin?) -> String {
        guard let origin else { return csp }
        return csp.components(separatedBy: "; ").map { directive in
            ["script-src ", "style-src ", "img-src ", "font-src ", "media-src "].contains(where: directive.hasPrefix) ? directive + " " + origin.value : directive
        }.joined(separator: "; ")
    }
    /// Chat cards render without a tap, so they get no scripts at all and, at most, stylesheets the app already fetched and checked.
    /// `script-src 'none'` and the web view's own setting refuse scripts either way. A self-contained page keeps the sandbox's
    /// `allow-scripts` only because WebKit otherwise collapses the space of every `<canvas>`; a page with sibling files does not.
    static func thumbnailCSP(stylesheets origin: CompanionHTMLSiblingOrigin?) -> String {
        let styles = ["style-src 'unsafe-inline'", origin?.value].compactMap { $0 }.joined(separator: " ")
        return "default-src 'none'; script-src 'none'; \(styles); img-src data: blob:; font-src data: blob:; media-src data: blob:; connect-src 'none'; frame-src 'none'; child-src 'none'; worker-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'; sandbox\(origin == nil ? " allow-scripts" : "")"
    }
    /// These are ordinary content rules, not a claim of OS-level denial for WebRTC.
    static func rules(documentURL: URL, siblings origin: CompanionHTMLSiblingOrigin? = nil, scope: CompanionHTMLSiblingScope = .foreground) throws -> String {
        var rules: [[String: Any]] = [["trigger": ["url-filter": ".*"], "action": ["type": "block"]]]
        func allow(_ pattern: String) { rules.append(["trigger": ["url-filter": pattern], "action": ["type": "ignore-previous-rules"]]) }
        allow("^" + NSRegularExpression.escapedPattern(for: documentURL.absoluteString) + "$")
        // Embedded data is allowed by the shared policy, never local/relative files.
        // WebKit's content-rule regex dialect rejects alternation; use separate rules.
        for scheme in ["data", "blob"] {
            rules.append(["trigger": ["url-filter": "^" + scheme + ":", "resource-type": ["image", "font", "media"]], "action": ["type": "ignore-previous-rules"]])
        }
        if let origin {
            rules.append(["trigger": ["url-filter": "^" + NSRegularExpression.escapedPattern(for: origin.folderURL),
                                      "resource-type": scope.resourceTypes], "action": ["type": "ignore-previous-rules"]])
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: rules), as: UTF8.self)
    }
    /// The page's CSP sandbox drops `target="_blank"` links before the app hears of them. On a person's own click, aim the
    /// link at this page instead, where the app cancels it and may open the file itself. Runs in its own world, without a bridge.
    static let retargetTappedLinks = #"""
    addEventListener('click', event => {
      if (!event.isTrusted) return;
      const link = event.composedPath().find(node => node instanceof Element && node.matches('a[href], area[href]'));
      if (link) link.setAttribute('target', '_self');
    }, true);
    """#
    /// Installed at document start in every frame, in the page world, with no app/IPC bridge.
    static let disableRealtime = #"""
    (() => {
      const deny = (object, name) => {
        Object.defineProperty(object, name, {value: undefined, writable: false, configurable: false});
      };
      for (const name of Object.getOwnPropertyNames(globalThis).filter(name => /^(RTC|webkitRTC|mozRTC)/.test(name))) deny(globalThis, name);
      for (const name of ['RTCPeerConnection','webkitRTCPeerConnection','mozRTCPeerConnection','RTCDataChannel','WebTransport','Worker','SharedWorker']) {
        if (!Object.getOwnPropertyDescriptor(globalThis, name) || Object.getOwnPropertyDescriptor(globalThis, name).configurable) deny(globalThis, name);
      }
      for (const name of ['mediaDevices','getUserMedia','webkitGetUserMedia','mozGetUserMedia','getDisplayMedia','sendBeacon']) deny(navigator, name);
      Object.defineProperty(globalThis, '__clubhousePreviewRealtimeDisabled', {value: true, writable: false, configurable: false});
    })();
    """#

    /// Where a raw-text element's closing tag starts, or nil when it never closes. Scans the existing buffer once:
    /// rebuilding the remaining String for each short body would copy a quadratic amount of hostile input.
    fileprivate static func rawEnd(of tag: String, in bytes: [UInt8], from index: Int) -> Int? {
        let closing = Array(("</" + tag).utf8)
        var end = index
        while end + closing.count <= bytes.count {
            let matched = closing.indices.allSatisfy { offset in
                let byte = bytes[end + offset]
                return (byte >= 65 && byte <= 90 ? byte + 32 : byte) == closing[offset]
            }
            let next = end + closing.count
            if matched, next == bytes.count || [9, 10, 12, 13, 32, 47, 62].contains(bytes[next]) { return end }
            end += 1
        }
        return nil
    }

    /// Filter policy/identity overrides as data while preserving raw script/style bodies.
    /// Every `<meta>` is dropped; only an allowlisted `color-scheme` comes back, rewritten by the app.
    /// `fixedScale` keeps a page that lost its images or scripts from being zoomed out to fit stray overflow.
    static func document(_ source: String, fixedScale: Bool = false) throws -> Data {
        guard source.utf8.count <= maximumSourceBytes else { throw CompanionStructuredPreviewError.limit }
        let bytes = Array(source.utf8)
        var output: [UInt8] = [], index = 0, rawTag: String?, suppressRaw = false, suppressClosing = false
        while index < bytes.count {
            if let raw = rawTag {
                guard let end = rawEnd(of: raw, in: bytes, from: index) else { if !suppressRaw { output.append(contentsOf: bytes[index...]) }; break }
                if !suppressRaw { output.append(contentsOf: bytes[index..<end]) }
                index = end; rawTag = nil; suppressClosing = suppressRaw; suppressRaw = false
            }
            guard index < bytes.count else { break }
            if bytes[index] != 60 { output.append(bytes[index]); index += 1; continue }
            let start = index
            var quote: UInt8?
            index += 1
            while index < bytes.count {
                let byte = bytes[index]
                if let current = quote { if byte == current { quote = nil } }
                else if byte == 34 || byte == 39 { quote = byte }
                else if byte == 62 { index += 1; break }
                index += 1
            }
            let token = String(decoding: bytes[start..<index], as: UTF8.self)
            let lower = token.lowercased()
            let name = lower.dropFirst().drop(while: { $0.isWhitespace }).prefix(while: { $0.isLetter || $0 == "/" })
            if suppressClosing { suppressClosing = false; continue }
            if name == "base" || name == "meta" { continue }
            if name == "link", ["dns-prefetch", "preconnect", "prefetch", "prerender", "modulepreload"].contains(where: { lower.contains($0) }) { continue }
            if name == "script", lower.contains("speculationrules") { rawTag = "script"; suppressRaw = true; continue }
            output.append(contentsOf: bytes[start..<index])
            if name == "script" || name == "style" { rawTag = String(name) }
        }
        let scheme = CompanionHTMLThumbnailMetadata(source).colorScheme.map { "<meta name=\"color-scheme\" content=\"\($0.rawValue)\">" } ?? ""
        let scale = fixedScale ? ",minimum-scale=1" : ""
        return Data("<!doctype html><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\(scale)\">\(scheme)<style>img,canvas{max-width:100% !important}</style>".utf8) + Data(output)
    }
}

/// What a chat card may learn from a page's source without running it. One linear pass over at most
/// `maximumSourceBytes`; every value is allowlisted or cleaned, and nothing here grants a page any access.
nonisolated struct CompanionHTMLThumbnailMetadata: Equatable, Sendable {
    nonisolated enum ColorScheme: String, CaseIterable, Sendable {
        case dark, light, darkLight = "dark light", lightDark = "light dark", onlyDark = "only dark", onlyLight = "only light"
        init?(content: String) {
            self.init(rawValue: content.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " "))
        }
        /// How the page looks when the app itself is light or dark.
        func isDark(inDarkMode dark: Bool) -> Bool {
            switch self {
            case .dark, .onlyDark: true
            case .light, .onlyLight: false
            case .darkLight, .lightDark: dark
            }
        }
    }
    /// `#RGB` or `#RRGGBB` only.
    nonisolated struct ThemeColor: Equatable, Sendable {
        let red: UInt8, green: UInt8, blue: UInt8
        init?(_ text: String) {
            let bytes = Array(text.utf8)
            guard bytes.first == UInt8(ascii: "#"), bytes.count == 4 || bytes.count == 7 else { return nil }
            var digits: [UInt8] = []
            for byte in bytes.dropFirst() {
                guard let digit = Character(UnicodeScalar(byte)).hexDigitValue else { return nil }
                digits.append(UInt8(digit))
            }
            if digits.count == 3 { digits = digits.flatMap { [$0, $0] } }
            red = digits[0] << 4 | digits[1]; green = digits[2] << 4 | digits[3]; blue = digits[4] << 4 | digits[5]
        }
        /// Whether white text reads better than black on it (WCAG relative luminance).
        var isDark: Bool {
            func linear(_ value: UInt8) -> Double {
                let part = Double(value) / 255
                return part <= 0.04045 ? part / 12.92 : pow((part + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue) < 0.179
        }
    }
    static let titleLength = 80

    private(set) var title: String?
    private(set) var colorScheme: ColorScheme?
    private var anyThemeColor: ThemeColor?, lightThemeColor: ThemeColor?, darkThemeColor: ThemeColor?
    /// A `<style>` with at least one rule, so the page brings its own look.
    private(set) var hasInlineStyle = false
    /// Paths of linked `.css` files beside the page, in order and without repeats.
    private(set) var localStylesheets: [String] = []
    /// A linked stylesheet a card never loads: remote, outside the page's folder, or not a `.css` file.
    private(set) var hasUnavailableStylesheet = false
    private(set) var hasScript = false
    private(set) var hasExternalScript = false
    /// No text, picture or control without scripts, such as `<div id="root"></div>`.
    private(set) var isBodyEmpty = true

    func themeColor(dark: Bool) -> ThemeColor? { (dark ? darkThemeColor : lightThemeColor) ?? anyThemeColor }

    /// The page would show only as raw unstyled text, or as nothing at all.
    func needsFallback(loadedStylesheets: Int) -> Bool {
        guard !hasInlineStyle else { return false }
        if isBodyEmpty && hasScript { return true }
        return loadedStylesheets == 0 && (hasUnavailableStylesheet || !localStylesheets.isEmpty || hasExternalScript)
    }

    init(_ source: String) {
        guard source.utf8.count <= CompanionHTMLPreviewPolicy.maximumSourceBytes else { return }
        let bytes = Array(source.utf8)
        let origin = CompanionHTMLSiblingOrigin()
        var index = 0, templates = 0, noscripts = 0, vectors = 0
        func find(_ text: StaticString, from start: Int) -> Int? {
            text.withUTF8Buffer { wanted in
                var at = start
                while at + wanted.count <= bytes.count {
                    if wanted.indices.allSatisfy({ bytes[at + $0] == wanted[$0] }) { return at }
                    at += 1
                }
                return nil
            }
        }
        while index < bytes.count {
            guard bytes[index] == UInt8(ascii: "<"), index + 1 < bytes.count else {
                if templates == 0, noscripts == 0, !Self.isSpace(bytes[index]) { isBodyEmpty = false }
                index += 1; continue
            }
            let next = bytes[index + 1]
            if next == UInt8(ascii: "!"), index + 3 < bytes.count, bytes[index + 2] == UInt8(ascii: "-"), bytes[index + 3] == UInt8(ascii: "-") {
                guard let end = find("-->", from: index + 2) else { return }
                index = end + 3; continue
            }
            let closing = next == UInt8(ascii: "/")
            let nameStart = index + (closing ? 2 : 1)
            guard nameStart < bytes.count, Self.isLetter(bytes[nameStart]) else {
                // `<!doctype>`, `<?xml?>` and `</ >` are not content; a lone `<` is text.
                if closing || next == UInt8(ascii: "!") || next == UInt8(ascii: "?") {
                    guard let end = find(">", from: index) else { return }
                    index = end + 1
                } else {
                    if templates == 0, noscripts == 0 { isBodyEmpty = false }
                    index += 1
                }
                continue
            }
            guard let tag = Self.tag(in: bytes, from: nameStart) else { return }
            index = tag.end
            if closing {
                switch tag.name {
                case "template": templates = max(0, templates - 1)
                case "noscript": noscripts = max(0, noscripts - 1)
                case "svg": vectors = max(0, vectors - 1)
                default: break
                }
                continue
            }
            var body: Range<Int>?
            if Self.rawText.contains(tag.name) {
                let end = CompanionHTMLPreviewPolicy.rawEnd(of: tag.name, in: bytes, from: index)
                body = index..<(end ?? bytes.count); index = end ?? bytes.count
            }
            if tag.name == "template" { templates += 1; continue }
            guard templates == 0 else { continue }
            switch tag.name {
            case "noscript": noscripts += 1
            case "title":
                if title == nil, vectors == 0, let body { title = Self.title(bytes[body]) }
            case "meta":
                guard let content = tag.attributes["content"] else { break }
                switch tag.attributes["name"]?.lowercased() {
                case "color-scheme": if colorScheme == nil { colorScheme = ColorScheme(content: content) }
                case "theme-color":
                    guard let color = ThemeColor(content.trimmingCharacters(in: .whitespacesAndNewlines)) else { break }
                    let media = (tag.attributes["media"] ?? "").lowercased().filter { !$0.isWhitespace }
                    if media.isEmpty { anyThemeColor = anyThemeColor ?? color }
                    else if media == "(prefers-color-scheme:dark)" { darkThemeColor = darkThemeColor ?? color }
                    else if media == "(prefers-color-scheme:light)" { lightThemeColor = lightThemeColor ?? color }
                default: break
                }
            case "link":
                let kinds = (tag.attributes["rel"] ?? "").lowercased().split(whereSeparator: \.isWhitespace)
                guard kinds.contains("stylesheet"), !kinds.contains("alternate"), tag.attributes["media"]?.lowercased() != "print",
                      let href = tag.attributes["href"] else { break }
                let url = URL(string: href.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: origin.documentURL)?.absoluteURL
                if let url, let path = origin.relativePath(for: url), CompanionHTMLSiblingAsset.FileType(path) == .stylesheet {
                    // Reading stops at a few; a hostile list needs no more bookkeeping than that.
                    if localStylesheets.count < CompanionHTMLSiblingLimits.stylesheets, !localStylesheets.contains(path) { localStylesheets.append(path) }
                } else { hasUnavailableStylesheet = true }
            case "style":
                // A sheet of remote `@import`s has no rules of its own.
                if let body, bytes[body].contains(UInt8(ascii: "{")) { hasInlineStyle = true }
            case "script":
                guard tag.attributes["type"]?.lowercased().contains("json") != true else { break }
                hasScript = true
                if tag.attributes["src"] != nil { hasExternalScript = true }
            default:
                if tag.name == "svg", !tag.selfClosing { vectors += 1 }
                if noscripts == 0, Self.visible.contains(tag.name) { isBodyEmpty = false }
            }
        }
    }

    private static let rawText: Set<String> = ["script", "style", "title", "textarea", "xmp", "iframe", "noembed", "noframes"]
    private static let visible: Set<String> = ["img", "svg", "video", "input", "button", "textarea", "select", "hr", "progress", "meter", "xmp"]
    private static func isSpace(_ byte: UInt8) -> Bool { [9, 10, 12, 13, 32].contains(byte) }
    private static func isLetter(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (97...122).contains(byte) }

    private struct Tag {
        var name = ""
        var attributes: [String: String] = [:]
        var selfClosing = false
        var end = 0
    }
    /// Nil when the tag never ends. Quotes count only around a value, as in a browser, and the first of a repeated attribute wins.
    private static func tag(in bytes: [UInt8], from start: Int) -> Tag? {
        var tag = Tag(), index = start
        func run(while matches: (UInt8) -> Bool) -> Range<Int> {
            let from = index
            while index < bytes.count, matches(bytes[index]) { index += 1 }
            return from..<index
        }
        func text(_ range: Range<Int>) -> String { String(decoding: bytes[range], as: UTF8.self) }
        let slash = UInt8(ascii: "/"), end = UInt8(ascii: ">"), equals = UInt8(ascii: "=")
        let name = run { !isSpace($0) && $0 != slash && $0 != end }
        tag.name = name.count <= 32 ? text(name).lowercased() : ""
        let keeps = ["meta", "link", "script"].contains(tag.name)
        while true {
            let gap = run { isSpace($0) || $0 == slash }
            guard index < bytes.count else { return nil }
            if bytes[index] == end {
                tag.selfClosing = !gap.isEmpty && bytes[index - 1] == slash
                tag.end = index + 1
                return tag
            }
            let keyStart = index
            index += 1
            _ = run { !isSpace($0) && $0 != slash && $0 != end && $0 != equals }
            let key = keyStart..<index
            _ = run(while: isSpace)
            var value = index..<index
            if index < bytes.count, bytes[index] == equals {
                index += 1
                _ = run(while: isSpace)
                guard index < bytes.count else { return nil }
                let quote = bytes[index]
                if quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'") {
                    index += 1
                    value = run { $0 != quote }
                    guard index < bytes.count else { return nil }
                    index += 1
                } else { value = run { !isSpace($0) && $0 != end } }
            }
            guard keeps, key.count <= 16, value.count <= 4096, tag.attributes.count < 32 else { continue }
            let attribute = text(key).lowercased()
            if tag.attributes[attribute] == nil { tag.attributes[attribute] = decodeEntities(text(value)) }
        }
    }

    /// Plain single-line text: no markup, controls, or characters that reorder the text around them.
    private static func title(_ raw: ArraySlice<UInt8>) -> String? {
        let words = decodeEntities(String(decoding: raw.prefix(2048), as: UTF8.self)).split(whereSeparator: \.isWhitespace)
        let scalars = words.joined(separator: " ").unicodeScalars.filter { scalar in
            switch scalar.value {
            case 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFEFF, 0xFFFD: false
            default: scalar.properties.generalCategory != .control
            }
        }
        let text = String(String.UnicodeScalarView(scalars.prefix(titleLength * 4))).trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        return text.count <= titleLength ? text : text.prefix(titleLength - 1).trimmingCharacters(in: .whitespaces) + "…"
    }

    private static let entities = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "ndash": "–", "mdash": "—", "middot": "·", "hellip": "…"]
    /// Each `&` is decoded once, so `&amp;lt;` stays the text `&lt;`.
    private static func decodeEntities(_ text: String) -> String {
        guard text.utf8.contains(UInt8(ascii: "&")) else { return text }
        var output = "", rest = text[...]
        while let start = rest.firstIndex(of: "&") {
            output += rest[..<start]
            rest = rest[start...]
            let body = rest.dropFirst().prefix(10)
            guard let end = body.firstIndex(of: ";"), let decoded = entity(body[..<end]) else {
                output += "&"; rest = rest.dropFirst(); continue
            }
            output += decoded
            rest = rest[rest.index(after: end)...]
        }
        return output + rest
    }
    private static func entity(_ name: Substring) -> String? {
        if let known = entities[String(name)] { return known }
        guard name.first == "#" else { return nil }
        let digits = name.dropFirst()
        let value = digits.first == "x" || digits.first == "X" ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits)
        return value.flatMap(UnicodeScalar.init).map { String(Character($0)) }
    }
}
