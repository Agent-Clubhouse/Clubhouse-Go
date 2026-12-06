import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

#if DEBUG
/// Fictional metadata for UI proof, reusing the ordinary preview chat and transport boundaries.
@MainActor enum CompanionAntigravityPreview {
    static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("--companion-preview-antigravity") }
    static var terminal: Bool { ProcessInfo.processInfo.arguments.contains("--companion-preview-antigravity-terminal") }
    static func applying(to hosts: [CompanionHost]) -> [CompanionHost] {
        applying(to: hosts, enabled: enabled, terminal: terminal)
    }
    static func applying(to hosts: [CompanionHost], enabled: Bool, terminal: Bool) -> [CompanionHost] {
        guard enabled else { return hosts }
        return hosts.map { original in
            var host = original
            for project in host.projects.indices {
                for index in host.projects[project].agents.indices where host.projects[project].agents[index].id == CompanionPreviewService.target {
                    host.projects[project].agents[index].orchestrator = "antigravity-cli"
                    host.projects[project].agents[index].sessionHistory = .unsupported
                    host.projects[project].agents[index].executionMode = terminal ? "pty" : "chat"
                }
            }
            if !host.providers.contains(where: { $0.id == "antigravity-cli" }) {
                host.providers.append(.init(id: "antigravity-cli", name: "Antigravity CLI"))
            }
            return host
        }
    }
}
#endif

extension CompanionPreviewService {
    func sessions(for target: CompanionTarget) async throws -> [CompanionSessionSummary] {
        #if DEBUG
        if CompanionAntigravityPreview.enabled && target == Self.target {
            return [.init(id: "sample-chat-record", title: "Saved Clubhouse chat record", provider: "Antigravity CLI")]
        }
        #endif
        #if DEBUG && os(iOS)
        if ProcessInfo.processInfo.arguments.contains("--mobile-links-ui-testing") {
            return try await linkTapSessions(for: target)
        }
        #endif
        throw CompanionServiceError.unavailable("This desktop does not support conversation archives yet.")
    }
    func archive(for target: CompanionTarget, sessionID: String) throws -> any CompanionArchiveReading {
        #if DEBUG
        if CompanionAntigravityPreview.enabled && target == Self.target && sessionID == "sample-chat-record" {
            return CompanionArchiveReader(transport: CompanionAntigravityArchiveTransport(), target: target, sessionID: sessionID)
        }
        #endif
        #if DEBUG && os(iOS)
        if ProcessInfo.processInfo.arguments.contains("--mobile-links-ui-testing") {
            return try linkTapArchive(for: target, sessionID: sessionID)
        }
        #endif
        throw CompanionServiceError.unavailable("This desktop does not support conversation archives yet.")
    }
    func agentBuffer(for target: CompanionTarget) async throws -> AnnexAgentBuffer {
        #if DEBUG
        if CompanionAntigravityPreview.enabled && target == Self.target {
            var response = AnnexHTTPResponse(status: 200, data: Data("Sample Antigravity CLI output\r\n".utf8), contentType: "text/plain")
            response.outputSequence = 1; response.ptyColumns = 80; response.ptyRows = 24
            return try AnnexAgentBuffer(response: response)
        }
        #endif
        throw CompanionServiceError.unavailable("This desktop does not offer a CLI snapshot.")
    }
}

#if DEBUG
/// No socket, credentials, mutable owner or command path: only a fictional recorded chat page.
private actor CompanionAntigravityArchiveTransport: AnnexTransporting {
    func events() -> AsyncThrowingStream<AnnexTransportEvent, Error> { .init { $0.finish() } }
    func connect() {}
    func disconnect() {}
    func execute(_ command: AnnexCommand) throws -> AnnexCommandReceipt { throw AnnexTransportError.unsupportedCapability("sample-read-only") }
    func read(_ route: AnnexReadRoute) throws -> AnnexJSON {
        guard case .chatHistory(_, let session, _, _) = route, session == "sample-chat-record" else {
            throw AnnexTransportError.unsupportedCapability("sample-read-only")
        }
        return .object(["sessionId": .string("sample-chat-record"), "readOnly": .bool(true), "events": .array([
            .object(["sessionId": .string("sample-chat-record"), "seq": .integer(1), "type": .string("agent_message"),
                     "data": .object(["messageId": .string("sample-record-message"), "text": .string("Saved sample Antigravity chat.")])])
        ])])
    }
}
#endif
