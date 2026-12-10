import Foundation
import Testing
@testable import CompanionDomain

struct CompanionApprovalTickTests {
    private let start = Date(timeIntervalSince1970: 1_000)
    private func approval(_ resolution: CompanionApproval.Resolution, deadline: Date?) -> CompanionApproval {
        var approval = CompanionApproval(id: "a", toolName: "Command", summary: "Run", options: [])
        approval.resolution = resolution; approval.deadline = deadline
        return approval
    }

    @Test func aPendingCardTicksEachSecondUntilTheFirstDatePastItsDeadline() {
        let dates = Array(approval(.pending, deadline: start + 2.5).cardTicks(from: start))
        #expect(dates == [start, start + 1, start + 2, start + 3])
        #expect(Array(approval(.pending, deadline: nil).cardTicks(from: start).prefix(100)).count == 100)
    }

    @Test(arguments: [CompanionApproval.Resolution.submitting, .allowed, .denied, .expired, .cancelled, .uncertain])
    func aSettledCardDoesNotTick(resolution: CompanionApproval.Resolution) {
        #expect(Array(approval(resolution, deadline: start + 60).cardTicks(from: start)) == [start])
    }

    @Test func anExpiredCardDoesNotTick() {
        #expect(Array(approval(.pending, deadline: start - 1).cardTicks(from: start)) == [start])
    }
}
