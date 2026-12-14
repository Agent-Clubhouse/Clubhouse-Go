import Foundation
import Testing
@testable import CompanionDomain

@Suite("Cosmic V2 state, orbit, and palette")
struct CompanionCosmicV2Tests {

    // MARK: - Layout & Backing Size (CompanionCosmicV2State)

    @Test func layoutRejectsTooSmallAndInvalidSizes() {
        #expect(CompanionCosmicV2Layout.layout(width: 47, height: 100) == nil)
        #expect(CompanionCosmicV2Layout.layout(width: 100, height: 47) == nil)
        #expect(CompanionCosmicV2Layout.layout(width: .nan, height: 200) == nil)
        #expect(CompanionCosmicV2Layout.layout(width: 200, height: -.infinity) == nil)
        #expect(CompanionCosmicV2Layout.layout(width: -10, height: 200) == nil)
    }

    @Test func layoutSelectsTiersAndComputesMutedBadgeGeometry() {
        let small = CompanionCosmicV2Layout.layout(width: 56, height: 56)
        let medium = CompanionCosmicV2Layout.layout(width: 240, height: 320)
        let large = CompanionCosmicV2Layout.layout(width: 640, height: 400)

        #expect(small?.tier == .s)
        #expect(medium?.tier == .m)
        #expect(large?.tier == .l)

        if let small {
            #expect(small.bars == 0)
            #expect(small.cx == 28 && small.cy == 28)
            #expect(small.mutedBadgeSize == 12.0)
            let center = small.mutedBadgeCenter
            #expect(abs(center.x - (small.cx + small.pictureR * 0.76)) < 1e-9)
            #expect(abs(center.y - (small.cy + small.pictureR * 0.76)) < 1e-9)
        }
        if let large {
            #expect(large.mutedBadgeSize >= 12.0 && large.mutedBadgeSize <= 22.0)
            #expect(large.minOrbitNdc > large.pictureNdc)
            #expect(large.focalNdc >= 3.0)
        }
    }

    @Test func backingSizeEnforcesDPRLongestSideAndPixelAreaCaps() {
        // Normal case caps DPR at 2.0
        let cappedDPR = CompanionCosmicV2BackingSize.compute(width: 300, height: 200, devicePixelRatio: 3.0)
        #expect(cappedDPR.scale == 2.0)
        #expect(cappedDPR.width == 600 && cappedDPR.height == 400)

        // Non-finite or non-positive DPR falls back to 1.0
        let fallbackDPR = CompanionCosmicV2BackingSize.compute(width: 100, height: 80, devicePixelRatio: 0)
        #expect(fallbackDPR.scale == 1.0)
        #expect(fallbackDPR.width == 100 && fallbackDPR.height == 80)

        let nanDPR = CompanionCosmicV2BackingSize.compute(width: 100, height: 80, devicePixelRatio: .nan)
        #expect(nanDPR.scale == 1.0)

        // Longest side cap (2400 px)
        let longSide = CompanionCosmicV2BackingSize.compute(width: 2000, height: 400, devicePixelRatio: 2.0)
        #expect(longSide.width <= CompanionCosmicV2Contract.maxBackingPx)
        #expect(longSide.height <= CompanionCosmicV2Contract.maxBackingPx)
        #expect(longSide.scale < 2.0)

        // Total pixel area cap (2.4M px): 1800x1800 @ 2x would be 12.96M px -> scaled down
        let hugeArea = CompanionCosmicV2BackingSize.compute(width: 1800, height: 1800, devicePixelRatio: 2.0)
        #expect(hugeArea.width * hugeArea.height <= CompanionCosmicV2Contract.maxBackingPixels)
        #expect(hugeArea.width <= CompanionCosmicV2Contract.maxBackingPx)

        // Invalid dimensions clamp safely to at least 1x1
        let zero = CompanionCosmicV2BackingSize.compute(width: .nan, height: -50, devicePixelRatio: 2.0)
        #expect(zero.width == 1 && zero.height == 1)
    }

    // MARK: - Clock State Machine (CompanionCosmicV2State)

    @Test func clockApproachRawLevelAndModifiersFollowContract() {
        #expect(CompanionCosmicV2Clock.approach(0.2, 1.0, dt: 0, tau: 0.5) == 0.2)
        #expect(CompanionCosmicV2Clock.approach(0.2, 1.0, dt: -1, tau: 0.5) == 0.2)
        let moved = CompanionCosmicV2Clock.approach(0.0, 1.0, dt: 0.5, tau: 0.5)
        #expect(moved > 0.6 && moved < 0.65)

        // rawLevel per state
        let listenUnmuted = CompanionVoiceIndicatorInput(state: .listen, muted: false, level: 0.1, inputLevel: 0.7, outputLevel: 0.2, reducedMotion: false, fallbackColor: "indigo")
        #expect(CompanionCosmicV2Clock.rawLevel(listenUnmuted) == 0.7)

        let listenMuted = CompanionVoiceIndicatorInput(state: .listen, muted: true, level: 0.9, inputLevel: 0.9, reducedMotion: false, fallbackColor: "indigo")
        #expect(CompanionCosmicV2Clock.rawLevel(listenMuted) == 0.0)

        let speakInput = CompanionVoiceIndicatorInput(state: .speak, muted: true, level: 0.2, inputLevel: 0.1, outputLevel: 1.5, reducedMotion: false, fallbackColor: "indigo")
        #expect(CompanionCosmicV2Clock.rawLevel(speakInput) == 1.0)

        let nanLevel = CompanionVoiceIndicatorInput(state: .speak, muted: false, level: 0, outputLevel: .nan, reducedMotion: false, fallbackColor: "indigo")
        #expect(CompanionCosmicV2Clock.rawLevel(nanLevel) == 0.0)

        #expect(CompanionCosmicV2Clock.rawLevel(CompanionVoiceIndicatorInput(state: .idle, muted: false, level: 0.8, reducedMotion: false, fallbackColor: "indigo")) == 0.0)
        #expect(CompanionCosmicV2Clock.rawLevel(CompanionVoiceIndicatorInput(state: .think, muted: false, level: 0.8, reducedMotion: false, fallbackColor: "indigo")) == 0.0)
    }

    @Test func clockSuspendReduceMotionThrottlingSilenceHoldAndWrappers() {
        var clock = CompanionCosmicV2Clock(state: .listen, reducedMotion: true, connecting: false)
        let listenQuiet = CompanionVoiceIndicatorInput(state: .listen, muted: false, level: 0.01, inputLevel: 0.01, reducedMotion: true, fallbackColor: "indigo")

        // Non-finite timestamp anchors without advancing
        #expect(clock.step(nowMs: .nan, input: listenQuiet) == .anchored)
        #expect(clock.lastMs == nil)

        // First finite timestamp anchors
        #expect(clock.step(nowMs: 1000, input: listenQuiet) == .anchored)
        #expect(clock.realClock == 0)

        // Under Reduce Motion, sub-1/12s delta is throttled without mutating state
        #expect(clock.step(nowMs: 1040, input: listenQuiet) == .throttled)
        #expect(clock.realClock == 0)

        // >= 1/12s advances and accumulates silence hold
        var ms = 1000.0
        for _ in 0..<6 {
            ms += 100.0
            #expect(clock.step(nowMs: ms, input: listenQuiet) == .advanced)
        }
        #expect(clock.silenceSeconds >= CompanionCosmicV2Contract.silenceHoldSeconds)
        #expect(clock.inSilenceHold)

        // Sound above threshold clears silence hold
        let listenLoud = CompanionVoiceIndicatorInput(state: .listen, muted: false, level: 0.6, inputLevel: 0.6, reducedMotion: true, fallbackColor: "indigo")
        ms += 100.0
        #expect(clock.step(nowMs: ms, input: listenLoud) == .advanced)
        #expect(clock.silenceSeconds == 0)
        #expect(!clock.inSilenceHold)

        // Suspend resets anchor so next step has 0 catch-up
        let visualBeforeSuspend = clock.visualTime
        clock.suspend()
        #expect(clock.lastMs == nil)
        #expect(clock.step(nowSeconds: 100.0, input: listenLoud) == .anchored)
        #expect(clock.visualTime == visualBeforeSuspend)

        // Functional stepped wrapper and coronaAlpha/cloudScale
        let speakInput = CompanionVoiceIndicatorInput(state: .speak, muted: false, level: 0.8, outputLevel: 0.8, reducedMotion: false, fallbackColor: "indigo")
        let next = clock.stepped(nowMs: 100_100.0, input: speakInput)
        #expect(next.visualTime > clock.visualTime)
        #expect(next.cloudScale > 0.94)

        // Muted listen dims coronaAlpha
        var mutedClock = CompanionCosmicV2Clock(state: .listen)
        let listenMuted = CompanionVoiceIndicatorInput(state: .listen, muted: true, level: 0, reducedMotion: false, fallbackColor: "indigo")
        _ = mutedClock.step(nowMs: 0, input: listenMuted)
        for stepIdx in 1...10 {
            _ = mutedClock.step(nowMs: Double(stepIdx * 100), input: listenMuted)
        }
        #expect(mutedClock.coronaAlpha < 0.65)
        #expect(abs(mutedClock.cloudScale - 0.94) < 0.01)
    }

    // MARK: - 3D Orbital Geometry & Poses (CompanionCosmicV2Orbit)

    @Test func orbitTierCountsAndFamilyStratificationMatchContract() {
        #expect(CompanionCosmicV2Orbit.tierParticles(.s) == 320)
        #expect(CompanionCosmicV2Orbit.tierParticles(.m) == CompanionCosmicV2Orbit.phoneMoteCount)
        #expect(CompanionCosmicV2Orbit.tierParticles(.l) == 2800)

        #expect(CompanionCosmicV2Orbit.faceCountCap(.s) == 10)
        #expect(CompanionCosmicV2Orbit.faceCountCap(.m) == 24)
        #expect(CompanionCosmicV2Orbit.faceCountCap(.l) == 40)

        for tier in CompanionCosmicV2Tier.allCases {
            let counts = CompanionCosmicV2Orbit.familyCounts(for: tier)
            let sum = counts.values.reduce(0, +)
            #expect(sum == CompanionCosmicV2Orbit.tierParticles(tier))
            for family in CompanionCosmicV2OrbitFamily.allCases {
                #expect((counts[family] ?? 0) > 0)
            }
        }
    }

    @Test func orbitCurlIsDivergenceFreeAndRadialFadeBoundsHold() {
        let eps = 1e-4
        let t = 1.25
        for (x, y) in [(0.3, -0.4), (-0.7, 0.8), (1.1, 0.2)] {
            let dvxDx = (CompanionCosmicV2Orbit.curl(x + eps, y, t).vx - CompanionCosmicV2Orbit.curl(x - eps, y, t).vx) / (2 * eps)
            let dvyDy = (CompanionCosmicV2Orbit.curl(x, y + eps, t).vy - CompanionCosmicV2Orbit.curl(x, y - eps, t).vy) / (2 * eps)
            #expect(abs(dvxDx + dvyDy) < 1e-3)
        }

        #expect(CompanionCosmicV2Orbit.radialFade(d: 0.5, edge: 1.0, band: 0.24) == 1.0)
        #expect(CompanionCosmicV2Orbit.radialFade(d: 0.76, edge: 1.0, band: 0.24) == 1.0)
        let mid = CompanionCosmicV2Orbit.radialFade(d: 0.88, edge: 1.0, band: 0.24)
        #expect(abs(mid - 0.5) < 1e-9)
        #expect(CompanionCosmicV2Orbit.radialFade(d: 1.0, edge: 1.0, band: 0.24) == 0.0)
        #expect(CompanionCosmicV2Orbit.radialFade(d: 1.2, edge: 1.0, band: 0.24) == 0.0)
    }

    @Test func orbitDustGenerationCoversNarrowAndWideLayoutsDeterministically() {
        // Narrow tier S (square), narrow tier M (portrait phone), and wide tier L (landscape desktop)
        let layouts = [
            CompanionCosmicV2Layout.layout(width: 120, height: 120)!,
            CompanionCosmicV2Layout.layout(width: 280, height: 420)!,
            CompanionCosmicV2Layout.layout(width: 960, height: 360)!
        ]

        for layout in layouts {
            let dustA = CompanionCosmicV2Orbit.dust(for: layout, seed: CompanionCosmicV2Orbit.defaultSeed)
            let dustB = CompanionCosmicV2Orbit.dust(for: layout, seed: CompanionCosmicV2Orbit.defaultSeed)
            let dustOther = CompanionCosmicV2Orbit.dust(for: layout, seed: 4242)

            #expect(dustA == dustB)
            #expect(dustA != dustOther)
            #expect(dustA.count == CompanionCosmicV2Orbit.tierParticles(layout.tier))

            let expectedCounts = CompanionCosmicV2Orbit.familyCounts(for: layout.tier)
            var actualCounts: [CompanionCosmicV2OrbitFamily: Int] = [:]
            for mote in dustA {
                actualCounts[mote.family, default: 0] += 1
                #expect(mote.a >= layout.minOrbitNdc - 1e-9)
                #expect(mote.kepler > 0)
                #expect(mote.baseRadiusPx > 0)
                let isCrossingFamily = (mote.family == .crossingA || mote.family == .crossingB)
                #expect(mote.crossing == isCrossingFamily)
                if isCrossingFamily {
                    #expect(mote.curlScale == 0.36)
                }
            }
            #expect(actualCounts == expectedCounts)
        }

        // Wide layout produces librating outer/belt motes (a > 0.98)
        let wideDust = CompanionCosmicV2Orbit.dust(for: layouts[2])
        #expect(wideDust.contains { $0.librationAmp > 0 && $0.precessRate == 0 })
        #expect(wideDust.contains { $0.librationAmp == 0 && $0.precessRate != 0 })
    }

    @Test func orbitEvaluatePosesAndFaceMetricsRespectContainmentAndReadability() {
        let layout = CompanionCosmicV2Layout.layout(width: 720, height: 340)!
        let dust = CompanionCosmicV2Orbit.dust(for: layout)
        var poses: [CompanionCosmicV2Pose] = [] // empty forces reallocation

        var clock = CompanionCosmicV2Clock(state: .speak)
        let speak = CompanionVoiceIndicatorInput(state: .speak, muted: false, level: 0.85, outputLevel: 0.85, reducedMotion: false, fallbackColor: "indigo")
        _ = clock.step(nowMs: 0, input: speak)
        for stepIdx in 1...12 {
            _ = clock.step(nowMs: Double(stepIdx * 50), input: speak)
        }

        CompanionCosmicV2Orbit.evaluatePoses(dust: dust, poses: &poses, layout: layout, clock: clock, corona: 1.0)
        #expect(poses.count == dust.count)

        var sawFront = false
        var sawRear = false
        for p in poses {
            #expect(p.x.isFinite && p.y.isFinite && p.z.isFinite)
            #expect(p.alpha >= 0.0 && p.alpha <= 1.0)
            #expect(p.r >= 0.0)
            #expect(p.occluded == (p.z < 0 && p.insideDisc))
            #expect(p.overFace == (p.z >= 0 && p.insideDisc))
            if p.z >= 0 { sawFront = true }
            if p.z < 0 { sawRear = true }
        }
        #expect(sawFront && sawRear)

        let metrics = CompanionCosmicV2Orbit.faceMetrics(poses: poses, layout: layout)
        #expect(metrics.occludedCount >= 0)
        #expect(metrics.alphaWeightedCoverage >= 0)
        if metrics.frontCount > 0 {
            #expect(metrics.maxFaceAlpha <= CompanionCosmicV2Orbit.maxFaceAlpha + 0.15)
            #expect(metrics.minFrontDistFrac >= 0 && metrics.minFrontDistFrac <= 1.0)
        }

        // Corona dimming reduces alpha on outer motes
        var dimmedPoses = CompanionCosmicV2Orbit.allocatePoses(count: dust.count)
        CompanionCosmicV2Orbit.evaluatePoses(dust: dust, poses: &dimmedPoses, layout: layout, clock: clock, corona: 0.55)
        let outerIndex = dust.firstIndex { $0.a > layout.minOrbitNdc * 1.2 && poses[$0.index].alpha > 0.05 && !poses[$0.index].overFace }
        if let idx = outerIndex {
            #expect(dimmedPoses[idx].alpha < poses[idx].alpha)
        }

        // Empty pose array produces zeroed face metrics
        let emptyMetrics = CompanionCosmicV2Orbit.faceMetrics(poses: [], layout: layout)
        #expect(emptyMetrics.frontCount == 0 && emptyMetrics.occludedCount == 0 && emptyMetrics.alphaWeightedCoverage == 0)
    }

    // MARK: - Palette, RGB, HSL, CSS Parsing, and Pixel Extraction (CompanionCosmicV2Palette)

    @Test func rgbClampingLuminanceContrastAndHexParsing() {
        let clamped = CompanionCosmicV2RGB(r: -10, g: 128, b: 999)
        #expect(clamped.r == 0 && clamped.g == 128 && clamped.b == 255)
        #expect(clamped.red == 0.0 && abs(clamped.green - 128.0 / 255.0) < 1e-9 && clamped.blue == 1.0)
        #expect(clamped.hex == "#0080ff")

        #expect(CompanionCosmicV2RGB.fromHex("#0080ff") == clamped)
        #expect(CompanionCosmicV2RGB.fromHex("  0080FF \n") == clamped)
        #expect(CompanionCosmicV2RGB.fromHex("#fff") == nil)
        #expect(CompanionCosmicV2RGB.fromHex("#gggggg") == nil)
        #expect(CompanionCosmicV2RGB.fromHex("") == nil)

        let black = CompanionCosmicV2RGB(r: 0, g: 0, b: 0)
        let white = CompanionCosmicV2RGB(r: 255, g: 255, b: 255)
        #expect(black.relativeLuminance == 0.0)
        #expect(abs(white.relativeLuminance - 1.0) < 1e-9)
        #expect(abs(CompanionCosmicV2RGB.contrastBetween(black, white) - 21.0) < 1e-6)
        #expect(abs(CompanionCosmicV2RGB.contrastBetween(white, black) - 21.0) < 1e-6)
        #expect(abs(CompanionCosmicV2RGB.contrastBetween(clamped, clamped) - 1.0) < 1e-9)
    }

    @Test func rgbHslRoundTripAcrossAllHueSectorsAndAchromaticGrey() {
        let samples: [CompanionCosmicV2RGB] = [
            CompanionCosmicV2RGB(r: 128, g: 128, b: 128), // achromatic (s == 0)
            CompanionCosmicV2RGB(r: 220, g: 40, b: 60),   // red (gn < bn)
            CompanionCosmicV2RGB(r: 230, g: 180, b: 30),  // yellow (hi == rn, gn >= bn)
            CompanionCosmicV2RGB(r: 40, g: 200, b: 90),   // green (hi == gn)
            CompanionCosmicV2RGB(r: 30, g: 190, b: 210),  // cyan (hi == bn)
            CompanionCosmicV2RGB(r: 60, g: 90, b: 240),   // blue
            CompanionCosmicV2RGB(r: 210, g: 150, b: 235), // light lavender (l > 0.5)
        ]

        for sample in samples {
            let (h, s, l) = sample.hsl
            let roundTripped = CompanionCosmicV2RGB.fromHsl(h: h, s: s, l: l)
            #expect(abs(roundTripped.r - sample.r) <= 1)
            #expect(abs(roundTripped.g - sample.g) <= 1)
            #expect(abs(roundTripped.b - sample.b) <= 1)
        }
    }

    @Test func parseCssColorHandlesAllSupportedFormatsAndRejectsTransparentOrMalformed() {
        #expect(CompanionCosmicV2RGB.parseCssColor("#0b1a24") == CompanionCosmicV2RGB(r: 11, g: 26, b: 36))
        #expect(CompanionCosmicV2RGB.parseCssColor("rgb(11, 26, 36)") == CompanionCosmicV2RGB(r: 11, g: 26, b: 36))
        #expect(CompanionCosmicV2RGB.parseCssColor("rgba(11, 26, 36, 0.8)") == CompanionCosmicV2RGB(r: 11, g: 26, b: 36))
        #expect(CompanionCosmicV2RGB.parseCssColor("rgb(11 26 36 / 50%)") == CompanionCosmicV2RGB(r: 11, g: 26, b: 36))
        #expect(CompanionCosmicV2RGB.parseCssColor("11 26 36") == CompanionCosmicV2RGB(r: 11, g: 26, b: 36))

        #expect(CompanionCosmicV2RGB.parseCssColor(nil) == nil)
        #expect(CompanionCosmicV2RGB.parseCssColor("") == nil)
        #expect(CompanionCosmicV2RGB.parseCssColor("transparent") == nil)
        #expect(CompanionCosmicV2RGB.parseCssColor("rgba(11, 26, 36, 0.01)") == nil)
        #expect(CompanionCosmicV2RGB.parseCssColor("rgb(11 26 36 / 2%)") == nil)
        #expect(CompanionCosmicV2RGB.parseCssColor("rgb(11, 26)") == nil)
        #expect(CompanionCosmicV2RGB.parseCssColor("rgb(11, nope, 36)") == nil)
        #expect(CompanionCosmicV2RGB.parseCssColor("not-a-color") == nil)
    }

    @Test func backdropHueHelpersAndFromColorRespectDarkLightHighContrastAndChromaSeparation() {
        let darkBackdrop = CompanionCosmicV2Backdrop.default
        let lightBackdrop = CompanionCosmicV2Backdrop.from(rgb: CompanionCosmicV2RGB(r: 245, g: 247, b: 250))
        let chromaticBackdrop = CompanionCosmicV2Backdrop.from(rgb: CompanionCosmicV2RGB(r: 18, g: 45, b: 95))

        #expect(darkBackdrop.mode == .dark)
        #expect(lightBackdrop.mode == .light)
        #expect(darkBackdrop.key == "\(0x0b >> 2),\(0x1a >> 2),\(0x24 >> 2)")

        #expect(CompanionCosmicV2Palette.wrapHue(-30) == 330)
        #expect(CompanionCosmicV2Palette.wrapHue(390) == 30)
        #expect(CompanionCosmicV2Palette.hueDist(350, 10) == 20)
        #expect(CompanionCosmicV2Palette.signedHueDelta(from: 350, to: 10) == 20)
        #expect(CompanionCosmicV2Palette.signedHueDelta(from: 10, to: 350) == -20)

        // Named colours, hex, and unknown fallback
        #expect(CompanionCosmicV2Palette.resolveAgentColor("emerald").hex == "#10b981")
        #expect(CompanionCosmicV2Palette.resolveAgentColor("#ff5500").hex == "#ff5500")
        #expect(CompanionCosmicV2Palette.resolveAgentColor("unknown-id").hex == "#6366f1")

        // Dark vs light composite, rimStroke, subscript, and high contrast
        let darkPal = CompanionCosmicV2Palette.fromColor("indigo", highContrast: false, backdrop: darkBackdrop)
        #expect(darkPal.mode == .dark && darkPal.composite == .lighter && darkPal.rimStroke == darkPal.primary)
        #expect(darkPal.source == .agentColorFallback)
        #expect(darkPal[.primary] == darkPal.primary)
        #expect(darkPal[.secondary] == darkPal.secondary)
        #expect(darkPal[.analogous] == darkPal.analogous)
        #expect(darkPal[.flare] == darkPal.flare)
        #expect(darkPal[.spark] == darkPal.spark)

        let lightHC = CompanionCosmicV2Palette.fromColor("amber", highContrast: true, backdrop: lightBackdrop)
        #expect(lightHC.mode == .light && lightHC.composite == .sourceOver && lightHC.rimStroke == lightHC.flare)
        #expect(CompanionCosmicV2RGB.contrastBetween(lightHC.primary, lightBackdrop.rgb) >= 6.5)

        // Chromatic backdrop separates same-hue primary away from backdrop hue
        let separated = CompanionCosmicV2Palette.fromColor("#2040a0", highContrast: false, backdrop: chromaticBackdrop)
        #expect(CompanionCosmicV2Palette.hueDist(separated.primary.hsl.h, chromaticBackdrop.hue) >= 20.0)

        // Cache key format
        let key = CompanionCosmicV2Palette.cacheKey(pictureKey: nil, fallbackColor: "rose", highContrast: true, backdropKey: darkBackdrop.key)
        #expect(key == "none|rose|hc|\(darkBackdrop.key)|\(CompanionCosmicV2Contract.version)")
    }

    @Test func fromPixelsFallsBackOnInvalidOrLowChromaAndExtractsMultiColourPicture() {
        let dark = CompanionCosmicV2Backdrop.default
        let light = CompanionCosmicV2Backdrop.from(rgb: CompanionCosmicV2RGB(r: 246, g: 246, b: 248))

        // Nil, non-square, transparent, and greyscale all fall back to agentColorFallback
        #expect(CompanionCosmicV2Palette.fromPixels(nil, fallbackColor: "cyan", backdrop: dark).source == .agentColorFallback)
        #expect(CompanionCosmicV2Palette.fromPixels([255, 0, 0, 255, 0, 255, 0, 255], fallbackColor: "cyan", backdrop: dark).source == .agentColorFallback)

        let transparent4x4 = [UInt8](repeating: 0, count: 4 * 4 * 4)
        #expect(CompanionCosmicV2Palette.fromPixels(transparent4x4, fallbackColor: "cyan", backdrop: dark).source == .agentColorFallback)

        var grey4x4 = [UInt8]()
        for _ in 0..<16 { grey4x4 += [120, 120, 120, 255] }
        #expect(CompanionCosmicV2Palette.fromPixels(grey4x4, fallbackColor: "cyan", backdrop: dark).source == .agentColorFallback)

        // 8x8 multi-colour image: ~50% coral-red (primary), ~30% teal-cyan (secondary, >=45° away), ~15% gold (spark, >=75° from primary & >=35° from secondary), plus transparent pixels
        var rgba = [UInt8]()
        rgba.reserveCapacity(8 * 8 * 4)
        for i in 0..<64 {
            if i < 4 {
                rgba += [0, 0, 0, 0] // transparent ignored
            } else if i < 36 {
                rgba += [230, 55, 65, 255] // red primary
            } else if i < 54 {
                rgba += [30, 200, 195, 255] // cyan secondary
            } else {
                rgba += [240, 205, 35, 255] // gold spark
            }
        }

        let darkPic = CompanionCosmicV2Palette.fromPixels(rgba, fallbackColor: "indigo", highContrast: false, backdrop: dark)
        #expect(darkPic.source == .picture)
        #expect(CompanionCosmicV2Palette.hueDist(darkPic.primary.hsl.h, darkPic.secondary.hsl.h) >= 35.0)
        #expect(CompanionCosmicV2RGB.contrastBetween(darkPic.primary, dark.rgb) >= CompanionCosmicV2Palette.contrastStd - 0.1)

        let lightPic = CompanionCosmicV2Palette.fromPixels(rgba, fallbackColor: "indigo", highContrast: true, backdrop: light)
        #expect(lightPic.source == .picture)
        #expect(lightPic.mode == .light && lightPic.composite == .sourceOver)
        #expect(CompanionCosmicV2RGB.contrastBetween(lightPic.primary, light.rgb) >= 6.5)
    }
}
