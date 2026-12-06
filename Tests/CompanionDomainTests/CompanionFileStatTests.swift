import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@Test func statCacheRequiresConfirmationAndDeduplicatesBoundedBatches() {
    var cache = CompanionFileStatCache()
    let generation = cache.begin()
    let paths = (0..<205).map { "file\($0).md" }
    let first = cache.nextBatch(paths + paths, generation: generation)
    #expect(first.count == 200 && Set(first).count == 200)
    #expect(!cache.isConfirmed("file0.md")) // pending stays text
    cache.complete(first, confirmed: ["file0.md"], generation: generation)
    #expect(cache.isConfirmed("file0.md"))
    #expect(!cache.isConfirmed("file1.md")) // not_found stays text
    let second = cache.nextBatch(paths, generation: generation)
    #expect(second == Array(paths.suffix(5)))
    cache.complete(second, confirmed: [], generation: generation) // unavailable is cached
    #expect(cache.nextBatch(paths, generation: generation).isEmpty)
}

@Test func canceledStatGenerationCannotPublishAndCanBeRequestedOnReturn() {
    var cache = CompanionFileStatCache()
    let old = cache.begin()
    let pending = cache.nextBatch(["sample.md"], generation: old)
    cache.cancel(generation: old)
    cache.complete(pending, confirmed: ["sample.md"], generation: old)
    #expect(!cache.isConfirmed("sample.md"))
    let fresh = cache.begin()
    #expect(cache.nextBatch(["sample.md"], generation: fresh) == ["sample.md"])
    cache.complete(["sample.md"], confirmed: ["sample.md"], generation: fresh)
    #expect(cache.isConfirmed("sample.md"))
    #expect(!CompanionFileStatCache().isConfirmed("sample.md")) // another conversation has no shared cache
}

@Test @MainActor func structuredNotFoundUsesExistingMissingFileMessage() {
    let missing = AnnexTransportError.rejected(status: 404, code: "not_found")
    let refused = AnnexTransportError.rejected(status: 404, code: "content_unavailable")
    let expected = CompanionLinkError.missing(hostName: "Sample desktop").localizedDescription
    #expect(CompanionLiveService.linkErrorMessage(missing, hostName: "Sample desktop") == expected)
    #expect(CompanionLiveService.contentErrorMessage(missing, reference: .file("sample.md"), hostName: "Sample desktop") == expected)
    #expect(CompanionLiveService.contentErrorMessage(refused, reference: .file("sample.md"), hostName: "Sample desktop") != expected)
}

@Test func sharedStatCapabilityRequiresLatestDeclaredRoute() throws {
    let capability = try ContractFixtures.body("capabilities.json").decode(AnnexCapabilities.self)
    #expect(capability.supportsChatStat)
    guard case .object(let fields) = try ContractFixtures.body("capabilities.json") else { Issue.record("Missing capability fields"); return }
    let variants: [AnnexJSON?] = [nil,
        .object(["version": .integer(0), "path": .string("/api/v1/mobile/agents/{agentId}/stat")]),
        .object(["version": .integer(1), "path": .string("/unknown/stat")])]
    for feature in variants {
        var value = fields; value["chatStat"] = feature
        let decoded = try AnnexJSON.object(value).decode(AnnexCapabilities.self)
        #expect(!decoded.supportsChatStat)
    }
}

@Test func sharedStatFixtureIsMetadataOnlyAndMarksMissingPaths() throws {
    let body = try ContractFixtures.json("chat-stat.json")["found"]?["response"]?["body"]
    #expect(body?["version"]?.int == 1)
    let rows = try #require(body?["paths"]).arrayValue
    let value = try #require(body)
    #expect(try CompanionFileStatResponse.confirmed(value, requested: ["docs/guide.md", "docs/old.md"]) == ["docs/guide.md"])
    #expect(try CompanionFileStatResponse.confirmed(value, requested: ["other.md"]).isEmpty)
    #expect(rows.count == 2)
    #expect(rows[0]["exists"] == .bool(true))
    #expect(rows[1]["exists"] == .bool(false))
    #expect(rows.allSatisfy { $0["bytes"] == nil && $0["text"] == nil })
}

@Test @MainActor func oldDesktopAndDisabledRichContentNeverStatOrOfferGuessChips() async throws {
    let store = CompanionStore(service: CompanionPreviewService())
    let target = CompanionPreviewService.target
    var hosts = CompanionPreviewService.hosts(now: .now)
    hosts[0].canStatFiles = false
    store.apply(.hosts(hosts))
    #expect(try await store.statFiles(["sample.md"], target: target).isEmpty)
    #expect(!CompanionContentReference.file("sample.md").statConfirmed(in: .init()))
    hosts[0].canStatFiles = true; hosts[0].richContentAvailable = false
    store.apply(.hosts(hosts))
    #expect(try await store.statFiles(["sample.md"], target: target).isEmpty)
    hosts[0].richContentAvailable = true
    store.apply(.hosts(hosts))
    #expect(try await store.statFiles(["sample.md"], target: target) == ["sample.md"])
}

@Test func statCacheBoundsItsConversationMetadataBudget() {
    var cache = CompanionFileStatCache()
    let generation = cache.begin()
    let paths = (0..<CompanionFileStatCache.capacity + 1).map { "sample\($0).md" }
    var attempted = 0
    while true {
        let batch = cache.nextBatch(paths, generation: generation)
        if batch.isEmpty { break }
        #expect(batch.count <= 200)
        attempted += batch.count
        cache.complete(batch, confirmed: [], generation: generation)
    }
    #expect(attempted == CompanionFileStatCache.capacity)
    #expect(!cache.isConfirmed(paths.last!))
}

@Test func malformedStatMetadataCannotAuthorizeFiles() {
    for value: AnnexJSON in [.object(["version": .integer(2), "paths": .array([])]),
        .object(["version": .integer(1), "paths": .string("invalid")]),
        .object(["version": .integer(1), "paths": .array(Array(repeating: .object(["path": .string("sample.md"), "exists": .bool(true)]), count: 201))])] {
        #expect(throws: AnnexTransportError.malformedResponse) {
            try CompanionFileStatResponse.confirmed(value, requested: ["sample.md"])
        }
    }
}

@Test func fileCompletionInvalidatesOnlyItsMissingAnswers() throws {
    var cache = CompanionFileStatCache()
    let generation = cache.begin()
    let paths = cache.nextBatch(["created.md", "unrelated.md", "confirmed.md"], generation: generation)
    cache.complete(paths, confirmed: ["confirmed.md"], generation: generation)
    let invalidated = cache.invalidateMissing(["created.md"])
    #expect(invalidated)
    let fresh = generation
    #expect(cache.isConfirmed("confirmed.md"))
    #expect(cache.hasAnswer("unrelated.md"))
    #expect(!cache.hasAnswer("created.md"))
    #expect(cache.nextBatch(paths, generation: fresh) == ["created.md"])
    let authority = cache.authority(for: ["created.md"])
    cache.complete(["created.md"], confirmed: [], generation: generation, authority: [:])
    cache.complete(["created.md"], confirmed: ["created.md"], generation: fresh, authority: authority)
    #expect(cache.isConfirmed("created.md"))
    let invalidatedConfirmed = cache.invalidateMissing(["confirmed.md"])
    #expect(!invalidatedConfirmed)
}

@Test func completedPathCannotPublishWithItsRetiredLookupToken() {
    var cache = CompanionFileStatCache()
    let generation = cache.begin()
    let first = cache.nextBatch(["written.md", "other.md"], generation: generation)
    let old = cache.authority(for: first)
    cache.invalidateMissing(["written.md"])
    cache.complete(first, confirmed: Set(first), generation: generation, authority: old)
    #expect(cache.isConfirmed("other.md"))
    #expect(!cache.isConfirmed("written.md"), "Even a positive stale result must not authorize the written path")
    let next = cache.nextBatch(first, generation: generation)
    #expect(next == ["written.md"])
    let current = cache.authority(for: next)
    cache.complete(first, confirmed: [], generation: generation, authority: old)
    cache.complete(next, confirmed: Set(next), generation: generation, authority: current)
    #expect(cache.isConfirmed("written.md") && cache.isConfirmed("other.md"))
}

@Test func provisionalMissingAnswersWaitForRecoveryWithoutRetryingOnRender() {
    var cache = CompanionFileStatCache()
    let generation = cache.begin()
    let paths = cache.nextBatch(["writing.md", "absent.md", "exists.md"], generation: generation)
    cache.complete(paths, confirmed: ["exists.md"], generation: generation, provisional: ["writing.md"])
    #expect(cache.hasAnswer("writing.md"))
    #expect(!cache.isConfirmed("writing.md"))
    let renderBatch = cache.nextBatch(paths, generation: generation)
    #expect(renderBatch.isEmpty, "Provisional must not mean a per-render retry")
    cache.invalidateProvisionalMissing()
    #expect(!cache.hasAnswer("writing.md"))
    #expect(cache.hasAnswer("absent.md"), "Unrelated missing answers remain durable")
    #expect(cache.isConfirmed("exists.md"))
    let recoveryBatch = cache.nextBatch(paths, generation: generation)
    #expect(recoveryBatch == ["writing.md"])
    cache.complete(recoveryBatch, confirmed: ["writing.md"], generation: generation)
    cache.invalidateProvisionalMissing()
    #expect(cache.isConfirmed("writing.md"))
}

@Test func authoritativeReplacementRetiresPendingAuthorityWithoutDiscardingAnswers() {
    var cache = CompanionFileStatCache()
    let generation = cache.begin()
    let durable = cache.nextBatch(["positive.md", "negative.md"], generation: generation)
    cache.complete(durable, confirmed: ["positive.md"], generation: generation)
    let paths = cache.nextBatch(["writing.md", "exists.md"], generation: generation)
    let authority = cache.authority(for: paths)
    cache.retirePendingForHistoryReplacement()
    cache.retirePendingForHistoryReplacement() // coalesce repeated replacements behind one held reply
    cache.complete(paths, confirmed: ["exists.md"], generation: generation, authority: authority)
    #expect(!cache.hasAnswer("writing.md"), "The old missing reply is no longer authoritative")
    #expect(cache.isConfirmed("exists.md"), "A retired positive reply is still authoritative good news")
    #expect(cache.isConfirmed("positive.md"))
    #expect(cache.hasAnswer("negative.md"))
    let next = cache.nextBatch(paths, generation: generation)
    #expect(next == ["writing.md"], "Only the retired missing reply is re-requested once")
    cache.complete(next, confirmed: Set(paths), generation: generation)
    #expect(cache.isConfirmed("writing.md") && cache.isConfirmed("exists.md"))
}

@Test @MainActor func fileStatReplacementDistinguishesStreamingAndProgressFromReplacedContent() {
    let message = CompanionTimelineItem.message(.init(id: "m", role: .assistant, text: "Original"))
    let appended = CompanionTimelineItem.message(.init(id: "m", role: .assistant, text: "Original and more"))
    let edited = CompanionTimelineItem.message(.init(id: "m", role: .assistant, text: "Replacement"))
    var tool = CompanionTool(id: "t", name: "Write", summary: "Working", output: nil, state: .running, images: [.file("a.md")])
    let original = CompanionTimelineItem.tool(tool)
    tool.summary = "More progress"
    #expect(!CompanionStore.replacesFileStatContent([message, original], with: [appended, .tool(tool)]))
    #expect(!CompanionStore.replacesFileStatContent([message], with: [message, original]))
    #expect(CompanionStore.replacesFileStatContent([message], with: [edited]))
    #expect(CompanionStore.replacesFileStatContent([message, original], with: [message]))
    tool.images = []
    #expect(!CompanionStore.replacesFileStatContent([original], with: [.tool(tool)]), "A retained tool's live output/references may change during progress")
}
