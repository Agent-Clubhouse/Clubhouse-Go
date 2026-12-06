import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// Snapshot only: VT control sequences are rendered, never sent back to the desktop.
struct CompanionAgentBufferPresentation: Sendable {
    let text: String
    let sequence: Int64?
    init(_ buffer: AnnexAgentBuffer) {
        var screen = CompanionTerminalScreen(cols: min(200, max(20, buffer.cols ?? 80)),
                                             rows: min(80, max(1, buffer.rows ?? 24)))
        screen.feed(buffer.text)
        text = screen.plainText()
        sequence = buffer.sequence
    }
}

extension CompanionAgent {
    var usesReadOnlyAgentBuffer: Bool { orchestrator == "antigravity-cli" && executionMode == "pty" }
}
