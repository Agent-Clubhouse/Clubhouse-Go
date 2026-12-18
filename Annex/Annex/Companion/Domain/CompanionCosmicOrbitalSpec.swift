import Foundation

// Cosmic orbital indicator: the shared desktop/phone visual and motion spec (#1044).
// Port of desktop Agent-Clubhouse/Clubhouse src/shared/voice/cosmic-orbital-spec.ts, spec v1.0.0
// (merge 2352786a548d7c55568dc2c3068f934a91ed63a4). When the desktop bumps `specVersion`, port the new
// numbers here, refresh Tests/CompanionDomainTests/Fixtures/cosmic-orbital-fixtures.golden.json, and bump.
//
// Intent (abridged from the spec): the avatar is a planet seen from slightly above. Dust lives on tilted
// orbital rings on different planes; each ring's rear arc passes BEHIND the opaque avatar, its front arc
// sweeps beneath the face. Depth reads from size, parallax, focus and light, all neutral at z = 0. No glows,
// rims, halos or bars as decoration. States move the same particles continuously; at call start the swirl
// visibly spirals into the rings. Particle counts and sprite technique are per-platform choices; geometry,
// the front/back rule, depth-cue curves, state responses and variants are not.

nonisolated enum CompanionCosmicRingID: String, CaseIterable, Equatable, Sendable {
    case a = "A"
    case b = "B"
    case c = "C"
}

nonisolated struct CompanionCosmicRingSpec: Equatable, Sendable {
    let id: CompanionCosmicRingID
    /// Ring centre radius as a fraction of the ring span [spanLo, spanHi].
    let radiusFrac: Double
    /// Radial half-thickness of the dust volume, as a fraction of the span (triangular distribution).
    let thicknessFrac: Double
    /// Screen-plane tilt of the line of nodes, degrees (+ = clockwise), capped at asin(0.5 / a).
    let nodeDeg: Double
    /// Target projected minor half-axis of the REAR arc, as a fraction of the avatar radius.
    let rearFrac: Double
    /// Multiplier on the front-arc face clearance, so each ring's front arc passes at its own height.
    let frontLift: Double
    /// +1 prograde (counter-clockwise seen from the front), -1 retrograde.
    let dir: Double
    /// Angular speed in rad per orbit-phase unit while on the ring.
    let speed: Double
    /// Curl turbulence coupling in listen (0 = razor line, 1 = loose cloud).
    let scatter: Double
    /// Luminance multiplier in listen.
    let alpha: Double
}

nonisolated enum CompanionCosmicOrbitalSpec {
    static let specVersion = "1.0.0"
    static let seed: UInt32 = 1208

    // MARK: stage
    static let containmentRx = 0.47
    static let containmentRy = 0.46
    static let maxReachX = 2.6
    static let edgeFadeBand = 0.24
    static let tierParticlesS = 320
    static let tierParticlesM = 1200
    static let tierParticlesL = 2800

    // MARK: families
    static let fluidHaloShare = 0.35

    // MARK: rings
    static let rings: [CompanionCosmicRingSpec] = [
        CompanionCosmicRingSpec(id: .a, radiusFrac: 0.26, thicknessFrac: 0.07, nodeDeg: -24, rearFrac: 0.62, frontLift: 1.0, dir: 1, speed: 0.3, scatter: 0.42, alpha: 1.0),
        CompanionCosmicRingSpec(id: .b, radiusFrac: 0.52, thicknessFrac: 0.08, nodeDeg: 16, rearFrac: 0.5, frontLift: 1.18, dir: -1, speed: 0.22, scatter: 0.48, alpha: 0.95),
        CompanionCosmicRingSpec(id: .c, radiusFrac: 0.86, thicknessFrac: 0.12, nodeDeg: -7, rearFrac: 0.4, frontLift: 1.36, dir: 1, speed: 0.13, scatter: 0.72, alpha: 0.85),
    ]

    /// Rings shown per tier (the 56 pt pill keeps A and C so each still reads as an arc).
    static func tierRings(_ tier: CompanionCosmicV2Tier) -> [CompanionCosmicRingSpec] {
        switch tier {
        case .s: [rings[0], rings[2]]
        case .m, .l: rings
        }
    }

    static let spanLoMul = 1.12
    static let spanHiMul = 0.86
    static let spanMinWidth = 0.18
    static let focalMul = 1.7
    static let focalAdd = 0.9
    static let listenRadiusMul = 0.97
    static let speakRadiusMul = 1.05
    static let listenEcc = 0.015
    static let speakEcc = 0.03
    static let librationListenDeg = 3.0
    static let librationSpeakDeg = 5.0
    static let refDensity = 0.45
    static let densityGainMin = 0.32

    // MARK: front/back rule
    static let frontClear = 1.3
    static let frontMaxNdc = 0.6
    static let legacyClearDiscMul = 1.06

    // MARK: depth cues
    static let sizePerspExp = 0.6
    static let sizeMin = 0.62
    static let sizeMax = 1.55
    static let sizeZTilt = 0.05
    static let lightBase = 0.84
    static let lightZSlope = 0.16
    static let lightFrontEmit = 0.16
    static let lightFrontEmitExp = 1.5
    static let rearShadow = 0.35
    static let rearShadowFromR = 1.0
    static let rearShadowToR = 1.35
    static let rearShadowZRamp = 0.12
    static let focusFrontGain = 0.95
    static let focusFrontExp = 1.4
    static let focusRearGain = 0.3
    static let focusRearExp = 1.6
    static let defocusGrow = 0.7
    static let defocusDimExp = 1.4
    static let softFrom = 0.4
    static let softTo = 0.6

    // MARK: states
    static let weightTauS = 0.16
    static let morphTauS = 1.15
    static let modifierTauS = 0.18
    static let callStartSweepNdc = 0.5
    static let mutedCoronaDim = 0.45
    static let mutedRingScatterCalm = 0.6

    // MARK: variants
    static let reduceMotionMaxFps = 12.0
    static let reduceMotionSpeed = 0.22

    // MARK: face safety
    static let maxFaceRadiusPx = 1.48
    static let maxFaceAlpha = 0.48
    static let maxFaceCoverage = 0.025
}

/// One comparison fixture from the spec: render the same frames on both platforms.
nonisolated struct CompanionCosmicFixture: Equatable, Sendable {
    nonisolated enum State: String, Equatable, Sendable {
        case idle, connecting, listen, speak, think
    }

    struct Entry: Equatable, Sendable {
        let fromS: Double
        let state: State
        let level: Double
    }

    let id: String
    let width: Double
    let height: Double
    let dpr: Double
    let backdrop: CompanionCosmicV2RGB
    let agentColor: String
    let initials: String
    let highContrast: Bool
    let reducedMotion: Bool
    let muted: Bool
    let seed: UInt32
    let timeline: [Entry]
    let captureAtS: [Double]

    func stateAt(_ t: Double) -> Entry {
        var cur = timeline[0]
        for e in timeline where t >= e.fromS { cur = e }
        return cur
    }

    static let dark = CompanionCosmicV2RGB(r: 30, g: 30, b: 46)
    static let light = CompanionCosmicV2RGB(r: 239, g: 241, b: 245)
    static let call: [Entry] = [
        Entry(fromS: 0, state: .connecting, level: 0),
        Entry(fromS: 3, state: .listen, level: 0.1),
        Entry(fromS: 7, state: .speak, level: 0.7),
        Entry(fromS: 11, state: .listen, level: 0.1),
    ]
    static let listen: [Entry] = [Entry(fromS: 0, state: .listen, level: 0.1)]
    static let speak: [Entry] = [Entry(fromS: 0, state: .speak, level: 0.7)]

    private static func make(
        _ id: String, _ w: Double, _ h: Double, _ dpr: Double, _ bg: CompanionCosmicV2RGB,
        _ timeline: [Entry], _ capture: [Double],
        highContrast: Bool = false, reducedMotion: Bool = false, muted: Bool = false
    ) -> CompanionCosmicFixture {
        CompanionCosmicFixture(
            id: id, width: w, height: h, dpr: dpr, backdrop: bg, agentColor: "#e86f51", initials: "NV",
            highContrast: highContrast, reducedMotion: reducedMotion, muted: muted, seed: CompanionCosmicOrbitalSpec.seed,
            timeline: timeline, captureAtS: capture
        )
    }

    static let all: [CompanionCosmicFixture] = [
        make("call-dark-wide", 1000, 360, 1, dark, call, [2, 4, 6, 9, 13]),
        make("call-light-wide", 1000, 360, 1, light, call, [6, 9]),
        make("compact-pill-dark", 56, 56, 2, dark, call, [6, 9]),
        make("ax-large-dark", 1400, 400, 2, dark, listen, [5]),
        make("narrow-dark", 320, 420, 2, dark, listen, [5]),
        make("high-contrast-dark", 1000, 360, 1, dark, speak, [5], highContrast: true),
        make("high-contrast-light", 1000, 360, 1, light, speak, [5], highContrast: true),
        make("reduce-motion-dark", 1000, 360, 1, dark, call, [6, 12], reducedMotion: true),
        make("muted-dark", 1000, 360, 1, dark, listen, [5], muted: true),
        make("muted-light", 1000, 360, 1, light, listen, [5], muted: true),
    ]
}
