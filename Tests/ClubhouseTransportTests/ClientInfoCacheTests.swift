import Foundation
import Testing
@testable import ClubhouseTransport

private final class HeaderComputationCount: @unchecked Sendable {
    nonisolated deinit {}
    private let mutex = NSLock()
    private var value = 0
    func increment() { mutex.withLock { value += 1 } }
    var total: Int { mutex.withLock { value } }
}

@Test func portableClientInfoCacheComputesOnceAcrossConcurrentReaders() async {
    let cache = AnnexClientInfoLock(initialState: nil)
    let counter = HeaderComputationCount()
    let expected = "app=clubhouse-go; version=2; build=125; platform=ios; protocol=1"
    let headers = await withTaskGroup(of: String.self, returning: [String].self) { group in
        for _ in 0..<100 {
            group.addTask {
                AnnexClientInfo.cachedHeader(using: cache) {
                    counter.increment()
                    return AnnexClientInfo.header(version: "2", build: "125", isPad: false)
                }
            }
        }
        var values: [String] = []
        for await header in group { values.append(header) }
        return values
    }
    #expect(headers.count == 100)
    #expect(headers.allSatisfy { $0 == expected })
    #expect(counter.total == 1)
}
