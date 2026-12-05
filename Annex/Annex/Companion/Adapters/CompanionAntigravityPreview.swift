import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

#if DEBUG
/// Fictional metadata for UI proof, reusing the ordinary preview chat and transport boundaries.
enum CompanionAntigravityPreview {
    static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("--companion-preview-antigravity") }
    static var terminal: Bool { ProcessInfo.processInfo.arguments.contains("--companion-preview-antigravity-terminal") }
    static func applying(to hosts: [CompanionHost], enabled: Bool = Self.enabled, terminal: Bool = Self.terminal) -> [CompanionHost] {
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
