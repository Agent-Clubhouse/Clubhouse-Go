import Foundation
import Testing
@testable import CompanionDomain
#if canImport(CoreGraphics)
import CoreGraphics
#endif

// Voice indicator shared pieces: PRNG, cache, meaningful-only announcements, call-state adapter, local picture reads.

@Suite("Voice indicator shared helpers") struct CompanionVoiceIndicatorSharedTests {
    @Test func mulberry32MatchesTheReference() {
        // First outputs of mulberry32(1208), computed with the reference's uint32 arithmetic.
        var r = CompanionMulberry32(seed: 1208)
        let first = (0..<3).map { _ in r.next() }
        #expect(first == [0.7955986962188035, 0.7954835763666779, 0.31505043315701187])
        var again = CompanionMulberry32(seed: 1208)
        #expect(first == (0..<3).map { _ in again.next() })
        #expect(first.allSatisfy { $0 >= 0 && $0 < 1 })
        var other = CompanionMulberry32(seed: 1209)
        #expect(other.next() != first[0])
    }

    @Test func lruIsBoundedAndReleasesOnEvictionAndUnmount() {
        var released: [String] = []
        let lru = CompanionVoiceLRU<String, String>(capacity: 2) { released.append($0) }
        _ = lru.value(for: "a") { "A" }
        _ = lru.value(for: "b") { "B" }
        _ = lru.value(for: "a") { Issue.record("re-extracted a cached palette"); return "A2" }
        _ = lru.value(for: "c") { "C" }
        #expect(lru.count == 2)
        #expect(released == ["B"])  // least recently used
        lru.removeAll()
        #expect(lru.count == 0)
        #expect(Set(released) == ["A", "B", "C"])
    }

#if canImport(CoreGraphics)
    @Test func paletteSampleIsFortyEightSquareRGBA() throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(data: nil, width: 200, height: 120, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.6, blue: 0.55, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 120))
        let image = try #require(ctx.makeImage())
        let sample = try #require(CompanionVoiceIndicatorRenderer.paletteSample(image))
        #expect(sample.count == 48 * 48 * 4)
        #expect(sample[3] == 255 && sample[1] > sample[0])
    }
#endif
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
        #expect(await CompanionVoiceIndicatorBadgeImage.load(icon: icon, points: 48, store: store) == nil)
        #expect(await requests.count == 0)
        // Positive control: the registered fetcher is usable, so zero isn't an inert stub.
        _ = await store.image(for: icon, points: 48)
        #expect(await requests.count == 1)
    }
}
