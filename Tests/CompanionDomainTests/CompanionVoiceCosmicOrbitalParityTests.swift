import Foundation
import AnnexTestSupport
import Testing
@testable import CompanionDomain

// #1044: the phone's Cosmic orbital renderer must match the shared desktop spec v1.0.0
// (Agent-Clubhouse/Clubhouse 2352786a5). Replays the spec's 10 comparison fixtures exactly like
// desktop cosmic-orbital-spec.parity.test.ts (60 fps steps from t = 0, morph, ring phase, corona)
// and compares palette, layout, 12 sampled particle poses and bucket counts with the vendored golden.

private typealias Spec = CompanionCosmicOrbitalSpec

private func vendored(_ name: String) throws -> Data {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return try Data(contentsOf: root.appending(path: "docs/voice/cosmic-orbital/\(name)"))
}

/// JavaScript `Math.round(v * 1000) / 1000` (round half toward +infinity).
private func r3(_ v: Double) -> Double { (v * 1000 + 0.5).rounded(.down) / 1000 }

private struct Frame {
    let t: Double
    let state: String
    let sample: [[String: Double]]
    let counts: [String: Int]
}

private struct FixtureRun {
    let layout: [String: Any]
    let palette: [String: String]
    let frames: [Frame]
}

private func runFixture(_ f: CompanionCosmicFixture) -> FixtureRun {
    let L = CompanionCosmicV2Layout.layout(width: f.width, height: f.height)!
    let dust = CompanionCosmicV3Orbit.dust(for: L, seed: f.seed)
    var poses = CompanionCosmicV3Orbit.allocatePoses(count: dust.count)
    let pal = CompanionCosmicV2Palette.fromColor(
        f.agentColor, highContrast: f.highContrast,
        backdrop: .from(rgb: CompanionCosmicV2RGB(r: f.backdrop.r, g: f.backdrop.g, b: f.backdrop.b))
    )
    let first = f.stateAt(0)
    func indicatorState(_ s: CompanionCosmicFixture.State) -> CompanionVoiceIndicatorState {
        switch s {
        case .idle, .connecting: .idle
        case .listen: .listen
        case .speak: .speak
        case .think: .think
        }
    }
    var clock = CompanionCosmicV2Clock(state: indicatorState(first.state), reducedMotion: f.reducedMotion, connecting: first.state == .connecting)
    var morph = CompanionCosmicV3Morph(state: indicatorState(first.state))
    let wanted = Set(f.captureAtS.map { Int(($0 * 60).rounded()) })
    let last = wanted.max()!
    let picks = (0..<12).map { k in Int(((Double(k) + 0.5) / 12.0 * Double(dust.count)).rounded(.down)) }
    var frames: [Frame] = []
    for frame in 0...last {
        let s = f.stateAt(Double(frame) / 60)
        let input = CompanionVoiceIndicatorInput(
            state: indicatorState(s.state), muted: f.muted, level: s.level,
            reducedMotion: f.reducedMotion, highContrast: f.highContrast, fallbackColor: f.agentColor
        )
        clock.step(nowMs: Double(frame) * 1000 / 60, input: input, connecting: s.state == .connecting)
        morph.step(clock: clock)
        guard wanted.contains(frame) else { continue }
        CompanionCosmicV3Orbit.evaluatePoses(dust: dust, poses: &poses, layout: L, clock: clock, corona: clock.coronaAlpha, morph: morph)
        let drawn = poses.filter { $0.alpha > 0.002 && $0.r > 0.05 }
        frames.append(Frame(
            t: Double(frame) / 60,
            state: s.state.rawValue,
            sample: picks.map { i in
                let p = poses[i]
                return ["i": Double(i), "ring": Double(dust[i].ring), "x": r3(p.x), "y": r3(p.y), "z": r3(p.z),
                        "r": r3(p.r), "alpha": r3(p.alpha), "blur": r3(p.blur)]
            },
            counts: [
                "drawn": drawn.count,
                "rear": drawn.filter { $0.z < 0 }.count,
                "front": drawn.filter { $0.z >= 0 }.count,
                "occluded": drawn.filter(\.occluded).count,
                "overFace": drawn.filter(\.overFace).count,
            ]
        ))
    }
    return FixtureRun(
        layout: [
            "unit": r3(L.unit), "cx": r3(L.cx), "cy": r3(L.cy), "rx": r3(L.rx), "ry": r3(L.ry),
            "pictureR": r3(L.pictureR), "tier": L.tier.rawValue, "particles": dust.count,
            "ringFocalNdc": r3(CompanionCosmicV3Orbit.ringFocalNdc(L)),
        ],
        palette: [
            "mode": pal.mode.rawValue, "composite": pal.composite.rawValue, "primary": pal.primary.hex,
            "secondary": pal.secondary.hex, "analogous": pal.analogous.hex, "flare": pal.flare.hex,
            "spark": pal.spark.hex, "discFill": pal.discFill.hex,
        ],
        frames: frames
    )
}

/// The golden stores 3-decimal values; allow one unit in the last place for libm/V8 rounding-boundary flips.
private let lastPlace = 0.0011

@Suite("Voice cosmic orbital spec parity (#1044)") struct CompanionVoiceCosmicOrbitalParityTests {
    @Test func specNumbersMatchTheVendoredDesktopSpec() throws {
        let ts = String(decoding: try vendored("cosmic-orbital-spec.ts"), as: UTF8.self)
        #expect(ts.contains("export const COSMIC_ORBITAL_SPEC_VERSION = '\(Spec.specVersion)';"))
        for r in Spec.rings {
            func n(_ v: Double) -> String { v == v.rounded() ? String(Int(v)) : String(v) }
            let line = "{ id: '\(r.id.rawValue)', radiusFrac: \(n(r.radiusFrac)), thicknessFrac: \(n(r.thicknessFrac)), nodeDeg: \(n(r.nodeDeg)), rearFrac: \(n(r.rearFrac)), frontLift: \(r.frontLift), dir: \(n(r.dir)), speed: \(n(r.speed)), scatter: \(n(r.scatter)), alpha: \(r.alpha) }"
            #expect(ts.contains(line), "ring \(r.id.rawValue) drifted from the vendored spec: \(line)")
        }
        #expect(ts.contains("byTier: { S: ['A', 'C'], M: ['A', 'B', 'C'], L: ['A', 'B', 'C'] }"))
        #expect(ts.contains("tiers: { S: { maxMinDimPx: 140, particles: \(Spec.tierParticlesS) }, M: { maxMinDimPx: 300, particles: \(Spec.tierParticlesM) }, L: { maxMinDimPx: Infinity, particles: \(Spec.tierParticlesL) } }"))
        #expect(ts.contains("seed: \(Spec.seed),"))
        #expect(ts.contains("weightTauS: \(Spec.weightTauS),") && ts.contains("morphTauS: \(Spec.morphTauS),"))
        #expect(ts.contains("callStartSweepNdc: \(Spec.callStartSweepNdc),"))
        #expect(ts.contains("frontClear: \(Spec.frontClear),") && ts.contains("frontMaxNdc: \(Spec.frontMaxNdc),"))
        #expect(ts.contains("focal: { focalMul: \(Spec.focalMul), focalAdd: \(Spec.focalAdd) }"))
        #expect(ts.contains("size: { perspExp: \(Spec.sizePerspExp), min: \(Spec.sizeMin), max: \(Spec.sizeMax), zTilt: \(Spec.sizeZTilt) }"))
        #expect(ts.contains("softFrom: \(Spec.softFrom), softTo: \(Spec.softTo) }"))
        #expect(ts.contains("reduceMotion: { maxFps: \(Int(Spec.reduceMotionMaxFps)), speed: \(Spec.reduceMotionSpeed),"))
        #expect(ts.contains("muted: { coronaDim: \(Spec.mutedCoronaDim), ringScatterCalm: \(Spec.mutedRingScatterCalm),"))
        // Shared timebase constants already live in the V2 clock.
        #expect(CompanionCosmicV2Contract.stateWeightTau == Spec.weightTauS)
        #expect(CompanionCosmicV2Contract.modifierTau == Spec.modifierTauS)
        #expect(CompanionCosmicV2Contract.reducedMotionAmp == Spec.reduceMotionSpeed)
        #expect(abs(CompanionCosmicV2Contract.reducedMinIntervalSeconds - 1 / Spec.reduceMotionMaxFps) < 1e-12)
        #expect(CompanionCosmicV2Contract.maxWideReach == Spec.maxReachX)
    }

    @Test func fixturesMatchTheDesktopSpec() throws {
        // Same 10 fixtures, ids and capture times as the golden.
        let golden = try JSONSerialization.jsonObject(with: vendored("cosmic-orbital-fixtures.golden.json")) as! [String: Any]
        #expect(golden["specVersion"] as? String == Spec.specVersion)
        let gFixtures = golden["fixtures"] as! [[String: Any]]
        #expect(gFixtures.map { $0["id"] as! String } == CompanionCosmicFixture.all.map(\.id))
        #expect(CompanionCosmicFixture.all.allSatisfy { $0.seed == 1208 })
        for (g, f) in zip(gFixtures, CompanionCosmicFixture.all) {
            let times = (g["frames"] as! [[String: Any]]).map { $0["t"] as! Double }
            #expect(times == f.captureAtS, "\(f.id) capture times")
        }
    }

    @Test(arguments: CompanionCosmicFixture.all.map(\.id))
    func reproducesGoldenPaletteLayoutAndPoses(_ id: String) throws {
        let golden = try JSONSerialization.jsonObject(with: vendored("cosmic-orbital-fixtures.golden.json")) as! [String: Any]
        let g = (golden["fixtures"] as! [[String: Any]]).first { $0["id"] as? String == id }!
        let f = CompanionCosmicFixture.all.first { $0.id == id }!
        let run = runFixture(f)

        let gPalette = g["palette"] as! [String: String]
        #expect(run.palette == gPalette, "\(id) palette")

        let gLayout = g["layout"] as! [String: Any]
        for (k, v) in gLayout {
            switch v {
            case let s as String: #expect(run.layout[k] as? String == s, "\(id) layout.\(k)")
            case let n as NSNumber:
                let got = (run.layout[k] as? Double) ?? (run.layout[k] as? Int).map(Double.init)
                #expect(got.map { abs($0 - n.doubleValue) < lastPlace } == true, "\(id) layout.\(k): \(String(describing: got)) vs \(n)")
            default: Issue.record("unexpected layout value \(k)")
            }
        }

        let gFrames = g["frames"] as! [[String: Any]]
        #expect(gFrames.count == run.frames.count)
        for (gf, fr) in zip(gFrames, run.frames) {
            let t = gf["t"] as! Double
            #expect(fr.t == t)
            #expect(fr.state == gf["state"] as? String, "\(id)@\(t) state")
            let gCounts = (gf["counts"] as! [String: Int])
            #expect(fr.counts == gCounts, "\(id)@\(t) counts \(fr.counts) vs \(gCounts)")
            let gSample = gf["sample"] as! [[String: Double]]
            #expect(gSample.count == fr.sample.count)
            for (gs, s) in zip(gSample, fr.sample) {
                for key in ["i", "ring", "x", "y", "z", "r", "alpha", "blur"] {
                    let want = gs[key]!, got = s[key]!
                    #expect(abs(want - got) < lastPlace, "\(id)@\(t) mote \(Int(gs["i"]!)) \(key): \(got) vs golden \(want)")
                }
            }
            // The call states really show the front/back passes the spec promises.
            if fr.state == "listen" || fr.state == "speak" {
                #expect(fr.counts["rear"]! > 0 && fr.counts["front"]! > 0 && fr.counts["occluded"]! > 0, "\(id)@\(t) front/back")
            }
        }
    }

    /// The phone draws fewer motes than the spec's golden frames do, so its own count needs its own check that the
    /// avatar stays readable: few motes over the face, none in its middle third, and all of them small and faint.
    @Test(arguments: [(360.0, 220.0), (280.0, 420.0), (320.0, 200.0)])
    func thePhonesMotesKeepTheFaceReadable(width: Double, height: Double) {
        let layout = CompanionCosmicV2Layout.layout(width: width, height: height)!
        let dust = CompanionCosmicV3Orbit.dust(for: layout, particles: CompanionCosmicV2Orbit.phoneMoteCount)
        var poses = CompanionCosmicV3Orbit.allocatePoses(count: dust.count)
        for state in [CompanionVoiceIndicatorState.idle, .listen, .think, .speak] {
            let input = CompanionVoiceIndicatorInput(state: state, muted: false, level: 0.85, reducedMotion: false, fallbackColor: "cyan")
            var clock = CompanionCosmicV2Clock(state: state)
            var morph = CompanionCosmicV3Morph(state: state)
            var most = 0, nearest = 1.0, coverage = 0.0, faintEnough = true, contained = true
            for frame in 0...600 {
                clock.step(nowMs: Double(frame) * 1000 / 60, input: input)
                morph.step(clock: clock)
                guard frame.isMultiple(of: 30) else { continue }
                CompanionCosmicV3Orbit.evaluatePoses(dust: dust, poses: &poses, layout: layout, clock: clock, corona: 1, morph: morph)
                let visible = poses.filter { $0.alpha > 0.001 }
                contained = contained && visible.allSatisfy { hypot(($0.x - layout.cx) / layout.rx, ($0.y - layout.cy) / layout.ry) <= 1 }
                let face = visible.filter(\.overFace)
                most = max(most, face.count)
                nearest = face.reduce(nearest) { min($0, hypot($1.x - layout.cx, $1.y - layout.cy) / layout.pictureR) }
                coverage = max(coverage, face.reduce(0) { $0 + $1.alpha * $1.r * $1.r } / (layout.pictureR * layout.pictureR))
                // The caps ease in over the first 0.08 of depth in front of the face.
                faintEnough = faintEnough && face.allSatisfy {
                    $0.z < 0.08 || ($0.alpha <= Spec.maxFaceAlpha + 1e-9 && $0.r <= Spec.maxFaceRadiusPx + 1e-9)
                }
            }
            #expect((1...24).contains(most), "\(state): \(most) motes over the face")
            #expect(nearest > 1.0 / 3, "\(state): a mote came within \(nearest) of the face's centre")
            #expect(coverage <= Spec.maxFaceCoverage, "\(state): \(coverage) of the face covered")
            #expect(faintEnough, "\(state): a mote over the face is too large or too bright")
            #expect(contained, "\(state): a visible mote left the stage")
        }
    }

    @Test func compactPillShowsTwoRingsAndWideStagesThree() {
        let pill = CompanionCosmicV2Layout.layout(width: 56, height: 56)!
        let pillRings = Set(CompanionCosmicV3Orbit.dust(for: pill).map(\.ring).filter { $0 >= 0 })
        #expect(pill.tier == .s && pillRings == [0, 1] && Spec.tierRings(.s).map(\.id) == [.a, .c])
        let phone = CompanionCosmicV2Layout.layout(width: 390, height: 220)!
        #expect(Set(CompanionCosmicV3Orbit.dust(for: phone).map(\.ring).filter { $0 >= 0 }) == [0, 1, 2])
        // Ring B is retrograde; A and C are prograde.
        #expect(Spec.rings.map(\.dir) == [1, -1, 1])
    }
}
