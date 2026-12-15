import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Observation

/// iOS mapping: desktop docs/html-preview-policy.md at b515840c; the phone renders local HTML in isolation.
nonisolated enum CompanionHTMLPreviewPolicy {
    /// The phone policy keeps remote loads off; users explicitly leave the sandbox in the browser instead.
    /// No launch argument, remembered grant or caller parameter can enable remote loads.
    static let remoteContentEnabled = false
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
    static func csp(remote: Bool) -> String {
        let network = remote && remoteContentEnabled ? " http: https:" : ""
        return "default-src 'none'; script-src 'unsafe-inline'\(network); style-src 'unsafe-inline'\(network); img-src data: blob:\(network); font-src data: blob:\(network); media-src data: blob:; connect-src \(remote && remoteContentEnabled ? "http: https:" : "'none'"); frame-src 'none'; child-src 'none'; worker-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'; sandbox allow-scripts"
    }
    /// These are ordinary content rules, not a claim of OS-level denial for WebRTC.
    static func rules(remote: Bool, documentURL: URL) throws -> String {
        var rules: [[String: Any]] = [["trigger": ["url-filter": ".*"], "action": ["type": "block"]]]
        func allow(_ pattern: String) { rules.append(["trigger": ["url-filter": pattern], "action": ["type": "ignore-previous-rules"]]) }
        allow("^" + NSRegularExpression.escapedPattern(for: documentURL.absoluteString) + "$")
        // Embedded data is allowed by the shared policy, never local/relative files.
        // WebKit's content-rule regex dialect rejects alternation; use separate rules.
        for scheme in ["data", "blob"] {
            rules.append(["trigger": ["url-filter": "^" + scheme + ":", "resource-type": ["image", "font", "media"]], "action": ["type": "ignore-previous-rules"]])
        }
        if remote && remoteContentEnabled {
            rules.append(["trigger": ["url-filter": "^https?://", "resource-type": ["image", "style-sheet", "script", "font", "fetch"]], "action": ["type": "ignore-previous-rules"]])
            rules.append(["trigger": ["url-filter": ".*", "resource-type": ["websocket", "popup", "child-document", "ping", "csp-report", "other"]], "action": ["type": "block"]])
            for host in ["localhost", "127\\.", "0\\.", "10\\.", "192\\.168\\.", "169\\.254\\.", "172\\.1[6-9]\\.", "172\\.2[0-9]\\.", "172\\.3[01]\\.", "\\["] {
                for authority in ["^https?://", "^https?://[^/]*@"] {
                    rules.append(["trigger": ["url-filter": authority + host, "url-filter-is-case-sensitive": false], "action": ["type": "block"]])
                }
            }
            rules.append(["trigger": ["url-filter": ".*"], "action": ["type": "block-cookies"]])
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: rules), as: UTF8.self)
    }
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

nonisolated struct CompanionHTMLIdentity: Sendable, Equatable {
    let fileID: String?
    let projectID: String
    init(hostID: String, pairingScope: String, projectID: String, desktopPath: String?) {
        func hash(_ fields: [String]) -> String {
            let value = fields.map { "\($0.utf8.count):\($0)" }.joined()
            return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        self.projectID = hash(["project-v1", hostID, pairingScope, projectID])
        fileID = desktopPath.map { hash(["file-v1", hostID, pairingScope, projectID, $0]) }
    }
}

@Observable @MainActor final class CompanionHTMLConsentStore {
    enum Scope: String, Codable { case file, project }
    struct Grant: Codable, Equatable, Identifiable {
        let scope: Scope
        let identifier: String
        var id: String { scope.rawValue + ":" + identifier }
    }
    static let shared: CompanionHTMLConsentStore = {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--companion-preview") {
            let suite = "companion-preview-html"
            UserDefaults.standard.removePersistentDomain(forName: suite)
            return .init(defaults: UserDefaults(suiteName: suite)!)
        }
        #endif
        return .init(defaults: .standard)
    }()
    private let defaults: UserDefaults
    private(set) var grants: [Grant] = []
    private let key = "companion.htmlRemoteGrants.v1"
    init(defaults: UserDefaults) {
        self.defaults = defaults
        grants = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([Grant].self, from: $0) } ?? []
        grants = Array(grants.filter { $0.identifier.count == 64 && $0.identifier.allSatisfy(\.isHexDigit) }.prefix(200))
    }
    func permits(_ identity: CompanionHTMLIdentity) -> Bool {
        grants.contains { $0.scope == .file ? $0.identifier == identity.fileID : $0.identifier == identity.projectID }
    }
    func remember(_ identity: CompanionHTMLIdentity, scope: Scope) {
        guard let id = scope == .file ? identity.fileID : identity.projectID else { return }
        let grant = Grant(scope: scope, identifier: id)
        guard !grants.contains(grant), grants.count < 200 else { return }
        grants.append(grant); save()
    }
    func forget(_ grant: Grant) { grants.removeAll { $0 == grant }; save() }
    func revoke(_ identity: CompanionHTMLIdentity) {
        grants.removeAll { $0.scope == .file ? $0.identifier == identity.fileID : $0.identifier == identity.projectID }; save()
    }
    private func save() { defaults.set(try? JSONEncoder().encode(grants), forKey: key) }
}
