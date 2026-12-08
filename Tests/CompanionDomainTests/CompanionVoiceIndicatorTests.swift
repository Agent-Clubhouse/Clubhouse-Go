import Foundation
import Testing
@testable import CompanionDomain
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(CoreGraphics)
import CoreGraphics
#endif

// Cosmic V1 voice indicator: contract invariants and the four mandatory port fixes (LOD stratify, explicit
// muted, real pixel edge, meaningful-only announcements).

private typealias C = CompanionVoiceIndicatorContract

private func input(_ state: CompanionVoiceIndicatorState, level: Double = 0, muted: Bool = false, reducedMotion: Bool = false,
                   approval: Bool = false, fallback: String = "#6366f1") -> CompanionVoiceIndicatorInput {
    .init(state: state, muted: muted, level: level, approvalPending: approval, reducedMotion: reducedMotion, fallbackColor: fallback)
}

private func run(_ engine: inout CompanionVoiceIndicatorEngine, _ i: CompanionVoiceIndicatorInput, seconds: Double, dt: Double = 1.0 / 60) {
    var t = 0.0
    while t < seconds - 1e-9 { engine.step(i, realDt: dt, visualDt: dt * (i.reducedMotion ? C.reducedMotionVisualScale : 1)); t += dt }
}

@Suite("Voice indicator contract") struct CompanionVoiceIndicatorContractTests {
    @Test func vendoredContractIsByteIdentical() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "docs/voice/VISUAL_CONTRACT.md")
        let data = try Data(contentsOf: url)
        #expect(data.count == C.byteCount)
        #if canImport(CryptoKit)
        let hex = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        #expect(hex == C.sha256)
        #endif
        #expect(String(decoding: data, as: UTF8.self).contains(C.version))
    }
}

@Suite("Voice indicator clock") struct CompanionVoiceIndicatorClockTests {
    @Test func firstFrameAnchorsWithoutAdvancing() {
        var clock = CompanionVoiceIndicatorClock()
        #expect(clock.tick(now: 100, reducedMotion: false) == nil)
        #expect(clock.realClock == 0)
    }

    @Test func stallsClampToMaximumRealDt() throws {
        var clock = CompanionVoiceIndicatorClock()
        _ = clock.tick(now: 0, reducedMotion: false)
        let tick = clock.tick(now: 5, reducedMotion: false)
        let dt = try #require(tick)
        #expect(dt.realDt == C.maximumRealDt)
        #expect(dt.visualDt == C.maximumRealDt)
    }

    @Test func reducedMotionThrottlesWithoutLosingElapsedTime() throws {
        var clock = CompanionVoiceIndicatorClock()
        _ = clock.tick(now: 0, reducedMotion: true)
        #expect(clock.tick(now: 0.04, reducedMotion: true) == nil)  // under 1/12 s: skipped
        #expect(clock.tick(now: 0.07, reducedMotion: true) == nil)
        let tick = clock.tick(now: 0.09, reducedMotion: true)
        let dt = try #require(tick)
        // The skipped frames didn't move lastTimestamp, so the full 0.09 s counts.
        #expect(abs(dt.realDt - 0.09) < 1e-12)
        #expect(abs(dt.visualDt - 0.09 * C.reducedMotionVisualScale) < 1e-12)
    }

    @Test func suspendResumesWithZeroCatchUp() throws {
        var clock = CompanionVoiceIndicatorClock()
        _ = clock.tick(now: 0, reducedMotion: false)
        _ = clock.tick(now: 0.1, reducedMotion: false)
        let before = clock.realClock
        clock.suspend()
        #expect(clock.tick(now: 600, reducedMotion: false) == nil)  // re-anchor, no catch-up
        #expect(clock.realClock == before)
        let tick = clock.tick(now: 600.016, reducedMotion: false)
        let dt = try #require(tick)
        #expect(abs(dt.realDt - 0.016) < 1e-9)
    }
}

@Suite("Voice indicator engine") struct CompanionVoiceIndicatorEngineTests {
    @Test func phasesIntegrateAndStayMonotonic() {
        var e = CompanionVoiceIndicatorEngine()
        var lastOrbit = e.orbitPhase, lastFluid = e.fluidPhase
        let script: [(CompanionVoiceIndicatorState, Double)] = [(.listen, 0.4), (.think, 0), (.speak, 1), (.idle, 0), (.speak, 0.2)]
        for (state, level) in script {
            for _ in 0..<60 {
                e.step(input(state, level: level), realDt: 1.0 / 60, visualDt: 1.0 / 60)
                #expect(e.orbitPhase > lastOrbit)
                #expect(e.fluidPhase > lastFluid)
                lastOrbit = e.orbitPhase; lastFluid = e.fluidPhase
            }
        }
    }

    @Test func phaseDeltaIsTheSameAtZeroAndTenMinutes() {
        // B1 invariant: a step's delta depends on rate × dt, never on elapsed time.
        var e = CompanionVoiceIndicatorEngine(initial: input(.think))
        let a0 = e.orbitPhase
        e.step(input(.think), realDt: 1.0 / 60, visualDt: 1.0 / 60)
        let early = e.orbitPhase - a0
        run(&e, input(.think), seconds: 600)
        let a1 = e.orbitPhase
        e.step(input(.think), realDt: 1.0 / 60, visualDt: 1.0 / 60)
        #expect(abs((e.orbitPhase - a1) - early) < 1e-9)
        #expect(abs(early - 1.15 / 60) < 1e-9)
    }

    @Test func stateWeightsCrossfadeWithTheContractTauAndRenormalize() {
        var e = CompanionVoiceIndicatorEngine(initial: input(.listen))
        e.step(input(.speak), realDt: C.stateTau, visualDt: C.stateTau)
        let k = 1 - exp(-1.0)
        #expect(abs(e.weights.speak - k) < 1e-9)
        #expect(abs(e.weights.sum - 1) < 1e-12)
    }

    @Test func envelopesUseAttackAndReleaseTaus() {
        var e = CompanionVoiceIndicatorEngine(initial: input(.speak))
        e.step(input(.speak, level: 1), realDt: C.envFastAttack, visualDt: C.envFastAttack)
        #expect(abs(e.envFast - (1 - exp(-1.0))) < 1e-9)
        #expect(abs(e.envSlow - (1 - exp(-C.envFastAttack / C.envSlowAttack))) < 1e-9)
        let peak = e.envFast
        e.step(input(.speak, level: 0), realDt: C.envFastRelease, visualDt: C.envFastRelease)
        #expect(abs(e.envFast - peak * exp(-1.0)) < 1e-9)
    }

    @Test func modifiersUseTheirTau() {
        var e = CompanionVoiceIndicatorEngine(initial: input(.listen))
        e.step(input(.listen, muted: true, reducedMotion: true, approval: true), realDt: C.modifierTau, visualDt: C.modifierTau)
        let k = 1 - exp(-1.0)
        #expect(abs(e.mutedWeight - k) < 1e-9)
        #expect(abs(e.approvalWeight - k) < 1e-9)
        #expect(abs(e.motionAmp - (1 + (C.reducedMotionVisualScale - 1) * k)) < 1e-9)
    }

    @Test(arguments: [CompanionVoiceIndicatorState.listen, .speak])
    func silenceHoldNeverChangesState(_ state: CompanionVoiceIndicatorState) {
        var e = CompanionVoiceIndicatorEngine(initial: input(state))
        run(&e, input(state, level: 0.01), seconds: 0.40)
        #expect(!e.inSilenceHold)
        run(&e, input(state, level: 0.01), seconds: 0.10)
        #expect(e.inSilenceHold)
        #expect(e.weights[state] > 0.999)
        #expect(e.bars.allSatisfy { $0 >= C.aliveFloor - 1e-9 })
        run(&e, input(state, level: 0.5), seconds: 1.0 / 60)
        #expect(!e.inSilenceHold)
    }

    @Test func mutedListenIsFlatAtTheFloorAndIgnoresLevel() {
        var e = CompanionVoiceIndicatorEngine(initial: input(.listen, muted: true))
        run(&e, input(.listen, level: 1, muted: true), seconds: 2)
        #expect(e.rawAmp == 0)
        #expect(e.envFast < 1e-6)
        #expect(e.bars.allSatisfy { abs($0 - C.aliveFloor) < 1e-6 })
        #expect(!e.inSilenceHold)  // the hold is for unmuted silence only
    }

    @Test func speakIsUnaffectedByLocalMute() {
        var muted = CompanionVoiceIndicatorEngine(initial: input(.speak, muted: true))
        var open = CompanionVoiceIndicatorEngine(initial: input(.speak))
        run(&muted, input(.speak, level: 0.8, muted: true), seconds: 1)
        run(&open, input(.speak, level: 0.8), seconds: 1)
        #expect(muted.envFast == open.envFast)
        #expect(muted.bars == open.bars)
        #expect(muted.orbitPhase == open.orbitPhase)
    }

    @Test func listenUsesInputLevelAndSpeakUsesOutputLevel() {
        var i = input(.listen, level: 0.9)
        i.inputLevel = 0.2; i.outputLevel = 0.7
        #expect(i.rawAmplitude == 0.2)
        i.state = .speak
        #expect(i.rawAmplitude == 0.7)
        i.state = .think
        #expect(i.rawAmplitude == 0)
    }

    @Test func peaksHoldThenDecay() {
        var e = CompanionVoiceIndicatorEngine(initial: input(.speak))
        run(&e, input(.speak, level: 1), seconds: 0.5)
        let peak = e.peaks[4]
        run(&e, input(.speak, level: 0), seconds: 0.1)
        #expect(e.peaks[4] > e.bars[4])
        #expect(e.peaks[4] < peak + 1e-9)
    }
}

@Suite("Voice indicator particles") struct CompanionVoiceIndicatorParticleTests {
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

    @Test func fieldIsDeterministicAndKeplerian() {
        let a = CompanionVoiceParticleField(), b = CompanionVoiceParticleField()
        #expect(a == b)
        #expect(a.particles.count == CompanionVoiceParticleField.maximumCount)
        for p in a.particles {
            let parallax = p.layer == .background ? 0.68 : p.layer == .foreground ? 1.24 : 1.0
            let base = 0.14 / pow(p.radius, 1.5) * parallax
            #expect(p.keplerK >= base * 0.85 - 1e-12 && p.keplerK <= base * 1.15 + 1e-12)
        }
    }

    @Test(arguments: [100.0, 140, 180, 260, 390])
    func lodKeepsEveryLayerInProportion(_ size: Double) {
        let field = CompanionVoiceParticleField()
        let budget = CompanionVoiceParticleField.budget(forSize: size)
        let active = field.activeIndices(budget: budget)
        #expect(abs(active.count - min(budget, field.particles.count)) <= 3)
        for (layer, members) in field.byLayer.enumerated() {
            let share = Double(members.count) / Double(field.particles.count)
            let kept = active.filter { field.particles[$0].layer.rawValue == layer }.count
            #expect(kept > 0)
            #expect(abs(Double(kept) / Double(active.count) - share) < 0.02)
        }
        // A prefix would have been ordered by generation; stratified LOD must not equal it at small sizes.
        if budget < field.particles.count {
            #expect(Set(active) != Set(0..<active.count))
        }
    }

    @Test func compactTierIsWithinTheContractRange() {
        #expect((320...500).contains(CompanionVoiceParticleField.budget(forSize: 120)))
        #expect((900...1_400).contains(CompanionVoiceParticleField.budget(forSize: 300)))
    }

    @Test func curlIsDivergenceFree() {
        // The discrete curl is exactly divergence-free under the same stencil (h = the contract's eps 0.04).
        let h = 0.04
        for (x, y, p) in [(0.1, 0.2, 0.0), (-0.7, 0.4, 3.1), (1.2, -0.9, 42.0)] {
            let (ux1, _) = CompanionVoiceParticleField.curl(x + h, y, p), (ux0, _) = CompanionVoiceParticleField.curl(x - h, y, p)
            let (_, vy1) = CompanionVoiceParticleField.curl(x, y + h, p), (_, vy0) = CompanionVoiceParticleField.curl(x, y - h, p)
            #expect(abs((ux1 - ux0) / (2 * h) + (vy1 - vy0) / (2 * h)) < 1e-9)
        }
    }
}

@Suite("Voice indicator palette") struct CompanionVoiceIndicatorPaletteTests {
    private func solid(_ r: UInt8, _ g: UInt8, _ b: UInt8, alpha: UInt8 = 255) -> [UInt8] {
        Array((0..<(48 * 48)).flatMap { _ in [r, g, b, alpha] })
    }

    @Test func cacheKeyHasAllFourDimensions() {
        #expect(CompanionVoiceIndicatorPalette.cacheKey(pictureKey: "h/agent/a@3", fallbackColor: "#112233", highContrast: true)
                == "h/agent/a@3|#112233|hc|cosmic-v1-1208")
        #expect(CompanionVoiceIndicatorPalette.cacheKey(pictureKey: nil, fallbackColor: "#112233", highContrast: false)
                == "none|#112233|std|cosmic-v1-1208")
    }

    @Test func achromaticPictureFallsBackToTheAgentColour() {
        let grey = CompanionVoiceIndicatorPalette.extract(rgba: solid(128, 128, 128), fallbackColor: "#e11d48", highContrast: false)
        #expect(grey.source == .agentColorFallback)
        let hue = grey.primary.hsl.h
        #expect(hue > 330 || hue < 15)
        let missing = CompanionVoiceIndicatorPalette.extract(rgba: nil, fallbackColor: "#e11d48", highContrast: false)
        #expect(missing == grey)
    }

    @Test func fallbackColourChangeChangesThePaletteUnderAMountedAchromaticPicture() {
        let a = CompanionVoiceIndicatorPalette.extract(rgba: solid(200, 200, 200), fallbackColor: "#e11d48", highContrast: false)
        let b = CompanionVoiceIndicatorPalette.extract(rgba: solid(200, 200, 200), fallbackColor: "#16a34a", highContrast: false)
        #expect(a.primary != b.primary)
        #expect(CompanionVoiceIndicatorPalette.cacheKey(pictureKey: "p", fallbackColor: "#e11d48", highContrast: false)
                != CompanionVoiceIndicatorPalette.cacheKey(pictureKey: "p", fallbackColor: "#16a34a", highContrast: false))
    }

    @Test func chromaticPictureDrivesThePrimaryHue() {
        let teal = CompanionVoiceIndicatorPalette.extract(rgba: solid(20, 160, 150), fallbackColor: "#e11d48", highContrast: false)
        #expect(teal.source == .picture)
        #expect(abs(teal.primary.hsl.h - CompanionVoiceRGB(r: 20 / 255, g: 160 / 255, b: 150 / 255).hsl.h) < 8)
    }

    @Test func transparentPixelsAreSkipped() {
        let clear = CompanionVoiceIndicatorPalette.extract(rgba: solid(20, 160, 150, alpha: 100), fallbackColor: "#e11d48", highContrast: false)
        #expect(clear.source == .agentColorFallback)
    }

    @Test(arguments: ["#1e3a8a", "#312e81", "#e11d48", "#16a34a", "#111111", "#f59e0b"])
    func primaryMeetsWCAGOnBlack(_ fallback: String) {
        let std = CompanionVoiceIndicatorPalette.extract(rgba: nil, fallbackColor: fallback, highContrast: false)
        let hc = CompanionVoiceIndicatorPalette.extract(rgba: nil, fallbackColor: fallback, highContrast: true)
        #expect(std.primary.contrastOnBlack >= 4.6)
        #expect(hc.primary.contrastOnBlack >= 7.0)
        #expect(std.attention.hex == C.attentionHex)
        #expect(std.attention.contrastOnBlack > 11)
        let deepL = std.deep.hsl.l, flareL = std.flare.hsl.l
        #expect(deepL >= 0.16 && deepL <= 0.22)
        #expect(flareL >= 0.88 && flareL <= 0.92)
    }

    @Test func secondaryUsesASecondClusterOrAnalogousHarmony() {
        var px = [UInt8]()
        for i in 0..<(48 * 48) { px += i % 2 == 0 ? [220, 40, 40, 255] : [40, 80, 220, 255] }
        let two = CompanionVoiceIndicatorPalette.extract(rgba: px, fallbackColor: "#888888", highContrast: false)
        let d = abs(two.primary.hsl.h - two.secondary.hsl.h)
        #expect(min(d, 360 - d) >= 45)
        let one = CompanionVoiceIndicatorPalette.extract(rgba: solid(20, 160, 150), fallbackColor: "#888888", highContrast: false)
        let d1 = abs(one.primary.hsl.h - one.secondary.hsl.h)
        #expect(abs(min(d1, 360 - d1) - 30) < 8)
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

    @Test func levelChangesNeverAnnounce() {
        var engine = CompanionVoiceIndicatorEngine(initial: input(.speak))
        var a = CompanionVoiceIndicatorAnnouncer()
        _ = a.update(state: .speak, muted: false, attention: false, name: "Ada")
        var announcements = 0
        for i in 0..<600 {
            engine.step(input(.speak, level: Double(i % 17) / 16), realDt: 1.0 / 60, visualDt: 1.0 / 60)
            if a.update(state: .speak, muted: false, attention: false, name: "Ada") != nil { announcements += 1 }
        }
        #expect(announcements == 0)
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
@Suite("Voice indicator pixels") struct CompanionVoiceIndicatorPixelTests {
    private func frame(size: Int, state: CompanionVoiceIndicatorState, level: Double, muted: Bool = false, approval: Bool = false,
                       hc: Bool = false) throws -> [UInt8] {
        var i = input(state, level: level, muted: muted, approval: approval)
        i.highContrast = hc
        var e = CompanionVoiceIndicatorEngine(initial: i)
        run(&e, i, seconds: 1.5)
        let palette = CompanionVoiceIndicatorPalette.extract(rgba: nil, fallbackColor: "#6366f1", highContrast: hc)
        let sprites = try #require(CompanionVoiceIndicatorSprites(palette: palette))
        return try #require(CompanionVoiceIndicatorRenderer.renderBitmap(size: size, engine: e, input: i,
                                                                        field: CompanionVoiceParticleField(), sprites: sprites))
    }

    /// Max alpha in an annulus [r0, r1) of normalized radius, measured from the real rendered pixels.
    private func maxAlpha(_ px: [UInt8], size: Int, from r0: Double, to r1: Double) -> UInt8 {
        let half = Double(size) / 2
        var m: UInt8 = 0
        for y in 0..<size {
            for x in 0..<size {
                let r = hypot(Double(x) + 0.5 - half, Double(y) + 0.5 - half) / half
                if r >= r0, r < r1 { m = max(m, px[(y * size + x) * 4 + 3]) }
            }
        }
        return m
    }

    @Test(arguments: [320, 390, 430])
    func peakSpeakIsFullyTransparentFromTheContainmentRadius(_ size: Int) throws {
        for approval in [false, true] {
            let px = try frame(size: size, state: .speak, level: 1, approval: approval)
            #expect(maxAlpha(px, size: size, from: C.containmentRadius, to: 10) == 0)
            // Corners and edges: no square glow.
            #expect(px[3] == 0 && px[(size - 1) * 4 + 3] == 0)
        }
    }

    @Test(arguments: [320, 390, 430])
    func edgeFadesSmoothlyRatherThanCropping(_ size: Int) throws {
        let px = try frame(size: size, state: .speak, level: 1)
        let inner = maxAlpha(px, size: size, from: 0.55, to: 0.65)
        let outer = maxAlpha(px, size: size, from: 0.82, to: 0.86)
        #expect(inner > 0)
        #expect(outer < inner / 2)
    }

    @Test(arguments: [96, 140, 220, 320])
    func mutedGlyphIsDrawnAtEverySize(_ size: Int) throws {
        let muted = try frame(size: size, state: .listen, level: 0.5, muted: true)
        let open = try frame(size: size, state: .listen, level: 0.5, muted: false)
        let layout = CompanionVoiceIndicatorRenderer.Layout(size: Double(size))
        let c = layout.mutedGlyphCenter, r = layout.mutedGlyphRadius
        // The slash's midpoint is the glyph centre: red there only when muted.
        let o = (Int(c.y) * size + Int(c.x)) * 4
        #expect(muted[o] > 200 && muted[o + 1] < 160)
        #expect(!(open[o] > 200 && open[o + 1] < 160))
        #expect(hypot(c.x - layout.half, c.y - layout.half) + r < layout.half * CompanionVoiceIndicatorRenderer.drawExtent)
    }

    @Test(arguments: [96, 140])
    func compactUsesSevenBarsAndNoBadge(_ size: Int) {
        let layout = CompanionVoiceIndicatorRenderer.Layout(size: Double(size))
        #expect(layout.barCount == 7)
        #expect(!layout.showsBadge)
        #expect(!layout.showsHarmonicTrace)
        #expect(CompanionVoiceIndicatorRenderer.Layout(size: 220).barCount == 9)
        #expect(CompanionVoiceIndicatorRenderer.Layout(size: 220).showsHarmonicTrace)
    }

    @Test func paletteSampleIsFortyEightSquareRGBA() throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(data: nil, width: 200, height: 120, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.6, blue: 0.55, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 120))
        let image = try #require(ctx.makeImage())
        let sample = try #require(CompanionVoiceIndicatorRenderer.paletteSample(image))
        #expect(sample.count == 48 * 48 * 4)
        let palette = CompanionVoiceIndicatorPalette.extract(rgba: sample, fallbackColor: "#e11d48", highContrast: false)
        #expect(palette.source == .picture)
    }
}
#endif

#if canImport(CoreGraphics)
@Suite("Voice harmonic regressions") struct CompanionVoiceHarmonicRegressionTests {
    @Test(arguments: [0.0, 600.0])
    func harmonicGeometryDoesNotJumpAcrossStateThresholds(_ elapsed: Double) {
        var i = input(.listen, level: 0.6)
        var e = CompanionVoiceIndicatorEngine(initial: i)
        run(&e, i, seconds: elapsed)
        for state in [CompanionVoiceIndicatorState.speak, .listen, .think, .listen] {
            i.state = state
            for _ in 0..<120 {
                let before = CompanionVoiceIndicatorRenderer.harmonicTrace(size: 320, engine: e, input: i)
                let phase = e.harmonicPhase
                e.step(i, realDt: 1.0 / 120, visualDt: 1.0 / 120)
                let after = CompanionVoiceIndicatorRenderer.harmonicTrace(size: 320, engine: e, input: i)
                let delta = (e.harmonicPhase - phase + 2 * .pi).truncatingRemainder(dividingBy: 2 * .pi)
                #expect(delta >= 4.2 / 120 - 1e-9 && delta <= 6.4 / 120 + 1e-9)
                #expect(zip(before, after).map { abs($0.y - $1.y) }.max()! < 1.5)
            }
        }
    }

    @Test(arguments: [220.0, 320.0])
    func entireMutedListenTraceIsFlatAndSpeakUnaffected(_ size: Double) {
        var i = input(.listen, level: 1, muted: true)
        var e = CompanionVoiceIndicatorEngine(initial: i)
        run(&e, i, seconds: 2)
        let points = CompanionVoiceIndicatorRenderer.harmonicTrace(size: size, engine: e, input: i)
        #expect(Set(points.map(\.y)).count == 1)
        #expect(e.bars.allSatisfy { abs($0 - C.aliveFloor) < 1e-9 })
        i.state = .speak
        run(&e, i, seconds: 2)
        let muted = CompanionVoiceIndicatorRenderer.harmonicTrace(size: size, engine: e, input: i)
        i.muted = false
        let unmuted = CompanionVoiceIndicatorRenderer.harmonicTrace(size: size, engine: e, input: i)
        #expect(muted == unmuted)
        #expect(Set(muted.map(\.y)).count > 1)
    }
}
#endif

#if canImport(SwiftUI)
@Suite("Voice indicator lifetime regressions") @MainActor struct CompanionVoiceIndicatorLifetimeRegressionTests {
    @Test func mountedOffscreenAndBackgroundStopFramesAndPollsWithoutCatchup() async {
        let model = CompanionVoiceIndicatorModel(input: input(.listen))
        model.setActivity(mounted: true, inViewport: true, sceneActive: true)
        #expect(model.advanceFrame(now: 0))
        #expect(model.advanceFrame(now: 0.1))
        let clock = model.clock.realClock, phase = model.engine.harmonicPhase
        var polls = 0
        #expect(await model.pollLevel { polls += 1; return 0.5 } == 0.5)
        for (viewport, active) in [(false, true), (true, false)] {
            model.setActivity(mounted: true, inViewport: viewport, sceneActive: active)
            for now in [1.0, 2, 600] { #expect(!model.advanceFrame(now: now)) }
            #expect(await model.pollLevel { polls += 1; return 1 } == nil)
            #expect(model.clock.realClock == clock && model.engine.harmonicPhase == phase)
        }
        #expect(polls == 1)
        model.setActivity(mounted: true, inViewport: true, sceneActive: true)
        #expect(model.advanceFrame(now: 1000))
        #expect(model.clock.realClock == clock)
        #expect(model.advanceFrame(now: 1000.1))
        #expect(abs(model.clock.realClock - clock - 0.1) < 1e-9)
    }

    @MainActor private final class HeldSample {
        var pending: CheckedContinuation<[UInt8]?, Never>?
        func load() async -> [UInt8]? { await withCheckedContinuation { pending = $0 } }
        func release() { pending?.resume(returning: [UInt8](repeating: 255, count: 48 * 48 * 4)); pending = nil }
    }

    @Test func delayedOldPaletteCannotReplaceNewOrRepopulateAfterUnmount() async throws {
        let model = CompanionVoiceIndicatorModel(input: input(.listen))
        model.setActivity(mounted: true, inViewport: true, sceneActive: true)
        model.input.picture = .init(cacheKey: "old")
        let old = try #require(model.beginPaletteRead(pictureKey: "old"))
        let held = HeldSample()
        let task = Task { model.completePaletteRead(old, sample: await held.load()) }
        while held.pending == nil { await Task.yield() }
        model.input.picture = .init(cacheKey: "new")
        let new = try #require(model.beginPaletteRead(pictureKey: "new"))
        model.completePaletteRead(new, sample: nil)
        let key = model.paletteKey
        #expect(key == CompanionVoiceIndicatorPalette.cacheKey(pictureKey: "new", fallbackColor: model.input.fallbackColor, highContrast: false))
        held.release(); await task.value
        #expect(model.paletteKey == key)
        let late = try #require(model.beginPaletteRead(pictureKey: "new"))
        let afterUnmount = Task { model.completePaletteRead(late, sample: await held.load()) }
        while held.pending == nil { await Task.yield() }
        model.setActivity(mounted: false, inViewport: false, sceneActive: true)
        held.release(); await afterUnmount.value
        #expect(model.paletteKey == nil)
        #expect(model.beginPaletteRead(pictureKey: "new") == nil)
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
        #expect(await CompanionVoiceIndicatorBadgeImage.load(icon: icon, points: 48, store: store) == nil)
        #expect(await requests.count == 0)
        // Positive control: the registered fetcher is usable, so zero isn't an inert stub.
        _ = await store.image(for: icon, points: 48)
        #expect(await requests.count == 1)
    }
}
