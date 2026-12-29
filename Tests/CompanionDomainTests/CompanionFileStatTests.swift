import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@Test func fileStatKeysCompareTheEntireSpellingAndKeepTheSameHex() {
    let prefix = String(repeating: "folder/", count: 35)
    let spellings = ["", "\0", "a\0b", "é", "e\u{301}", "目录/🙂.txt",
                     prefix + "é", prefix + "e\u{301}", prefix + "e\u{301}\0"]
    let keys = spellings.map(CompanionRawPath.init)
    #expect(Set(keys).count == spellings.count)
    for (key, text) in zip(keys, spellings) {
        let independent = String(decoding: Array(text.utf8), as: UTF8.self)
        #expect(key.string.utf8.elementsEqual(text.utf8))
        #expect(Set([key]).contains(CompanionRawPath(independent)))
        #expect(key.hexKey == Data(text.utf8).lowercaseHex)
    }
}

#if canImport(Darwin)
@Test func fileStatKeysAgreeAcrossNativeAndBridgedStorage() throws {
    let prefix = String(repeating: "目录/🙂/", count: 20)
    let native = prefix + "cafe\u{301}.md"
    let bridged = NSString(string: native) as String
    try #require(native.isContiguousUTF8 && !bridged.isContiguousUTF8)
    let original = CompanionRawPath(native)
    let other = CompanionRawPath(bridged)
    #expect(other.string.isContiguousUTF8)
    #expect(Set([original, other]).count == 1)
    #expect(other.string.utf8.elementsEqual(native.utf8))
    #expect(original.hexKey == other.hexKey)

    let respelled = prefix + "café.md"
    var cache = CompanionFileStatCache()
    let token = cache.begin()
    let batch = cache.nextBatch([bridged, respelled], generation: token)
    #expect(batch.map { Array($0.utf8) } == [Array(native.utf8)])
    cache.complete(batch, confirmed: [native], generation: token)
    #expect(cache.isConfirmed(bridged))
    #expect(!cache.isConfirmed(respelled))
    let next = cache.nextBatch([respelled], generation: token)
    #expect(next.map { Array($0.utf8) } == [Array(respelled.utf8)])
}
#endif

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
    let expected = CompanionLinkError.missing(hostName: "Sample computer").localizedDescription
    #expect(CompanionLiveService.linkErrorMessage(missing, hostName: "Sample computer") == expected)
    #expect(CompanionLiveService.contentErrorMessage(missing, reference: .file("sample.md"), hostName: "Sample computer") == expected)
    #expect(CompanionLiveService.contentErrorMessage(refused, reference: .file("sample.md"), hostName: "Sample computer") != expected)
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

@Test @MainActor func noControlAndDisabledRichContentNeverStatOrOfferGuessChips() async throws {
    let store = CompanionStore(service: CompanionPreviewService())
    let target = CompanionPreviewService.target
    var hosts = CompanionPreviewService.hosts(now: .now)
    hosts[0].canControl = false
    store.apply(.hosts(hosts))
    #expect(try await store.statFiles(["sample.md"], target: target).isEmpty)
    #expect(!CompanionContentReference.file("sample.md").statConfirmed(in: .init()))
    hosts[0].canControl = true; hosts[0].richContentAvailable = false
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

@Test func aNewGenerationStalesMissesButKeepsConfirmedAnswers() {
    var cache = CompanionFileStatCache()
    let owner = cache.begin()
    let paths = cache.nextBatch(["created.md", "unrelated.md", "confirmed.md"], generation: owner, now: 0)
    cache.complete(paths, confirmed: ["confirmed.md"], generation: owner)
    cache.advanceRevision()
    #expect(cache.isConfirmed("confirmed.md"))
    #expect(!cache.hasAnswer("unrelated.md"), "Every live miss is generation-scoped, never durable")
    #expect(!cache.hasAnswer("created.md"))
    let next = cache.nextBatch(paths, generation: owner, now: 1)
    #expect(next == ["created.md", "unrelated.md"])
    cache.complete(next, confirmed: ["created.md"], generation: owner)
    let sameGeneration = cache.nextBatch(paths, generation: owner, now: 2)
    #expect(sameGeneration.isEmpty)
}

@Test func newLookupUUIDRejectsAReplayEvenWhenItsGenerationOwnerIsUnchanged() {
    var cache = CompanionFileStatCache()
    let owner = cache.begin()
    let paths = cache.nextBatch(["written.md", "other.md"], generation: owner, now: 0)
    let old = cache.authority(for: paths)
    cache.advanceRevision()
    cache.complete(paths, confirmed: ["other.md"], generation: owner, authority: old)
    #expect(cache.isConfirmed("other.md"), "A positive remains good news across generations")
    #expect(!cache.hasAnswer("written.md"), "A reply is stamped with its admission generation")
    let next = cache.nextBatch(paths, generation: owner, now: 1)
    #expect(next == ["written.md"])
    let current = cache.authority(for: next)
    cache.complete(paths, confirmed: Set(paths), generation: owner, authority: old)
    #expect(!cache.isConfirmed("written.md"), "An old UUID cannot answer a newer lookup")
    cache.complete(next, confirmed: Set(next), generation: owner, authority: current)
    #expect(cache.isConfirmed("written.md") && cache.isConfirmed("other.md"))
}

@Test func missingRepliesNeverScheduleRetriesAndAreRecheckedOncePerDemandGeneration() {
    var cache = CompanionFileStatCache()
    let owner = cache.begin()
    let firstRevision = cache.revision
    let paths = cache.nextBatch(["writing.md", "absent.md", "exists.md"], generation: owner, now: 0)
    cache.advanceRevision()
    cache.advanceRevision() // several invalidations can coalesce behind the existing request
    cache.complete(paths, confirmed: ["exists.md"], generation: owner)
    let originalDemand = cache.nextBatch(paths, generation: owner, revision: firstRevision, now: 1)
    #expect(originalDemand.isEmpty, "Reply handling cannot upgrade a demand to a newer generation")
    #expect(cache.isConfirmed("exists.md"))
    #expect(!cache.hasAnswer("writing.md"))
    let mountedDemand = cache.nextBatch(paths, generation: owner, now: 2)
    #expect(mountedDemand == ["writing.md", "absent.md"])
    cache.complete(mountedDemand, confirmed: ["writing.md"], generation: owner)
    let rerender = cache.nextBatch(paths, generation: owner, now: 3)
    #expect(rerender.isEmpty)
}

@Test func missingAdmissionIsLimitedToThreeAttemptsPerMinuteAcrossGenerations() {
    var cache = CompanionFileStatCache()
    let owner = cache.begin()
    for tick in 0..<10 {
        cache.advanceRevision()
        let next = cache.nextBatch(["missing.md"], generation: owner, now: Double(tick))
        #expect(next.count == (tick < 3 ? 1 : 0))
        cache.complete(next, confirmed: [], generation: owner)
    }
    let afterBackoff = cache.nextBatch(["missing.md"], generation: owner, now: 61)
    #expect(afterBackoff == ["missing.md"], "A mounted demand can retry after the bounded window")
    cache.complete(afterBackoff, confirmed: ["missing.md"], generation: owner)
    cache.advanceRevision()
    let durablePositive = cache.nextBatch(["missing.md"], generation: owner, now: 62)
    #expect(durablePositive.isEmpty)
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

@Test @MainActor func fileStatReplacementTrustsTheAppendWitnessAndStillReadsRewrites() {
    var reply = CompanionMessage(id: "m", role: .assistant, text: "Original")
    let before = CompanionTimelineItem.message(reply)
    reply.appendStreamingText(" and more")
    #expect(!CompanionStore.replacesFileStatContent([before], with: [.message(reply)]))
    // A chunk that completes a grapheme is still an append, though String.hasPrefix says otherwise.
    var accented = CompanionMessage(id: "m", role: .assistant, text: "e")
    let unaccented = CompanionTimelineItem.message(accented)
    accented.appendStreamingText("\u{301}")
    #expect(!CompanionStore.replacesFileStatContent([unaccented], with: [.message(accented)]))
    reply.text = "Rewritten"
    #expect(CompanionStore.replacesFileStatContent([before], with: [.message(reply)]))
    // Out-of-order copies of one stream are not an extension.
    #expect(CompanionStore.replacesFileStatContent([.message(accented)], with: [unaccented]))
}
