import Foundation
import Testing
@testable import CompanionDomain

/// Verifies #1263: the plain-VStack transcript window opens bounded to `CompanionTranscriptWindow.pageSize`
/// (48 vs legacy 150), stays bounded as a long turn appends entries while pinned, expands cleanly on
/// "Show earlier", and resolves out-of-window permission/jump targets across full history.
@Suite struct CompanionBoundedWindowTests {
    private func rows(_ count: Int) -> [CompanionTimelineRow] {
        (1...count).map { index in
            .item(.message(.init(id: "m-\(index)", role: index.isMultiple(of: 2) ? .assistant : .user,
                                 text: "Entry \(index) in a long conversation.")))
        }
    }

    @Test func pinnedWindowStaysBoundedAcrossLongTurnAppendsWithLegacyNegativeControl() {
        #expect(CompanionTranscriptWindow.pageSize == 48)
        let base = rows(550)

        // Default initial window prepares <= pageSize rows (vs legacy 150 negative control).
        let initial = CompanionTimelineWindow(rows: base, limit: CompanionTimelineWindow.pageSize, retaining: nil)
        let legacyControl = CompanionTimelineWindow(rows: base, limit: 150, retaining: nil)
        #expect(initial.preparedRowCount == 48)
        #expect(initial.entries.count == 48)
        #expect(initial.hiddenCount == 550 - 48)
        #expect(legacyControl.preparedRowCount == 150, "Negative control: legacy 150-entry window prepares >3x as many rows")

        // Appending 200 new entries during a long turn while pinned keeps the mounted window strictly bounded.
        var growing = base
        for extra in 551...750 {
            growing.append(.item(.message(.init(id: "m-\(extra)", role: .assistant, text: "Turn output \(extra)"))))
            let window = CompanionTimelineWindow(rows: growing, limit: CompanionTimelineWindow.pageSize, retaining: nil)
            #expect(window.preparedRowCount == 48)
            #expect(window.entries.count == 48)
            #expect(window.entries.last?.rowID == "message:m-\(extra)")
            #expect(window.hiddenCount == extra - 48)
        }
    }

    @Test func twoShowEarlierExpansionsAndOutOfWindowJumpResolveAccurately() throws {
        var history = rows(550)
        let oldApproval = CompanionApproval(id: "old-perm", toolName: "Bash", summary: "Run checks",
                                            title: "Approve old command", detail: nil, resolution: .pending, options: [])
        history.insert(.item(.approval(oldApproval)), at: 120)

        let page = CompanionTimelineWindow.pageSize
        let afterOneEarlier = CompanionTimelineWindow(rows: history, limit: page * 2, retaining: "message:m-510")
        let afterTwoEarlier = CompanionTimelineWindow(rows: history, limit: page * 3, retaining: "message:m-510")
        #expect(afterOneEarlier.entries.count == page * 2)
        #expect(afterTwoEarlier.entries.count == page * 3)
        #expect(afterTwoEarlier.entries.contains { $0.rowID == "message:m-510" })

        // Out-of-window permission target resolves across full history and opens a bounded page starting at it.
        let jumpID = try #require(CompanionTimelineWindow.jumpEntryID(for: "approval:old-perm", in: history))
        #expect(jumpID == "approval:old-perm")
        let jumped = try #require(CompanionTimelineWindow(rows: history, startingAt: jumpID, limit: page))
        #expect(jumped.entries.first?.id == jumpID)
        #expect(jumped.entries.count == page)
        #expect(jumped.hiddenCount == 120)
        #expect(jumped.laterCount == history.count - 120 - page)
    }
}
