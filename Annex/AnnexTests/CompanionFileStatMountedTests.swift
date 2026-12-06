import XCTest
import SwiftUI
import ClubhouseTransport
@testable import ClubhouseGo

@MainActor final class CompanionFileStatMountedTests: XCTestCase {
    @MainActor private final class Service: CompanionService {
        // Fixture owns only Bool/Int values; off-main ARC has no teardown effect.
        nonisolated deinit {}
        var exists = false
        var reads = 0
        func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
        func history(for target: CompanionTarget) async throws -> CompanionHistory { .init(items: [], sessionID: "mounted") }
        func statFiles(_ paths: [String], target: CompanionTarget) async throws -> Set<String> {
            reads += 1; return exists ? Set(paths) : []
        }
        func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
        func cancel(_ target: CompanionTarget, clientCommandID: String) async throws {}
        func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {}
        func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
        func reconnect(hostID: String) async {}
    }
    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<800 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }
    func testMountedMissingChipRechecksAfterWriteCompletesWithoutRemounting() async throws {
        let service = Service(), target = CompanionPreviewService.target
        let store = CompanionStore(service: service)
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now))); await store.load(target)
        var tool = CompanionTool(id: "mounted-write", name: "Write", summary: "Working", output: nil, state: .running, images: [.file("mounted.md")])
        store.apply(.upsert(target, .tool(tool), sequence: nil))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        let host = UIHostingController(rootView: CompanionContentLinks(references: [.file("mounted.md")])
            .companionContentPreviews(store: store, target: target))
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.shutdown() }
        let scope = try XCTUnwrap(store.fileStatScope(for: target))
        let initialReadFinished = await eventually { service.reads == 1 && store.fileStatRequestsAreIdle(in: scope) }
        XCTAssertTrue(initialReadFinished)
        XCTAssertTrue(store.confirmedFilePaths(in: scope).isEmpty)
        // The original task has finished its missing read before the completion.
        // Keep the same host, scope and path: only the generation can restart it.
        service.exists = true; tool.state = .completed
        store.apply(.upsert(target, .tool(tool), sequence: nil))
        let confirmed = await eventually { store.confirmedFilePaths(in: scope).contains("mounted.md") }
        XCTAssertTrue(confirmed)
        XCTAssertEqual(service.reads, 2)
    }
}
