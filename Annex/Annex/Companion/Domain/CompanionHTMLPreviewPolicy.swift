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
    /// With siblings, passive content may also come from this page's own throwaway origin, which the app answers itself.
    /// Scripts, frames and connections stay as closed as without.
    static func csp(siblings origin: CompanionHTMLSiblingOrigin?) -> String {
        guard let origin else { return csp }
        return csp.components(separatedBy: "; ").map { directive in
            ["style-src ", "img-src ", "font-src ", "media-src "].contains(where: directive.hasPrefix) ? directive + " " + origin.value : directive
        }.joined(separator: "; ")
    }
    /// These are ordinary content rules, not a claim of OS-level denial for WebRTC.
    static func rules(documentURL: URL, siblings origin: CompanionHTMLSiblingOrigin? = nil) throws -> String {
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
                                      "resource-type": ["image", "media", "font", "style-sheet"]], "action": ["type": "ignore-previous-rules"]])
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

    /// Filter policy/identity overrides as data while preserving raw script/style bodies.
    static func document(_ source: String) throws -> Data {
        guard source.utf8.count <= maximumSourceBytes else { throw CompanionStructuredPreviewError.limit }
        let bytes = Array(source.utf8)
        var output: [UInt8] = [], index = 0, rawTag: String?, suppressRaw = false, suppressClosing = false
        while index < bytes.count {
            if let raw = rawTag {
                // Scan the existing buffer once. Rebuilding the whole remaining String for
                // each short script/style body would copy a quadratic amount of hostile input.
                let closing = Array(("</" + raw).utf8)
                var end = index
                while end + closing.count <= bytes.count {
                    let matched = closing.indices.allSatisfy { offset in
                        let byte = bytes[end + offset]
                        return (byte >= 65 && byte <= 90 ? byte + 32 : byte) == closing[offset]
                    }
                    let next = end + closing.count
                    if matched, next == bytes.count || [9, 10, 12, 13, 32, 47, 62].contains(bytes[next]) { break }
                    end += 1
                }
                guard end + closing.count <= bytes.count else { if !suppressRaw { output.append(contentsOf: bytes[index...]) }; break }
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
        return Data("<!doctype html><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><style>img,canvas{max-width:100% !important}</style>".utf8) + Data(output)
    }
}
