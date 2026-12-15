import Foundation
import Dispatch
import Testing
import AnnexTestSupport
import ClubhouseTransport

@Suite struct AnnexContractFixtureCacheTests {
    private enum LoadError: Error { case unrelatedFileWasBlocked }
    private final class Loads: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func record() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    @Test func concurrentReadersDecodeOnceAndScenarioEditsKeepTheirOwnNestedValues() async throws {
        let loads = Loads()
        let original: AnnexJSON = .object(["rows": .array([.object(["answer": .string("recorded")])])])
        let cache = AnnexContractFixtureCache { _ in loads.record(); return original }
        let url = URL(fileURLWithPath: "/immutable-fixture.json")
        try await withThrowingTaskGroup(of: AnnexJSON.self) { group in
            for _ in 0..<48 { group.addTask { try cache.json(at: url) } }
            for try await value in group { #expect(value == original) }
        }
        #expect(loads.value == 1)
        var scenario = try cache.json(at: url)
        if case .object(var root) = scenario, case .array(var rows)? = root["rows"],
           case .object(var row) = rows[0] {
            row["answer"] = .string("scenario override")
            rows[0] = .object(row); root["rows"] = .array(rows); scenario = .object(root)
        } else { Issue.record("The nested scenario fixture must be editable") }
        #expect(scenario != original)
        #expect(try cache.json(at: url) == original)
        #expect(loads.value == 1)
        let other = URL(fileURLWithPath: "/another-fixture.json")
        #expect(try cache.json(at: other) == original)
        #expect(loads.value == 2, "Different fixture files each decode once")
    }

    @Test func aFirstReadDoesNotBlockDecodingAnotherFixture() async throws {
        let firstEntered = DispatchSemaphore(value: 0), secondEntered = DispatchSemaphore(value: 0)
        let cache = AnnexContractFixtureCache { url in
            if url.lastPathComponent == "first.json" {
                firstEntered.signal()
                guard secondEntered.wait(timeout: .now() + 5) == .success else {
                    throw LoadError.unrelatedFileWasBlocked
                }
            } else { secondEntered.signal() }
            return .string(url.lastPathComponent)
        }
        let result = AsyncThrowingStream<AnnexJSON, Error>.makeStream()
        let group = DispatchGroup()
        for name in ["first.json", "second.json"] {
            group.enter()
            // Both sources are admitted before awaiting results; the held load cannot block the cooperative pool.
            DispatchQueue(label: "fixture-cache-\(name)").async {
                defer { group.leave() }
                if name == "second.json", firstEntered.wait(timeout: .now() + 5) != .success {
                    result.continuation.finish(throwing: LoadError.unrelatedFileWasBlocked)
                    return
                }
                do { result.continuation.yield(try cache.json(at: URL(fileURLWithPath: "/\(name)"))) }
                catch { result.continuation.finish(throwing: error) }
            }
        }
        group.notify(queue: .global()) { result.continuation.finish() }
        var values: [AnnexJSON] = []
        for try await value in result.stream { values.append(value) }
        #expect(values.count == 2)
        #expect(values.contains(.string("first.json")) && values.contains(.string("second.json")))
    }
}
