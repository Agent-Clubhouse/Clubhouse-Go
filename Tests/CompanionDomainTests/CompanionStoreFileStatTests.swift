import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@Suite @MainActor struct CompanionStoreFileStatTests {
    private func fixture() async -> (CompanionStore, StatService, CompanionTarget) {
        let service = StatService()
        let store = CompanionStore(service: service)
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        let target = CompanionPreviewService.target
        await store.load(target)
        return (store, service, target)
    }

    @Test func returningToConversationReusesConfirmedAndMissingResults() async throws {
        let (store, service, target) = await fixture()
        let scope = try #require(store.fileStatScope(for: target))
        #expect(store.confirmedFilePaths(in: scope).isEmpty) // pending is plain text
        await store.requestFileStats(["sample.md", "missing.md"], in: scope)
        #expect(store.confirmedFilePaths(in: scope) == ["sample.md"])
        let requests = service.requests
        await store.requestFileStats(["sample.md", "missing.md"], in: scope)
        #expect(service.requests == requests) // no request/debounce on navigation return
        #expect(store.fileStatScope(for: target) == scope)
        store.shutdown()
    }

    @Test func batchesDeduplicateAndBoundMetadata() async throws {
        let (store, service, target) = await fixture()
        let scope = try #require(store.fileStatScope(for: target))
        let paths = (0..<2_010).map { "sample\($0).md" }
        await store.requestFileStats(paths + paths, in: scope)
        #expect(service.requests.count == 10)
        #expect(service.requests.allSatisfy { $0.count <= 200 && Set($0).count == $0.count })
        #expect(service.requests.flatMap { $0 }.count == 2_000)
        store.shutdown()
    }

    @Test(arguments: ["removal", "pairing", "epoch", "roots", "session"])
    func trustChangesInvalidateConfirmedAndInflightResults(_ change: String) async throws {
        let (store, service, target) = await fixture()
        let old = try #require(store.fileStatScope(for: target))
        await store.requestFileStats(["sample.md"], in: old)
        #expect(store.confirmedFilePaths(in: old) == ["sample.md"])
        switch change {
        case "removal":
            let hosts = store.hosts
            store.apply(.hosts([])); store.apply(.hosts(hosts))
        case "pairing": store.invalidateFileStatsForPairing(hostID: target.hostID)
        case "epoch":
            var hosts = store.hosts; hosts[0].controlEpoch = "new-epoch"
            store.apply(.hosts(hosts))
        case "roots": service.roots = .init(paths: ["/different"]); await store.load(target, force: true)
        default: service.sessionID = "different-session"; await store.load(target, force: true)
        }
        #expect(store.confirmedFilePaths(in: old).isEmpty)
        let count = service.requests.count
        await store.requestFileStats(["sample.md"], in: old)
        #expect(service.requests.count == count) // a retired view cannot revive its authority
        let fresh = try #require(store.fileStatScope(for: target))
        #expect(fresh != old)
        await store.requestFileStats(["sample.md"], in: fresh)
        #expect(service.requests.count == count + 1)
        store.shutdown()
    }

    @Test func archivedScopesAreSeparateAndBounded() async throws {
        let (store, _, target) = await fixture()
        let first = try #require(store.fileStatScope(for: target, roots: .init(paths: ["/a"]), sessionID: "a"))
        await store.requestFileStats(["sample.md"], in: first)
        let otherRoots = try #require(store.fileStatScope(for: target, roots: .init(paths: ["/b"]), sessionID: "a"))
        let otherSession = try #require(store.fileStatScope(for: target, roots: .init(paths: ["/a"]), sessionID: "b"))
        #expect(store.confirmedFilePaths(in: otherRoots).isEmpty)
        #expect(store.confirmedFilePaths(in: otherSession).isEmpty)
        for n in 0..<9 {
            let scope = try #require(store.fileStatScope(for: target, roots: .init(), sessionID: "archive\(n)"))
            await store.requestFileStats(["sample.md"], in: scope)
        }
        #expect(store.confirmedFilePaths(in: first).isEmpty) // global scope budget is eight
        store.shutdown()
    }

    @Test func canceledViewCannotPublishALateResponse() async throws {
        let (store, service, target) = await fixture()
        service.suspended = true
        let scope = try #require(store.fileStatScope(for: target))
        let request = Task { await store.requestFileStats(["sample.md"], in: scope) }
        while service.reply == nil { await Task.yield() }
        request.cancel()
        // Deliberately non-cooperative transport: cancellation must still reject this result.
        service.reply?.resume(returning: ["sample.md"]); service.reply = nil
        await request.value
        #expect(store.confirmedFilePaths(in: scope).isEmpty)
        service.suspended = false
        await store.requestFileStats(["sample.md"], in: scope)
        #expect(store.confirmedFilePaths(in: scope) == ["sample.md"])
        store.shutdown()
    }
}

@MainActor private final class StatService: CompanionService {
    var roots = CompanionContentRoots()
    var sessionID = "sample-session"
    var requests: [[String]] = []
    var suspended = false
    var reply: CheckedContinuation<Set<String>, Never>?
    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory { .init(items: [], sessionID: sessionID, contentRoots: roots) }
    func statFiles(_ paths: [String], target: CompanionTarget) async throws -> Set<String> {
        requests.append(paths)
        if suspended { return await withCheckedContinuation { reply = $0 } }
        return Set(paths.filter { $0 != "missing.md" })
    }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws {}
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {}
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
    func reconnect(hostID: String) async {}
}
