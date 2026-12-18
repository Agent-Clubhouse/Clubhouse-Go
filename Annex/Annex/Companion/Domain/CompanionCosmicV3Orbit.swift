import Foundation

// Cosmic V3 orbital rings: per-mote state targets, morph timebase, ring front/back solve, depth cues.
// Port of desktop indicator-v3/indicator-v3-orbit.ts + indicator-v3-state.ts at Agent-Clubhouse/Clubhouse
// 2352786a5 (spec v1.0.0, see CompanionCosmicOrbitalSpec). Reuses the V2 layout, clock and palette, which
// already match the desktop. Pure and deterministic; zero per-frame allocations when reusing the pose buffer.
//
// Every mote carries four orbital targets [idle, listen, think, speak]. In the call states (listen/speak)
// non-crossing motes travel one of three tilted rings (two in the pill): the rear arc rises above and passes
// behind the opaque avatar, the front arc sweeps beneath it. Transitions blend each mote's own orbital
// parameters with the morph weights (tau 1.15 s of visual time), so connecting -> listen spirals the swirl
// into the rings without a cross-fade or pop.

nonisolated struct CompanionCosmicV3Target: Equatable, Sendable {
    var a: Double
    var inc: Double
    var omega: Double
    var ecc: Double
    var argPeri: Double
    var phaseOffset: Double
    var scatter: Double
    var alphaScale: Double
    var sizeScale: Double
    var librationAmp: Double

    static let neutral = CompanionCosmicV3Target(
        a: 1, inc: 0, omega: 0, ecc: 0, argPeri: 0, phaseOffset: 0, scatter: 1, alphaScale: 1, sizeScale: 1, librationAmp: 0
    )
}

nonisolated struct CompanionCosmicV3Mote: Equatable, Sendable {
    let index: Int
    let family: CompanionCosmicV2OrbitFamily
    let crossing: Bool
    /// 0, 1 or 2: the 3D plane used for the speak harmonic phase.
    let orbitalPlane: Int
    /// Index into `CompanionCosmicOrbitalSpec.tierRings(tier)` in listen/speak, or -1 for loose dust.
    let ring: Int
    let theta0: Double
    let kepler: Double
    let ringKepler: Double
    let dir: Double
    let librationFreq: Double
    let librationPhase: Double
    let baseRadiusPx: Double
    let brightness: Double
    let tint: CompanionCosmicV2Tint
    let idle: CompanionCosmicV3Target
    let listen: CompanionCosmicV3Target
    let think: CompanionCosmicV3Target
    let speak: CompanionCosmicV3Target
}

nonisolated struct CompanionCosmicV3Pose: Equatable, Sendable {
    var x: Double
    var y: Double
    var z: Double
    var persp: Double
    var r: Double
    var alpha: Double
    var insideDisc: Bool
    var occluded: Bool
    var overFace: Bool
    /// Depth-of-field focus cue: 0 in focus at the face plane, 1 fully defocused.
    var blur: Double

    static let empty = CompanionCosmicV3Pose(
        x: 0, y: 0, z: 0, persp: 1, r: 0, alpha: 0, insideDisc: false, occluded: false, overFace: false, blur: 0
    )
}

/// Visual-time morph of the orbital parameters plus the ring phase accumulated in the call states.
nonisolated struct CompanionCosmicV3Morph: Equatable, Sendable {
    var weights: CompanionVoiceIndicatorWeights
    var lastVisualTime: Double?
    var ringPhase: Double
    var lastOrbitPhase: Double?

    init(state: CompanionVoiceIndicatorState = .idle) {
        var w = CompanionVoiceIndicatorWeights(idle: 0, listen: 0, think: 0, speak: 0)
        w[state] = 1
        weights = w
        lastVisualTime = nil
        ringPhase = 0
        lastOrbitPhase = nil
    }

    mutating func step(clock: CompanionCosmicV2Clock) {
        guard let lastVisual = lastVisualTime else {
            weights = clock.weights
            lastVisualTime = clock.visualTime
            ringPhase = clock.orbitPhase * (clock.weights.listen + clock.weights.speak)
            lastOrbitPhase = clock.orbitPhase
            return
        }
        let dt = max(0, clock.visualTime - lastVisual)
        if dt <= 0 { return }
        let dOrbit = max(0, clock.orbitPhase - (lastOrbitPhase ?? clock.orbitPhase))
        let tau = CompanionCosmicOrbitalSpec.morphTauS
        typealias K = CompanionCosmicV2Clock
        let w0 = K.approach(weights.idle, clock.weights.idle, dt: dt, tau: tau)
        let w1 = K.approach(weights.listen, clock.weights.listen, dt: dt, tau: tau)
        let w2 = K.approach(weights.think, clock.weights.think, dt: dt, tau: tau)
        let w3 = K.approach(weights.speak, clock.weights.speak, dt: dt, tau: tau)
        let sum = w0 + w1 + w2 + w3
        let d = sum != 0 ? sum : 1
        weights = CompanionVoiceIndicatorWeights(idle: w0 / d, listen: w1 / d, think: w2 / d, speak: w3 / d)
        lastVisualTime = clock.visualTime
        ringPhase += dOrbit * (weights.listen + weights.speak)
        lastOrbitPhase = clock.orbitPhase
    }
}

nonisolated enum CompanionCosmicV3Orbit {
    typealias Spec = CompanionCosmicOrbitalSpec
    typealias Layout = CompanionCosmicV2Layout
    static let deg = Double.pi / 180.0
    static let tau = Double.pi * 2.0
    static let maxPlanePushNdc = CompanionCosmicV2Contract.maxPlanePushNdc

    // MARK: Population

    static func tierParticles(_ tier: CompanionCosmicV2Tier) -> Int {
        switch tier {
        case .s: Spec.tierParticlesS
        case .m: Spec.tierParticlesM
        case .l: Spec.tierParticlesL
        }
    }

    static let familyOrder: [CompanionCosmicV2OrbitFamily] = [.halo, .beltA, .beltB, .outer, .crossingA, .crossingB]

    static func familyCounts(total: Int) -> [CompanionCosmicV2OrbitFamily: Int] {
        var counts: [CompanionCosmicV2OrbitFamily: Int] = [:]
        var placed = 0
        for fam in familyOrder where fam != .halo {
            let n = Int((Double(total) * CompanionCosmicV2Orbit.familyShare(fam)).rounded(.toNearestOrAwayFromZero))
            counts[fam] = n
            placed += n
        }
        counts[.halo] = max(0, total - placed)
        return counts
    }

    private static func interleave(_ counts: [CompanionCosmicV2OrbitFamily: Int]) -> [CompanionCosmicV2OrbitFamily] {
        let total = familyOrder.reduce(0) { $0 + (counts[$1] ?? 0) }
        var placed: [CompanionCosmicV2OrbitFamily: Int] = [:]
        var out: [CompanionCosmicV2OrbitFamily] = []
        out.reserveCapacity(total)
        guard total > 0 else { return out }
        for i in 1...total {
            var pick = CompanionCosmicV2OrbitFamily.halo
            var lag = -Double.infinity
            for f in familyOrder {
                let c = counts[f] ?? 0
                let p = placed[f] ?? 0
                let d = Double(c * i) / Double(total) - Double(p)
                if p < c && d > lag {
                    lag = d
                    pick = f
                }
            }
            placed[pick, default: 0] += 1
            out.append(pick)
        }
        return out
    }

    // MARK: Math helpers (match the desktop exactly)

    @inline(__always) static func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double { min(hi, max(lo, v)) }

    @inline(__always) static func smoothstep(_ e0: Double, _ e1: Double, _ x: Double) -> Double {
        if e1 <= e0 { return x >= e1 ? 1 : 0 }
        let t = clamp((x - e0) / (e1 - e0), 0, 1)
        return t * t * (3 - 2 * t)
    }

    @inline(__always) private static func unwrapNear(_ angle: Double, _ ref: Double) -> Double {
        var d = (angle - ref).truncatingRemainder(dividingBy: tau)
        if d > Double.pi { d -= tau }
        if d < -Double.pi { d += tau }
        return ref + d
    }

    @inline(__always) private static func pickTint(_ t: Double) -> CompanionCosmicV2Tint {
        if t < 0.55 { return .primary }
        if t < 0.75 { return .secondary }
        if t < 0.87 { return .analogous }
        if t < 0.95 { return .flare }
        return .spark
    }

    @inline(__always) private static func sign(_ v: Double) -> Double { v > 0 ? 1 : (v < 0 ? -1 : 0) }

    /// Arrival streams while connecting (desktop `connectingGather`).
    @inline(__always)
    static func connectingGather(index: Int, time: Double) -> (offset: Double, alpha: Double) {
        let raw = (time / 9 + Double(index) * 0.61803398875).truncatingRemainder(dividingBy: 1)
        let phase = (raw + 1).truncatingRemainder(dividingBy: 1)
        let inward = smoothstep(0.08, 0.84, phase)
        let reset = smoothstep(0.9, 1, phase)
        return (
            offset: (1 - inward) * (1 - reset) + reset,
            alpha: smoothstep(0, 0.08, phase) * (1 - smoothstep(0.84, 0.9, phase))
        )
    }

    // MARK: Ring geometry

    static func ringSpan(_ L: Layout) -> (lo: Double, hi: Double) {
        let lo = L.minOrbitNdc * Spec.spanLoMul
        let hi = max(lo + Spec.spanMinWidth, L.maxReachX * Spec.spanHiMul)
        return (lo, hi)
    }

    static func ringFocalNdc(_ L: Layout) -> Double {
        let hi = ringSpan(L).hi
        let aMax = hi * (1 + Spec.rings[Spec.rings.count - 1].thicknessFrac)
        return max(aMax * Spec.focalMul, aMax + Spec.focalAdd)
    }

    @inline(__always) private static func perspAt(_ F: Double, _ z: Double) -> Double { F / max(0.5, F - z) }

    static func ringMinorAxes(a: Double, inc: Double, F: Double) -> (rear: Double, front: Double) {
        let b = a * cos(inc)
        let zc = a * sin(inc)
        return (b * perspAt(F, -zc), b * perspAt(F, zc))
    }

    private static func bisectInc(_ lo: Double, _ hi: Double, _ f: (Double) -> Double) -> Double {
        var a = lo
        var b = hi
        for _ in 0..<28 {
            let mid = (a + b) / 2
            if f(mid) > 0 { a = mid } else { b = mid }
        }
        return (a + b) / 2
    }

    /// Solve inclination so the rear minor axis is `rearNdc` while the front stays in [frontMin, frontMax].
    static func solveRingInc(a: Double, F: Double, rearNdc: Double, frontMin: Double, frontMax: Double) -> Double {
        let hiInc = 88 * deg
        let loInc = max(8 * deg, asin(clamp(a / F, 0, 0.99)))
        var inc = bisectInc(8 * deg, hiInc) { ringMinorAxes(a: a, inc: $0, F: F).rear - rearNdc }
        inc = clamp(inc, loInc, hiInc)
        if ringMinorAxes(a: a, inc: inc, F: F).front > frontMax {
            inc = bisectInc(loInc, hiInc) { ringMinorAxes(a: a, inc: $0, F: F).front - frontMax }
        }
        if ringMinorAxes(a: a, inc: inc, F: F).front < frontMin {
            inc = bisectInc(loInc, hiInc) { ringMinorAxes(a: a, inc: $0, F: F).front - frontMin }
        }
        return inc
    }

    struct SaturnBounds {
        let innerLo, innerHi, outerLo, outerHi, ringIncRad, ringOmegaRad: Double
    }

    static func saturnRingBounds(_ L: Layout) -> SaturnBounds {
        let wide = L.maxReachX > 1.18
        let minA = L.minOrbitNdc
        let maxX = max(minA + 0.24, L.maxReachX * 0.94)
        let clearDiscNdc = L.pictureNdc * 1.08 + maxPlanePushNdc * 1.25
        let ringIncRad = (wide ? 70.0 : 52.0) * deg
        let ringOmegaRad = -14 * deg
        let minForClear = clearDiscNdc / max(0.25, cos(ringIncRad) * 0.92)
        let innerLo = wide ? min(maxX * 0.52, max(minA * 1.16, minForClear)) : max(minA * 1.06, minA + 0.02)
        let outerHi = max(innerLo + 0.28, maxX * 0.95)
        let span = outerHi - innerLo
        return SaturnBounds(
            innerLo: innerLo, innerHi: innerLo + span * 0.42, outerLo: innerLo + span * 0.60, outerHi: outerHi,
            ringIncRad: ringIncRad, ringOmegaRad: ringOmegaRad
        )
    }

    private static func solveCrossingInc(_ a: Double, _ targetFrac: Double, _ L: Layout) -> Double {
        let targetFrontY = clamp(targetFrac, 0.55, 0.85) * L.pictureNdc
        let c0 = clamp(targetFrontY / a, 0.08, 0.55)
        let s0 = sqrt(max(0.01, 1 - c0 * c0))
        let perspEst = L.focalNdc / max(0.5, L.focalNdc - a * s0)
        let cosInc = clamp(targetFrontY / (a * perspEst), 0.08, 0.52)
        return acos(cosInc)
    }

    private static func clampNonCrossingInc(_ rawInc: Double, _ a: Double, _ ecc: Double, _ clearDiscNdc: Double, _ ryLimit: Double = 0.94) -> Double {
        let rMin = max(0.05, a * (1 - ecc) * 0.94)
        let rMax = max(0.05, a * (1 + ecc))
        let maxInc = acos(clamp(clearDiscNdc / rMin, 0.16, 0.97))
        let minInc = acos(clamp(ryLimit / rMax, 0.16, 0.98))
        return minInc <= maxInc ? clamp(rawInc, minInc, maxInc) : maxInc
    }

    // MARK: Dust

    /// Deterministic V3 mote population. `particles` overrides the spec tier count (a per-platform choice).
    static func dust(for L: Layout, seed: UInt32 = Spec.seed, particles: Int? = nil) -> [CompanionCosmicV3Mote] {
        var rng = CompanionMulberry32(seed: seed)
        let counts = familyCounts(total: particles ?? tierParticles(L.tier))
        let order = interleave(counts)
        let wide = L.maxReachX > 1.18
        let minA = L.minOrbitNdc
        let maxX = max(minA + 0.24, L.maxReachX * 0.94)
        let maxCircle = max(minA + 0.14, 0.94)
        let sizeScale = clamp(L.unit / 95, 0.56, 1.0)
        let clearDiscNdc = L.pictureNdc * 1.08 + maxPlanePushNdc * 1.25
        let saturn = saturnRingBounds(L)
        let rings = Spec.tierRings(L.tier)
        let span = ringSpan(L)
        let ringF = ringFocalNdc(L)
        let frontMin = L.pictureNdc * Spec.frontClear + L.maxInnerSpriteNdc
        var ringCount = rings.map { _ in 0 }
        ringCount[0] += Int((Double(counts[.halo] ?? 0) * (1 - Spec.fluidHaloShare)).rounded(.toNearestOrAwayFromZero))
        ringCount[rings.count == 3 ? 1 : 0] += counts[.beltA] ?? 0
        ringCount[rings.count - 1] += (counts[.beltB] ?? 0) + (counts[.outer] ?? 0)
        let ringGain: [Double] = rings.enumerated().map { i, r in
            let circumferencePx = tau * (span.lo + r.radiusFrac * (span.hi - span.lo)) * L.unit
            return clamp(Spec.refDensity / max(1e-6, Double(ringCount[i]) / circumferencePx), Spec.densityGainMin, 1)
        }

        var motes: [CompanionCosmicV3Mote] = []
        motes.reserveCapacity(order.count)

        for idx in 0..<order.count {
            let family = order[idx]
            let theta0 = rng.next() * tau
            let u1 = rng.next()
            let u2 = rng.next()
            let u3 = rng.next()
            let u4 = rng.next()
            let tint = pickTint(rng.next())
            let emitter = (tint == .flare || tint == .spark) ? rng.next() < 0.28 : rng.next() < 0.06
            let orbitalPlane = idx % 3
            let crossing = family == .crossingA || family == .crossingB

            let baseRadiusPx: Double
            let brightness: Double
            var dir = 1.0
            var librationFreq = 2.0
            var librationPhase = 0.0

            // 1) IDLE target (loose V2 swirl)
            let idleA: Double
            let idleInc: Double
            let idleOmega: Double
            var idleScatter = 0.88
            var idleLibAmp = 13 * deg

            switch family {
            case .halo:
                idleA = minA * 1.04 + pow(u1, 1.75) * max(0.08, maxCircle - minA * 1.04)
                idleInc = clampNonCrossingInc((26 + (u2 - 0.5) * 18) * deg, idleA, 0.02, clearDiscNdc, 0.96)
                idleOmega = ((u3 - 0.5) * 84) * deg
                idleScatter = 1.0
                idleLibAmp = 16 * deg
                librationFreq = 1
                librationPhase = u4 * tau
                baseRadiusPx = (emitter ? 2.3 + u4 * 1.1 : 1.0 + u4 * 1.05) * sizeScale
                brightness = emitter ? 0.88 + u4 * 0.12 : 0.58 + u4 * 0.32
            case .beltA, .beltB:
                let isA = family == .beltA
                let lo = max(minA * 1.04, min(maxX * 0.65, minA * (isA ? 1.15 : 1.28)))
                let hi = max(lo + 0.06, maxX * (isA ? 0.92 : 0.95))
                let bandT = 0.55 * pow(u1, 1.35) + 0.45 * (isA ? 0.42 + (u1 - 0.5) * 0.34 : 0.62 + (u1 - 0.5) * 0.36)
                idleA = lo + clamp(bandT, 0, 1) * max(0.08, hi - lo)
                let baseIncDeg: Double = wide ? (isA ? 70 : 73) : (isA ? 48 : 54)
                idleInc = clampNonCrossingInc((baseIncDeg + (u2 - 0.5) * 7.5) * deg, idleA, 0.03, clearDiscNdc, 0.93)
                idleOmega = ((isA ? -12 : 15) + (u3 - 0.5) * 7.5) * deg
                dir = isA ? 1 : -1
                idleScatter = 0.85
                idleLibAmp = (isA ? 13 : 14) * deg
                librationFreq = 2
                librationPhase = isA ? 0 : 1.95
                baseRadiusPx = (emitter ? 2.4 + u4 * 1.1 : 1.0 + u4 * 1.1) * sizeScale
                brightness = emitter ? 0.9 + u4 * 0.1 : 0.62 + u4 * 0.34
            case .outer:
                let lo = max(minA * 1.08, min(maxX * 0.72, max(minA * 1.35, 0.78)))
                let hi = max(lo + 0.06, maxX * 0.96)
                idleA = lo + pow(u1, 0.85) * max(0.08, hi - lo)
                let rawInc = (wide ? 64 + (u2 - 0.5) * 18 : 34 + (u2 - 0.5) * 20) * deg
                idleInc = clampNonCrossingInc(rawInc, idleA, 0.03, clearDiscNdc, 0.95)
                idleOmega = ((u3 - 0.5) * (wide ? 28 : 76)) * deg
                idleScatter = 0.95
                idleLibAmp = 11 * deg
                librationFreq = 1
                librationPhase = 3.1
                baseRadiusPx = (emitter ? 2.2 + u4 * 1.0 : 0.85 + u4 * 0.9) * sizeScale
                brightness = emitter ? 0.78 + u4 * 0.14 : 0.44 + u4 * 0.3
            case .crossingA, .crossingB:
                let isA = family == .crossingA
                let lo = minA * 1.16
                let hi = min(maxX * 0.68, max(lo + 0.18, wide ? minA * 2.85 : maxCircle))
                idleA = lo + pow(u1, 1.05) * max(0.06, hi - lo)
                let targetFrac = (isA ? 0.62 : 0.72) + (u2 - 0.5) * 0.16
                idleInc = solveCrossingInc(idleA, targetFrac, L)
                idleOmega = ((isA ? -18 : 22) + (u3 - 0.5) * 6.5) * deg
                dir = isA ? 1 : -1
                idleScatter = 0.36
                idleLibAmp = 12 * deg
                librationFreq = isA ? 2 : 1
                librationPhase = isA ? 0.7 : 2.6
                baseRadiusPx = (emitter ? 1.85 + u4 * 0.45 : 1.05 + u4 * 0.65) * sizeScale
                brightness = emitter ? 0.92 + u4 * 0.08 : 0.74 + u4 * 0.24
            }

            let idleTarget = CompanionCosmicV3Target(
                a: idleA, inc: idleInc, omega: idleOmega, ecc: crossing ? 0.015 : 0.02 + u2 * 0.02, argPeri: u3 * tau,
                phaseOffset: 0, scatter: idleScatter, alphaScale: 1.0, sizeScale: 1.0, librationAmp: idleLibAmp
            )

            let radialRank = clamp((idleA - minA) / max(0.2, maxX - minA), 0, 1)

            // Ring membership: the innermost fluid-halo share stays loose; other non-crossing motes ride a ring.
            var ringIdx = -1
            if !crossing && !(family == .halo && u1 < Spec.fluidHaloShare) {
                if family == .halo { ringIdx = 0 }
                else if family == .beltA { ringIdx = rings.count == 3 ? 1 : 0 }
                else { ringIdx = rings.count - 1 }
            }
            let ringSpec: CompanionCosmicRingSpec? = ringIdx >= 0 ? rings[ringIdx] : nil
            let ur1 = rng.next()
            let ur2 = rng.next()
            let ur3 = rng.next()
            if let ringSpec { dir = ringSpec.dir }

            // 2) LISTEN target (tilted ring volumes; fluid halo stays loose near the rim)
            let listenTarget: CompanionCosmicV3Target
            var speakRingTarget: CompanionCosmicV3Target?
            if let ringSpec {
                let width = span.hi - span.lo
                let aRing = span.lo + ringSpec.radiusFrac * width + (ur1 + ur2 - 1) * ringSpec.thicknessFrac * width
                let rearNdc = ringSpec.rearFrac * L.pictureNdc * (0.8 + 0.4 * ur3)
                let ringFrontMin = min(frontMin * ringSpec.frontLift, max(frontMin, Spec.frontMaxNdc)) * (0.97 + 0.06 * ur2)
                let gain = ringGain[ringIdx]
                let nodeCap = asin(clamp(0.5 / max(0.05, aRing), 0, 1)) / deg
                let nodeDeg = sign(ringSpec.nodeDeg) * min(abs(ringSpec.nodeDeg), nodeCap) + (u3 - 0.5) * 4
                let omega = unwrapNear(nodeDeg * deg, idleOmega)
                let listenA = max(minA * 1.06, aRing * Spec.listenRadiusMul)
                let speakA = max(minA * 1.06, aRing * Spec.speakRadiusMul)
                let sweep = ringSpec.dir * clamp((Spec.callStartSweepNdc * (0.85 + 0.3 * ur3)) / max(0.3, aRing), 0.15, 0.9)
                listenTarget = CompanionCosmicV3Target(
                    a: listenA,
                    inc: solveRingInc(a: listenA, F: ringF, rearNdc: rearNdc, frontMin: max(frontMin, ringFrontMin), frontMax: Spec.frontMaxNdc),
                    omega: omega, ecc: Spec.listenEcc, argPeri: u4 * Double.pi, phaseOffset: sweep,
                    scatter: ringSpec.scatter, alphaScale: ringSpec.alpha * gain, sizeScale: 1.0,
                    librationAmp: Spec.librationListenDeg * deg
                )
                speakRingTarget = CompanionCosmicV3Target(
                    a: speakA,
                    inc: solveRingInc(a: speakA, F: ringF, rearNdc: rearNdc, frontMin: max(frontMin * 1.08, ringFrontMin), frontMax: Spec.frontMaxNdc),
                    omega: omega, ecc: Spec.speakEcc, argPeri: u4 * Double.pi, phaseOffset: sweep + ringSpec.dir * 0.1,
                    scatter: min(1, ringSpec.scatter + 0.06), alphaScale: ringSpec.alpha * gain * 1.08, sizeScale: 1.04,
                    librationAmp: Spec.librationSpeakDeg * deg
                )
            } else if crossing {
                let listenA = max(minA * 1.16, idleA * 0.96)
                let targetFrac = 0.64 + (u2 - 0.5) * 0.16
                listenTarget = CompanionCosmicV3Target(
                    a: listenA, inc: solveCrossingInc(listenA, targetFrac, L),
                    omega: unwrapNear((-6 + (u3 - 0.5) * 8) * deg, idleOmega), ecc: 0.02, argPeri: 0,
                    phaseOffset: clamp((idleA - listenA) * 0.45 / max(0.6, listenA), -0.35, 0.35),
                    scatter: 0.24, alphaScale: 0.64, sizeScale: 0.9, librationAmp: 5 * deg
                )
            } else {
                let discLo = minA * 1.05
                let discHi = max(discLo + 0.18, min(maxX * 0.76, wide ? 1.65 : maxCircle * 0.92))
                let listenA = discLo + pow(radialRank, 1.15) * (discHi - discLo)
                let listenEcc = 0.025 + u2 * 0.02
                let rawListenInc = (wide ? 48 + (u2 - 0.5) * 7 : 34 + (u2 - 0.5) * 7) * deg
                listenTarget = CompanionCosmicV3Target(
                    a: listenA, inc: clampNonCrossingInc(rawListenInc, listenA, listenEcc, clearDiscNdc, 0.92),
                    omega: unwrapNear((-5 + (u3 - 0.5) * 6) * deg, idleOmega), ecc: listenEcc, argPeri: u4 * Double.pi,
                    phaseOffset: clamp((idleA - listenA) * 0.45 / max(0.6, listenA), -0.35, 0.35),
                    scatter: 0.9, alphaScale: 0.6, sizeScale: 0.90, librationAmp: 6 * deg
                )
            }

            // 3) THINK target (crisp coaxial Saturn bands with a Cassini gap)
            let thinkTarget: CompanionCosmicV3Target
            if crossing {
                let thinkA = max(minA * 1.18, idleA * 1.02)
                let targetFrac = 0.66 + (u2 - 0.5) * 0.14
                thinkTarget = CompanionCosmicV3Target(
                    a: thinkA, inc: solveCrossingInc(thinkA, targetFrac, L),
                    omega: unwrapNear(saturn.ringOmegaRad + (u3 - 0.5) * 2.4 * deg, idleOmega), ecc: 0.035, argPeri: 0,
                    phaseOffset: clamp(((idleA - thinkA) * 0.5 + 0.25) / max(0.7, thinkA), -0.4, 0.4),
                    scatter: 0.06, alphaScale: 0.90, sizeScale: 0.84, librationAmp: 3.5 * deg
                )
            } else {
                let isInner = radialRank < 0.54
                let localT = isInner ? radialRank / 0.54 : (radialRank - 0.54) / 0.46
                let crispT = clamp(0.15 * localT + 0.85 * smoothstep(0, 1, localT), 0.01, 0.99)
                let thinkA = isInner
                    ? saturn.innerLo + crispT * (saturn.innerHi - saturn.innerLo)
                    : saturn.outerLo + crispT * (saturn.outerHi - saturn.outerLo)
                let thinkEcc = 0.045
                let rawThinkInc = saturn.ringIncRad + (u2 - 0.5) * 2.0 * deg
                thinkTarget = CompanionCosmicV3Target(
                    a: thinkA, inc: clampNonCrossingInc(rawThinkInc, thinkA, thinkEcc, clearDiscNdc, 0.93),
                    omega: unwrapNear(saturn.ringOmegaRad + (u3 - 0.5) * 2.6 * deg, idleOmega), ecc: thinkEcc, argPeri: 0,
                    phaseOffset: clamp(((idleA - thinkA) * 0.55 + (isInner ? 0.32 : -0.28)) / max(0.7, thinkA), -0.42, 0.42),
                    scatter: 0.06, alphaScale: isInner ? 1.08 : 0.98, sizeScale: 0.84, librationAmp: 4.0 * deg
                )
            }

            // 4) SPEAK target (the same rings, expanded, flexing with the voice)
            let speakTarget: CompanionCosmicV3Target
            if let speakRingTarget {
                speakTarget = speakRingTarget
            } else if !crossing {
                var t = listenTarget
                t.a = listenTarget.a * 1.04
                t.phaseOffset = listenTarget.phaseOffset + 0.12
                t.scatter = 1.0
                t.alphaScale = 0.8
                t.sizeScale = 1.0
                t.librationAmp = 8 * deg
                speakTarget = t
            } else {
                let isA = family == .crossingA
                let speakA = max(minA * 1.18, idleA)
                let targetFrac = (isA ? 0.63 : 0.73) + (u2 - 0.5) * 0.14
                speakTarget = CompanionCosmicV3Target(
                    a: speakA, inc: solveCrossingInc(speakA, targetFrac, L),
                    omega: unwrapNear(((isA ? -26 : 26) + (u3 - 0.5) * 4) * deg, idleOmega), ecc: 0.05,
                    argPeri: isA ? 0 : Double.pi * 0.5,
                    phaseOffset: clamp(((idleA - speakA) * 0.45 + (isA ? 0.24 : -0.24)) / max(0.7, speakA), -0.38, 0.38),
                    scatter: 0.20, alphaScale: 1.0, sizeScale: 0.96, librationAmp: 8 * deg
                )
            }

            let kr = rng.next()
            let kepler = (0.14 / pow(max(0.35, idleA), 1.5)) * (0.85 + 0.3 * kr)
            let ringKepler = ringSpec.map { $0.speed * (0.92 + 0.16 * kr) } ?? kepler

            motes.append(CompanionCosmicV3Mote(
                index: idx, family: family, crossing: crossing,
                orbitalPlane: ringIdx >= 0 ? min(2, ringIdx) : orbitalPlane,
                ring: ringIdx, theta0: theta0, kepler: kepler, ringKepler: ringKepler, dir: dir,
                librationFreq: librationFreq, librationPhase: librationPhase,
                baseRadiusPx: baseRadiusPx, brightness: brightness, tint: tint,
                idle: idleTarget, listen: listenTarget, think: thinkTarget, speak: speakTarget
            ))
        }
        return motes
    }

    // MARK: Pose

    @inline(__always)
    static func blended(_ m: CompanionCosmicV3Mote, _ w: CompanionVoiceIndicatorWeights) -> CompanionCosmicV3Target {
        let wI = w.idle, wL = w.listen, wT = w.think, wS = w.speak
        let tI = m.idle, tL = m.listen, tT = m.think, tS = m.speak
        return CompanionCosmicV3Target(
            a: wI * tI.a + wL * tL.a + wT * tT.a + wS * tS.a,
            inc: wI * tI.inc + wL * tL.inc + wT * tT.inc + wS * tS.inc,
            omega: wI * tI.omega + wL * tL.omega + wT * tT.omega + wS * tS.omega,
            ecc: wI * tI.ecc + wL * tL.ecc + wT * tT.ecc + wS * tS.ecc,
            argPeri: wI * tI.argPeri + wL * tL.argPeri + wT * tT.argPeri + wS * tS.argPeri,
            phaseOffset: wI * tI.phaseOffset + wL * tL.phaseOffset + wT * tT.phaseOffset + wS * tS.phaseOffset,
            scatter: wI * tI.scatter + wL * tL.scatter + wT * tT.scatter + wS * tS.scatter,
            alphaScale: wI * tI.alphaScale + wL * tL.alphaScale + wT * tT.alphaScale + wS * tS.alphaScale,
            sizeScale: wI * tI.sizeScale + wL * tL.sizeScale + wT * tT.sizeScale + wS * tS.sizeScale,
            librationAmp: wI * tI.librationAmp + wL * tL.librationAmp + wT * tT.librationAmp + wS * tS.librationAmp
        )
    }

    /// Per-frame values shared by every mote (hoisted out of the inner loop).
    struct FrameContext {
        let ringFocal: Double
        let minSafeR: Double
        let zRef: Double
        let clearDiscNdc: Double
    }

    static func frameContext(_ L: Layout) -> FrameContext {
        FrameContext(
            ringFocal: ringFocalNdc(L),
            minSafeR: L.pictureNdc + L.maxInnerSpriteNdc + maxPlanePushNdc * 1.25 + 0.015,
            zRef: max(0.65, 0.55 * L.maxReachX),
            clearDiscNdc: L.pictureNdc * Spec.legacyClearDiscMul + maxPlanePushNdc * 1.25
        )
    }

    @inline(__always)
    static func motePose(
        _ m: CompanionCosmicV3Mote,
        layout L: Layout,
        context ctx: FrameContext,
        clock: CompanionCosmicV2Clock,
        corona: Double,
        weights: CompanionVoiceIndicatorWeights,
        ringPhase: Double
    ) -> CompanionCosmicV3Pose {
        let wI = weights.idle, wL = weights.listen, wT = weights.think, wS = weights.speak
        let amp = clock.motionAmp
        let reduced = amp < 0.3
        let gather = connectingGather(index: m.index, time: clock.connectingTime)
        let gatherWeight = clock.connectingWeight

        var b = blended(m, weights)
        if m.ring >= 0 { b.scatter *= 1 - Spec.mutedRingScatterCalm * clock.mutedWeight }

        let theta = m.theta0 + b.phaseOffset + m.dir * (m.kepler * clock.orbitPhase + (m.ringKepler - m.kepler) * ringPhase)

        let eccEff = clamp(b.ecc + wS * (m.crossing ? 0.015 : 0.048) * clock.envFast * amp, 0, 0.22)
        let rEllip = b.a * (1 - eccEff * cos(theta - b.argPeri))

        let speakHarmonic = sin(2 * theta - clock.pulsePhase + Double(m.orbitalPlane) * 2.0943951)
        let listenWave = sin(7.2 * b.a + clock.pulsePhase)
        let thinkShimmer = sin(2 * theta - 3.6 * b.a + clock.thinkPhase)

        let flexScale = m.crossing ? 0.28 : 1.0
        let voiceFlex = wS * (0.012 + 0.046 * clock.envFast + 0.052 * clock.envSlow) * speakHarmonic * amp * flexScale
        let voiceExpand = wS * (0.015 + 0.048 * clock.envSlow) * amp * flexScale
        let listenPulse = -wL * 0.008 * listenWave * amp * b.scatter
        let thinkPulse = wT * 0.004 * thinkShimmer * amp * b.scatter

        let breathOffset = (clock.cloudScale - 1) * min(b.a, 0.32) * amp * (1 - 0.7 * wT)
        let gatherOffset = reduced || m.crossing ? 0 : gatherWeight * gather.offset * 0.65
        let rEff = max(ctx.minSafeR, rEllip + breathOffset + voiceFlex + voiceExpand + listenPulse + thinkPulse + gatherOffset)

        let cosT = cos(theta)
        let sinT = sin(theta)
        let u0 = rEff * cosT
        let v0 = rEff * sinT

        let flow = CompanionCosmicV2Orbit.curl(u0, v0, clock.fluidPhase, h: 1e-3)
        let tangSwirl = (wT * 0.005 * thinkShimmer + (wS + wL) * 0.008 * clock.envSlow) * amp * b.scatter
        let curlPush = maxPlanePushNdc * amp * b.scatter
        var du = flow.vx * curlPush - sinT * tangSwirl
        var dv = flow.vy * curlPush + cosT * tangSwirl
        let pushMag = hypot(du, dv)
        let maxPush = m.crossing ? maxPlanePushNdc * 0.45 : maxPlanePushNdc
        if pushMag > maxPush && pushMag > 0 {
            let k = maxPush / pushMag
            du *= k
            dv *= k
        }
        let u = u0 + du
        let v = v0 + dv

        var inc = b.inc + wS * (m.crossing ? 0 : 0.012 * clock.envSlow * amp * sin(clock.pulsePhase + Double(m.orbitalPlane)))
        if !m.crossing {
            // Idle/think orbits (and loose dust) encircle the disc; ring motes are released in proportion to
            // the call-state weight, since their solved targets already keep the front arc clear of the face.
            let safeCos = clamp(ctx.clearDiscNdc / max(0.05, rEff * 0.94), 0.14, 0.98)
            let release = m.ring >= 0 ? wL + wS : 0
            let maxSafeInc = acos(safeCos) + (Double.pi / 2 - acos(safeCos)) * release
            if inc > maxSafeInc { inc = maxSafeInc }
        }
        let cosI = cos(inc)
        let sinI = sin(inc)
        let x1 = u
        let y1 = v * cosI
        let z = v * sinI

        let omega = b.omega + b.librationAmp * sin(clock.yawPhase * m.librationFreq + m.librationPhase)
        let cosO = cos(omega)
        let sinO = sin(omega)
        let x2 = x1 * cosO - y1 * sinO
        let y2 = x1 * sinO + y1 * cosO

        let focal = (wI + wT) * L.focalNdc + (wL + wS) * ctx.ringFocal
        let persp = focal / max(0.5, focal - z)
        let sx = L.cx + x2 * persp * L.unit
        let sy = L.cy + y2 * persp * L.unit

        // Depth cues, all neutral at z = 0.
        let zCue = tanh(z / ctx.zRef)
        let sizeDepth = clamp(pow(persp, Spec.sizePerspExp), Spec.sizeMin, Spec.sizeMax) * (1 + Spec.sizeZTilt * zCue)
        let alphaDepth = Spec.lightBase + Spec.lightZSlope * zCue
        let frontEmit = zCue > 0 ? Spec.lightFrontEmit * pow(zCue, Spec.lightFrontEmitExp) : 0
        let blur = z >= 0
            ? clamp(pow(zCue, Spec.focusFrontExp) * Spec.focusFrontGain, 0, 1)
            : clamp(pow(-zCue, Spec.focusRearExp) * Spec.focusRearGain, 0, 1)
        let defocusGrow = 1 + Spec.defocusGrow * blur
        let defocusDim = 1 / pow(defocusGrow, Spec.defocusDimExp)

        var drawR = m.baseRadiusPx * b.sizeScale * sizeDepth * defocusGrow

        let availRx = L.rx - drawR
        let availRy = L.ry - drawR
        var edgeFade = 0.0
        if availRx > 1 && availRy > 1 {
            let ellipD = hypot((sx - L.cx) / availRx, (sy - L.cy) / availRy)
            edgeFade = CompanionCosmicV2Orbit.radialFade(d: ellipD, edge: 1.0, band: Spec.edgeFadeBand)
        }

        let speakGlow = wS * (0.10 + 0.32 * clock.envFast) * (0.5 + 0.5 * speakHarmonic - 0.32)
        let listenGlow = wL * 0.08 * (0.5 + 0.5 * listenWave - 0.45)
        let thinkGlow = wT * 0.09 * thinkShimmer
        let idleBreath = wI * (1 - gatherWeight) * 0.07 * sin(clock.thinkPhase)
        let waveGain = max(0.45, 1 + (speakGlow + listenGlow + thinkGlow + idleBreath) * amp)

        let effectiveCorona = 1 - (1 - corona) * (0.3 + 0.7 * amp)
        let coronaBlend = smoothstep(L.minOrbitNdc * 1.08, L.minOrbitNdc * 1.32, b.a)
        let outerCorona = 1 - (1 - effectiveCorona) * coronaBlend
        let arrivalAlpha = reduced ? clock.connectingFade : gather.alpha
        let arrivalGain = 1 + gatherWeight * (arrivalAlpha - 1)
        var alpha = arrivalGain * b.alphaScale * m.brightness * (alphaDepth + frontEmit) * defocusDim * waveGain * edgeFade * outerCorona

        let dist = hypot(sx - L.cx, sy - L.cy)
        let insideDisc = dist < L.pictureR
        let occluded = z < 0 && insideDisc
        let overFace = z >= 0 && insideDisc

        if z < 0 {
            let shade = (1 - smoothstep(L.pictureR * Spec.rearShadowFromR, L.pictureR * Spec.rearShadowToR, dist))
                * smoothstep(0, Spec.rearShadowZRamp, -z)
            alpha *= 1 - Spec.rearShadow * shade
        }

        if z > 0 {
            let outsideBlend = smoothstep(L.pictureR, L.pictureR * 1.24, dist)
            if outsideBlend < 1 {
                let strength = (1 - outsideBlend) * smoothstep(0, 0.08, z)
                let radialFaceFade = smoothstep(L.pictureR * 0.34, L.pictureR * 0.94, dist)
                let faceAlpha = min(Spec.maxFaceAlpha, alpha * (0.42 + 0.52 * radialFaceFade))
                alpha += (faceAlpha - alpha) * strength
                let cappedR = min(drawR, Spec.maxFaceRadiusPx, L.pictureR * 0.072)
                drawR += (cappedR - drawR) * strength
            }
        }

        return CompanionCosmicV3Pose(
            x: sx, y: sy, z: z, persp: persp, r: drawR, alpha: clamp(alpha, 0, 1),
            insideDisc: insideDisc, occluded: occluded, overFace: overFace, blur: blur
        )
    }

    static func allocatePoses(count: Int) -> [CompanionCosmicV3Pose] {
        Array(repeating: .empty, count: count)
    }

    static func evaluatePoses(
        dust: [CompanionCosmicV3Mote],
        poses: inout [CompanionCosmicV3Pose],
        layout: Layout,
        clock: CompanionCosmicV2Clock,
        corona: Double,
        morph: CompanionCosmicV3Morph
    ) {
        let ctx = frameContext(layout)
        let n = min(dust.count, poses.count)
        poses.withUnsafeMutableBufferPointer { out in
            dust.withUnsafeBufferPointer { motes in
                for i in 0..<n {
                    out[i] = motePose(
                        motes[i], layout: layout, context: ctx, clock: clock, corona: corona,
                        weights: morph.weights, ringPhase: morph.ringPhase
                    )
                }
            }
        }
    }

    /// Cross-fade weight from the crisp sprite to the defocus sprite for a pose's blur.
    @inline(__always)
    static func softMix(_ blur: Double) -> Double {
        if blur <= Spec.softFrom { return 0 }
        if blur >= Spec.softTo { return 1 }
        let x = (blur - Spec.softFrom) / (Spec.softTo - Spec.softFrom)
        return x * x * (3 - 2 * x)
    }
}
