import Foundation
import Testing
@testable import CompanionDomain
#if canImport(CoreGraphics)
import CoreGraphics
#endif

// Voice indicator types shared by the Cosmic stage: cache, announcements, call-state mapping and picture sampling.

@Suite("Voice indicator cache") struct CompanionVoiceIndicatorCacheTests {
    @Test func lruIsBoundedAndReleasesOnEvictionAndUnmount() {
        var released: [String] = []
        let lru = CompanionVoiceLRU<String, String>(capacity: 2) { released.append($0) }
        _ = lru.value(for: "a") { "A" }
        _ = lru.value(for: "b") { "B" }
        _ = lru.value(for: "a") { Issue.record("rebuilt a cached value"); return "A2" }
        _ = lru.value(for: "c") { "C" }
        #expect(lru.count == 2)
        #expect(released == ["B"])  // least recently used
        lru.removeAll()
        #expect(lru.count == 0)
        #expect(Set(released) == ["A", "B", "C"])
    }

    @Test func boundedLRUValueTypeTracksPeekTouchEvictionAndBulkRemoval() {
        var lru = CompanionBoundedLRU<String, Int>(capacity: 2)
        #expect(lru.set(1, for: "a") == nil)
        #expect(lru.set(2, for: "b") == nil)
        #expect(lru.peek("a") == 1)
        #expect(lru.keys == ["a", "b"], "peek does not disturb LRU order")
        #expect(lru.value(for: "a") == 1)
        #expect(lru.keys == ["b", "a"])
        #expect(lru.set(3, for: "c") == 2)
        #expect(lru.values == ["a": 1, "c": 3])
        lru.removeValues(forKeys: ["a", "missing"])
        #expect(lru.keys == ["c"] && lru.values == ["c": 3])
        #expect(lru.removeAll() == [3] && lru.count == 0)
    }
}

@Suite("Voice indicator accessibility") struct CompanionVoiceIndicatorAccessibilityTests {
    @Test func announcesOnlyMeaningfulChanges() {
        var a = CompanionVoiceIndicatorAnnouncer()
        #expect(a.update(state: .think, muted: false, attention: false, name: "Ada") == nil)  // first value: the label covers it
        #expect(a.update(state: .think, muted: false, attention: false, name: "Ada") == nil)
        #expect(a.update(state: .listen, muted: false, attention: false, name: "Ada") == "Ada is listening")
        // Turn taking updates the label only.
        #expect(a.update(state: .speak, muted: false, attention: false, name: "Ada") == nil)
        #expect(a.update(state: .listen, muted: false, attention: false, name: "Ada") == nil)
        #expect(a.update(state: .listen, muted: true, attention: false, name: "Ada") == "Ada is listening, you're muted")
        #expect(a.update(state: .listen, muted: true, attention: true, name: "Ada") == "Ada is listening, you're muted, approval needed")
        #expect(a.update(state: .listen, muted: true, attention: true, name: "Ada") == nil)
    }

    @Test func labelsAreExplicitAboutMute() {
        #expect(CompanionVoiceIndicatorAnnouncer.label(.init(state: .speak, muted: true, attention: false), name: "Ada")
                == "Ada is speaking, you're muted")
        #expect(CompanionVoiceIndicatorAnnouncer.label(.init(state: .idle, muted: false, attention: true), name: "Ada")
                == "Ada is idle, approval needed")
    }
}

@Suite("Voice indicator adapter") struct CompanionVoiceIndicatorAdapterTests {
    @Test func mapsCallPhases() {
        var a = CompanionVoiceIndicatorAdapter()
        #expect(a.state(phase: .connecting, isStandby: false, isInterrupted: false, remoteLevel: 0, voiceLineInProgress: false, now: 0) == .think)
        #expect(a.state(phase: .reconnecting, isStandby: false, isInterrupted: false, remoteLevel: 0.5, voiceLineInProgress: false, now: 0) == .think)
        #expect(a.state(phase: .live, isStandby: true, isInterrupted: false, remoteLevel: 0.5, voiceLineInProgress: false, now: 0) == .idle)
        #expect(a.state(phase: .live, isStandby: false, isInterrupted: true, remoteLevel: 0.5, voiceLineInProgress: false, now: 0) == .idle)
        #expect(a.state(phase: .live, isStandby: false, isInterrupted: false, remoteLevel: 0, voiceLineInProgress: false, now: 0) == .listen)
        #expect(a.state(phase: .idle, isStandby: false, isInterrupted: false, remoteLevel: 0.5, voiceLineInProgress: true, now: 0) == .idle)
    }

    @Test func speakHoldsThroughWordGaps() {
        var a = CompanionVoiceIndicatorAdapter()
        func at(_ t: Double, _ level: Double) -> CompanionVoiceIndicatorState {
            a.state(phase: .live, isStandby: false, isInterrupted: false, remoteLevel: level, voiceLineInProgress: false, now: t)
        }
        #expect(at(0, 0.3) == .speak)
        #expect(at(0.2, 0) == .speak)
        #expect(at(0.5, 0) == .speak)
        #expect(at(0.81, 0) == .listen)
        #expect(at(1.0, 0) == .listen)
    }

    @Test func aPartialVoiceLineMeansSpeaking() {
        var a = CompanionVoiceIndicatorAdapter()
        #expect(a.state(phase: .live, isStandby: false, isInterrupted: false, remoteLevel: 0, voiceLineInProgress: true, now: 0) == .speak)
    }
}

#if canImport(CoreGraphics)
@Suite("Voice indicator picture sample") struct CompanionVoiceIndicatorPictureSampleTests {
    @Test func paletteSampleIsFortyEightSquareRGBA() throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(data: nil, width: 200, height: 120, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.4, blue: 0.8, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 120))
        let image = try #require(ctx.makeImage())
        let sample = try #require(CompanionCosmicV2Palette.paletteSample(image))
        #expect(sample.count == 48 * 48 * 4)
        #expect(Array(sample.prefix(4)) == [51, 102, 204, 255])
    }
}
#endif

@Suite("Voice badge cache regression") struct CompanionVoiceBadgeCacheRegressionTests {
    private actor Requests {
        var count = 0
        func fetch() -> CompanionIconStore.Response { count += 1; return .init(status: 404, contentType: "", data: Data()) }
    }
    @Test func badgeCacheMissNeverCallsRegisteredFetcher() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "voice-badge-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CompanionIconStore(directory: directory)
        let requests = Requests()
        await store.setFetcher(for: "desktop") { _, _ in await requests.fetch() }
        let icon = CompanionIconReference(host: "desktop", kind: .agent, id: "dispatcher", version: "v1")
        #expect(await store.cachedImage(for: icon, points: 120) == nil)
        #expect(await requests.count == 0)
        // Positive control: the registered fetcher is usable, so zero isn't an inert stub.
        _ = await store.image(for: icon, points: 48)
        #expect(await requests.count == 1)
    }
}
