import Foundation

// Cosmic V2 3D orbital geometry, perspective projection, depth ordering,
// occlusion against the avatar disc, and face-density budget.
// Port of desktop src/renderer/features/dispatcher/voice/indicator-v2/indicator-v2-orbit.ts
// and shared curl/radialFade from indicator-field.ts (PR #5200, aeaa03228).
// Pure, deterministic, zero per-frame allocations when reusing the pose buffer.

nonisolated enum CompanionCosmicV2OrbitFamily: String, CaseIterable, Equatable, Hashable, Sendable {
    case halo
    case beltA
    case beltB
    case outer
    case crossingA
    case crossingB
}

nonisolated struct CompanionCosmicV2Mote: Equatable, Sendable {
    let index: Int
    let family: CompanionCosmicV2OrbitFamily
    let crossing: Bool
    /// Semi-major axis in isotropic NDC (>= layout.minOrbitNdc).
    let a: Double
    /// Initial orbital angle in radians.
    let theta0: Double
    /// Keplerian angular rate: (0.14 / a^1.5) * jitter, integrated with orbitPhase.
    let kepler: Double
    /// Orbit direction (+1 prograde, -1 retrograde).
    let dir: Double
    /// Orbital inclination in radians (0 = face-on, pi/2 = edge-on).
    let inc: Double
    /// Precomputed cos(inc) and sin(inc) for fast per-frame projection.
    let cosInc: Double
    let sinInc: Double
    /// Base ascending node angle in screen plane (radians).
    let omega0: Double
    /// Integer precession multiplier when circulating (-1, 0, or 1).
    let precessRate: Double
    /// Libration half-amplitude in radians for wide belts (0 when circulating).
    let librationAmp: Double
    /// Integer libration frequency multiplier on yawPhase (0, 1, or 2).
    let librationFreq: Double
    /// Libration phase offset in radians.
    let librationPhase: Double
    /// Base sprite radius in points at z = 0 before perspective modulation.
    let baseRadiusPx: Double
    /// Per-mote base opacity multiplier.
    let brightness: Double
    /// Which palette tint sprite to stamp.
    let tint: CompanionCosmicV2Tint
    /// Per-mote curl coupling (gentler on crossing lanes to protect middle-third exclusion).
    let curlScale: Double
}

nonisolated struct CompanionCosmicV2Pose: Equatable, Sendable {
    /// Screen position in points.
    var x: Double
    var y: Double
    /// Depth in isotropic NDC (> 0 toward viewer / front bucket, < 0 behind avatar / rear bucket).
    var z: Double
    /// Perspective factor f / (f - z).
    var persp: Double
    /// Sprite draw radius in points.
    var r: Double
    /// Final opacity in [0, 1] after z-depth, elliptical edge fade, corona, wave gain, and face cap.
    var alpha: Double
    /// True when screen position lies inside the avatar disc (dist < pictureR).
    var insideDisc: Bool
    /// True when behind the avatar (z < 0) and inside the avatar disc.
    var occluded: Bool
    /// True when in front of the avatar (z >= 0) and inside the avatar disc.
    var overFace: Bool

    static let empty = CompanionCosmicV2Pose(
        x: 0, y: 0, z: 0, persp: 1, r: 0, alpha: 0,
        insideDisc: false, occluded: false, overFace: false
    )
}

nonisolated struct CompanionCosmicV2FaceMetrics: Equatable, Sendable {
    let frontCount: Int
    let occludedCount: Int
    let alphaWeightedCoverage: Double
    let maxFaceRadiusPx: Double
    let maxFaceAlpha: Double
    let minFrontDistFrac: Double
}

nonisolated enum CompanionCosmicV2Orbit {
    static let defaultSeed: UInt32 = 1208
    static let deg = Double.pi / 180.0

    /// Maximum face-over mote draw radius in points.
    static let maxFaceRadiusPx = 1.48
    /// Maximum face-over mote opacity.
    static let maxFaceAlpha = 0.48
    /// Minimum screen distance fraction of pictureR for crossing motes on front pass (middle-third exclusion).
    static let middleThirdFrac = 1.0 / 3.0
    /// Maximum alpha-weighted disc area coverage by front-face motes (2.5%).
    static let maxFaceCoverage = 0.025

    /// Single constant controlling the phone stage (tier M, minDim <= 300 pt) mote budget.
    /// Tuned to 900 so phone portrait density matches desktop poster delicacy.
    static let phoneMoteCount = 900

    static func tierParticles(_ tier: CompanionCosmicV2Tier) -> Int {
        switch tier {
        case .s: 320
        case .m: phoneMoteCount
        case .l: 2800
        }
    }

    static func faceCountCap(_ tier: CompanionCosmicV2Tier) -> Int {
        switch tier {
        case .s: 10
        case .m: 24
        case .l: 40
        }
    }

    static func familyShare(_ family: CompanionCosmicV2OrbitFamily) -> Double {
        switch family {
        case .halo: 0.364
        case .beltA: 0.24
        case .beltB: 0.19
        case .outer: 0.13
        case .crossingA: 0.044
        case .crossingB: 0.032
        }
    }

    /// Exact stratified family counts summing to `tierParticles(tier)`.
    static func familyCounts(for tier: CompanionCosmicV2Tier) -> [CompanionCosmicV2OrbitFamily: Int] {
        let total = tierParticles(tier)
        var counts: [CompanionCosmicV2OrbitFamily: Int] = [:]
        var placed = 0
        for fam in CompanionCosmicV2OrbitFamily.allCases where fam != .halo {
            let n = Int((Double(total) * familyShare(fam)).rounded())
            counts[fam] = n
            placed += n
        }
        counts[.halo] = max(0, total - placed)
        return counts
    }

    /// Spread families evenly through the array (largest remainder first).
    private static func interleaveFamilies(_ counts: [CompanionCosmicV2OrbitFamily: Int]) -> [CompanionCosmicV2OrbitFamily] {
        let families = CompanionCosmicV2OrbitFamily.allCases
        let total = families.reduce(0) { $0 + (counts[$1] ?? 0) }
        var placed: [CompanionCosmicV2OrbitFamily: Int] = [:]
        for f in families { placed[f] = 0 }

        var out: [CompanionCosmicV2OrbitFamily] = []
        out.reserveCapacity(total)
        for i in 1...max(1, total) {
            if total == 0 { break }
            var pick: CompanionCosmicV2OrbitFamily = .halo
            var lag = -Double.infinity
            for f in families {
                let target = counts[f] ?? 0
                let current = placed[f] ?? 0
                let d = (Double(target * i) / Double(total)) - Double(current)
                if current < target && d > lag {
                    lag = d
                    pick = f
                }
            }
            placed[pick] = (placed[pick] ?? 0) + 1
            out.append(pick)
        }
        return out
    }

    @inline(__always)
    private static func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
        min(hi, max(lo, v))
    }

    @inline(__always)
    private static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        if edge1 <= edge0 { return x >= edge1 ? 1.0 : 0.0 }
        let t = clamp((x - edge0) / (edge1 - edge0), 0.0, 1.0)
        return t * t * (3.0 - 2.0 * t)
    }

    @inline(__always)
    private static func pickTint(_ t: Double) -> CompanionCosmicV2Tint {
        if t < 0.55 { return .primary }
        if t < 0.75 { return .secondary }
        if t < 0.87 { return .analogous }
        if t < 0.95 { return .flare }
        return .spark
    }

    /// Desktop stream function ψ(x, y, t) for divergence-free curl flow.
    @inline(__always)
    static func streamFn(_ x: Double, _ y: Double, _ t: Double) -> Double {
        sin(1.7 * x + 0.6 * t) * cos(1.3 * y - 0.4 * t) + 0.5 * sin(2.9 * y + 1.1 * x + 0.3 * t)
    }

    /// Central-difference curl (∂ψ/∂y, -∂ψ/∂x) matching desktop `indicator-field.ts`.
    @inline(__always)
    static func curl(_ x: Double, _ y: Double, _ t: Double, h: Double = 1e-3) -> (vx: Double, vy: Double) {
        let inv = 1.0 / (2.0 * h)
        let dy = (streamFn(x, y + h, t) - streamFn(x, y - h, t)) * inv
        let dx = (streamFn(x + h, y, t) - streamFn(x - h, y, t)) * inv
        return (vx: dy, vy: -dx)
    }

    /// Alpha falloff: 1 inside `edge - band`, easing smoothly to strictly 0 at `edge`.
    @inline(__always)
    static func radialFade(d: Double, edge: Double, band: Double) -> Double {
        if d >= edge { return 0.0 }
        if d <= edge - band { return 1.0 }
        let x = (edge - d) / band
        return x * x * (3.0 - 2.0 * x)
    }

    /// Generate the deterministic 3D orbital mote population for a V2 layout and seed.
    /// Every mote satisfies `a >= layout.minOrbitNdc`, guaranteeing z = 0 crossings occur outside the avatar disc.
    static func dust(for layout: CompanionCosmicV2Layout, seed: UInt32 = defaultSeed) -> [CompanionCosmicV2Mote] {
        var rand = CompanionMulberry32(seed: seed)
        let counts = familyCounts(for: layout.tier)
        let order = interleaveFamilies(counts)
        let wide = layout.maxReachX > 1.18
        let minA = layout.minOrbitNdc
        let maxX = max(minA + 0.2, layout.maxReachX * 0.94)
        let maxCircle = max(minA + 0.14, 0.94)
        // Tier L keeps exact desktop sizeScale (unit / 95); tier M phone stages tighten sizeScale
        // gently (unit / 132) so portrait dust reads as fine and airy as the desktop poster.
        let sizeScale = layout.tier == .m
            ? clamp(layout.unit / 132.0, 0.56, 1.0)
            : clamp(layout.unit / 95.0, 0.56, 1.0)
        let clearDiscNdc = layout.pictureNdc * 1.04 + CompanionCosmicV2Contract.maxPlanePushNdc * 0.5

        var motes: [CompanionCosmicV2Mote] = []
        motes.reserveCapacity(order.count)

        for idx in 0..<order.count {
            let family = order[idx]
            let theta0 = rand.next() * Double.pi * 2.0
            let u1 = rand.next()
            let u2 = rand.next()
            let u3 = rand.next()
            let u4 = rand.next()
            let tint = pickTint(rand.next())
            let emitter = (tint == .flare || tint == .spark) ? (rand.next() < 0.28) : (rand.next() < 0.06)

            let a: Double
            let inc: Double
            let omega0: Double
            var precessRate = 0.0
            var librationAmp = 0.0
            var librationFreq = 0.0
            var librationPhase = 0.0
            var dir = 1.0
            let baseRadiusPx: Double
            let brightness: Double
            let curlScale: Double
            var crossing = false

            switch family {
            case .halo:
                a = minA + pow(u1, 1.75) * max(0.08, maxCircle - minA)
                let maxCos = clamp(clearDiscNdc / (a * 0.94), 0.2, 0.98)
                let maxInc = acos(maxCos)
                inc = clamp((26.0 + (u2 - 0.5) * 18.0) * deg, 12.0 * deg, max(14.0 * deg, maxInc))
                omega0 = (u3 * 360.0 - 180.0) * deg
                precessRate = u4 < 0.5 ? 1.0 : -1.0
                baseRadiusPx = (emitter ? 2.3 + u4 * 1.1 : 1.0 + u4 * 1.05) * sizeScale
                brightness = emitter ? 0.88 + u4 * 0.12 : 0.58 + u4 * 0.32
                curlScale = 1.0

            case .beltA, .beltB:
                let isA = family == .beltA
                let lo = max(minA * 1.02, min(maxX * 0.65, minA * (isA ? 1.15 : 1.28)))
                let hi = max(lo + 0.06, maxX * (isA ? 0.92 : 0.95))
                let bandT = 0.55 * pow(u1, 1.35) + 0.45 * (isA ? 0.42 + (u1 - 0.5) * 0.34 : 0.62 + (u1 - 0.5) * 0.36)
                a = lo + clamp(bandT, 0.0, 1.0) * max(0.08, hi - lo)
                let baseIncDeg = wide ? (isA ? 70.0 : 73.0) : (isA ? 48.0 : 54.0)
                let rawInc = (baseIncDeg + (u2 - 0.5) * 7.5) * deg
                let minCosForClear = clamp(clearDiscNdc / (a * 0.94), 0.18, 0.96)
                let maxInc = acos(minCosForClear)
                let maxCosForRy = clamp(0.92 / a, 0.18, 0.98)
                let minInc = acos(maxCosForRy)
                inc = clamp(rawInc, min(minInc, maxInc), max(minInc, maxInc))

                let baseOmegaDeg = isA ? -12.0 : 15.0
                omega0 = (baseOmegaDeg + (u3 - 0.5) * 7.5) * deg
                dir = isA ? 1.0 : -1.0

                if a > 0.98 {
                    librationAmp = (isA ? 13.0 : 14.0) * deg
                    librationFreq = 2.0
                    librationPhase = isA ? 0.0 : 1.95
                } else {
                    precessRate = isA ? 1.0 : -1.0
                }

                baseRadiusPx = (emitter ? 2.4 + u4 * 1.1 : 1.0 + u4 * 1.1) * sizeScale
                brightness = emitter ? 0.9 + u4 * 0.1 : 0.62 + u4 * 0.34
                curlScale = 0.85

            case .outer:
                let lo = max(minA * 1.08, min(maxX * 0.72, max(minA * 1.35, 0.78)))
                let hi = max(lo + 0.06, maxX * 0.98)
                a = lo + pow(u1, 0.85) * max(0.08, hi - lo)
                let rawInc = (wide ? 64.0 + (u2 - 0.5) * 18.0 : 34.0 + (u2 - 0.5) * 20.0) * deg
                let minCosForClear = clamp(clearDiscNdc / (a * 0.94), 0.16, 0.96)
                let maxInc = acos(minCosForClear)
                let maxCosForRy = clamp(0.95 / a, 0.16, 0.98)
                let minInc = acos(maxCosForRy)
                inc = clamp(rawInc, min(minInc, maxInc), max(minInc, maxInc))

                omega0 = ((u3 - 0.5) * (wide ? 28.0 : 360.0)) * deg
                if a > 0.98 {
                    librationAmp = 11.0 * deg
                    librationFreq = 1.0
                    librationPhase = 3.1
                } else {
                    precessRate = 1.0
                }

                baseRadiusPx = (emitter ? 2.2 + u4 * 1.0 : 0.85 + u4 * 0.9) * sizeScale
                brightness = emitter ? 0.78 + u4 * 0.14 : 0.44 + u4 * 0.3
                curlScale = 0.95

            case .crossingA, .crossingB:
                crossing = true
                let isA = family == .crossingA
                let lo = minA * 1.14
                let hi = min(maxX * 0.68, max(lo + 0.18, wide ? minA * 2.95 : maxCircle))
                a = lo + pow(u1, 1.05) * max(0.06, hi - lo)

                let targetFrac = (isA ? 0.62 : 0.72) + (u2 - 0.5) * 0.18
                let targetFrontY = clamp(targetFrac, 0.53, 0.85) * layout.pictureNdc
                let c0 = clamp(targetFrontY / a, 0.08, 0.55)
                let s0 = sqrt(max(0.01, 1.0 - c0 * c0))
                let perspEst = layout.focalNdc / max(0.5, layout.focalNdc - a * s0)
                let cosInc = clamp(targetFrontY / (a * perspEst), 0.08, 0.52)
                inc = acos(cosInc)

                let baseOmegaDeg = isA ? -18.0 : 22.0
                omega0 = (baseOmegaDeg + (u3 - 0.5) * 6.5) * deg
                dir = isA ? 1.0 : -1.0

                if a > 0.98 {
                    librationAmp = 14.0 * deg
                    librationFreq = isA ? 2.0 : 1.0
                    librationPhase = isA ? 0.7 : 2.6
                } else {
                    precessRate = isA ? 1.0 : -1.0
                }

                baseRadiusPx = (emitter ? 1.85 + u4 * 0.45 : 1.05 + u4 * 0.65) * sizeScale
                brightness = emitter ? 0.92 + u4 * 0.08 : 0.74 + u4 * 0.24
                curlScale = 0.36
            }

            let kepler = (0.14 / pow(max(0.35, a), 1.5)) * (0.85 + 0.3 * rand.next())

            motes.append(CompanionCosmicV2Mote(
                index: idx,
                family: family,
                crossing: crossing,
                a: a,
                theta0: theta0,
                kepler: kepler,
                dir: dir,
                inc: inc,
                cosInc: cos(inc),
                sinInc: sin(inc),
                omega0: omega0,
                precessRate: precessRate,
                librationAmp: librationAmp,
                librationFreq: librationFreq,
                librationPhase: librationPhase,
                baseRadiusPx: baseRadiusPx,
                brightness: brightness,
                tint: tint,
                curlScale: curlScale
            ))
        }

        return motes
    }

    static func allocatePoses(count: Int) -> [CompanionCosmicV2Pose] {
        Array(repeating: CompanionCosmicV2Pose.empty, count: count)
    }

    /// Compute a single mote's exact 3D pose and screen projection for this frame.
    @inline(__always)
    static func motePose(
        _ m: CompanionCosmicV2Mote,
        layout L: CompanionCosmicV2Layout,
        clock: CompanionCosmicV2Clock,
        corona: Double = 1.0
    ) -> CompanionCosmicV2Pose {
        let wI = clock.weights.idle
        let wL = clock.weights.listen
        let wT = clock.weights.think
        let wS = clock.weights.speak
        let amp = clock.motionAmp
        let maxPlanePush = CompanionCosmicV2Contract.maxPlanePushNdc

        let theta = m.theta0 + m.dir * m.kepler * clock.orbitPhase

        let speakPhase = 7.2 * m.a - clock.pulsePhase
        let listenPhase = 7.2 * m.a + clock.pulsePhase
        let speakWave = sin(speakPhase)
        let listenWave = sin(listenPhase)
        let thinkArms = sin(2.0 * theta - 4.5 * m.a + clock.thinkPhase)

        let radialPulse =
            (wS * (0.008 + 0.012 * clock.envFast) * speakWave
                - wL * 0.009 * listenWave
                + wT * 0.01 * thinkArms) * amp * m.curlScale

        let breathOffset = (clock.cloudScale - 1.0) * min(m.a, 0.38) * amp
        let minSafeR = L.pictureNdc + L.maxInnerSpriteNdc + maxPlanePush * 1.25 + 0.01
        let rEff = max(minSafeR, m.a + breathOffset + radialPulse)

        let cosT = cos(theta)
        let sinT = sin(theta)
        let u0 = rEff * cosT
        let v0 = rEff * sinT

        let flow = curl(u0, v0, clock.fluidPhase)
        let tangSwirl = (wT * 0.016 * thinkArms + (wS + wL) * 0.01 * clock.envSlow) * amp * m.curlScale
        let curlPush = 0.024 * amp * m.curlScale
        var du = flow.vx * curlPush - sinT * tangSwirl
        var dv = flow.vy * curlPush + cosT * tangSwirl
        let pushMag = hypot(du, dv)
        let maxPush = m.crossing ? maxPlanePush * 0.45 : maxPlanePush
        if pushMag > maxPush && pushMag > 0 {
            let k = maxPush / pushMag
            du *= k
            dv *= k
        }

        let u = u0 + du
        let v = v0 + dv

        // 1) Tilt around X-axis (line of nodes) by inclination `inc`.
        let x1 = u
        let y1 = v * m.cosInc
        let z = v * m.sinInc

        // 2) Rotate in the screen plane by ascending node Omega (circulating or librating).
        let omega = m.librationAmp > 0
            ? m.omega0 + m.librationAmp * sin(clock.yawPhase * m.librationFreq + m.librationPhase)
            : m.omega0 + clock.yawPhase * m.precessRate
        let cosO = cos(omega)
        let sinO = sin(omega)
        let x2 = x1 * cosO - y1 * sinO
        let y2 = x1 * sinO + y1 * cosO

        // 3) True isotropic perspective projection: s = F / (F - z).
        let persp = L.focalNdc / max(0.5, L.focalNdc - z)
        let sx = L.cx + x2 * persp * L.unit
        let sy = L.cy + y2 * persp * L.unit

        // 4) Continuous z-only depth cues.
        let zRef = max(0.65, 0.55 * L.maxReachX)
        let zCue = tanh(z / zRef)
        let sizeDepth = 0.92 + 0.36 * zCue
        let alphaDepth = 0.73 + 0.27 * zCue
        let frontEmit = zCue > 0 ? 0.16 * pow(zCue, 1.5) : 0.0

        var drawR = m.baseRadiusPx * sizeDepth

        // 5) Elliptical containment fade: strictly 0 before (rx - drawR, ry - drawR).
        let availRx = L.rx - drawR
        let availRy = L.ry - drawR
        var edgeFade = 0.0
        if availRx > 1.0 && availRy > 1.0 {
            let ellipD = hypot((sx - L.cx) / availRx, (sy - L.cy) / availRy)
            edgeFade = radialFade(d: ellipD, edge: 1.0, band: 0.24)
        }

        // 6) Travelling brightness wave + idle breath + corona dim on mute.
        let speakGlow = wS * (0.12 + 0.34 * clock.envFast) * (0.5 + 0.5 * speakWave - 0.32)
        let listenGlow = wL * 0.12 * (0.5 + 0.5 * listenWave - 0.45)
        let thinkGlow = wT * 0.14 * thinkArms
        let idleBreath = wI * 0.07 * sin(clock.thinkPhase)
        let waveGain = max(0.45, 1.0 + (speakGlow + listenGlow + thinkGlow + idleBreath) * amp)

        let effectiveCorona = 1.0 - (1.0 - corona) * (0.3 + 0.7 * amp)
        let outerCorona = m.a > L.minOrbitNdc * 1.2 ? effectiveCorona : 1.0
        var alpha = m.brightness * (alphaDepth + frontEmit) * waveGain * edgeFade * outerCorona

        // 7) Avatar disc relationship & continuous face-readability attenuation.
        let dist = hypot(sx - L.cx, sy - L.cy)
        let insideDisc = dist < L.pictureR
        let occluded = z < 0 && insideDisc
        let overFace = z >= 0 && insideDisc

        if z > 0 {
            let outsideBlend = smoothstep(L.pictureR, L.pictureR * 1.24, dist)
            if outsideBlend < 1.0 {
                let strength = (1.0 - outsideBlend) * smoothstep(0.0, 0.08, z)
                let radialFaceFade = smoothstep(L.pictureR * 0.34, L.pictureR * 0.94, dist)
                let faceAlpha = min(maxFaceAlpha, alpha * (0.42 + 0.52 * radialFaceFade))
                alpha += (faceAlpha - alpha) * strength
                let cappedR = min(drawR, maxFaceRadiusPx, L.pictureR * 0.072)
                drawR += (cappedR - drawR) * strength
            }
        }

        return CompanionCosmicV2Pose(
            x: sx,
            y: sy,
            z: z,
            persp: persp,
            r: drawR,
            alpha: clamp(alpha, 0.0, 1.0),
            insideDisc: insideDisc,
            occluded: occluded,
            overFace: overFace
        )
    }

    /// Populate the pre-allocated pose buffer for all motes in one pass (zero allocations).
    static func evaluatePoses(
        dust: [CompanionCosmicV2Mote],
        poses: inout [CompanionCosmicV2Pose],
        layout: CompanionCosmicV2Layout,
        clock: CompanionCosmicV2Clock,
        corona: Double
    ) {
        if poses.count != dust.count {
            poses = allocatePoses(count: dust.count)
        }
        for i in 0..<dust.count {
            poses[i] = motePose(dust[i], layout: layout, clock: clock, corona: corona)
        }
    }

    /// Measure exact point-space face readability metrics from an evaluated pose frame.
    static func faceMetrics(poses: [CompanionCosmicV2Pose], layout: CompanionCosmicV2Layout) -> CompanionCosmicV2FaceMetrics {
        var frontCount = 0
        var occludedCount = 0
        var weightedArea = 0.0
        var maxRadius = 0.0
        var maxAlpha = 0.0
        var minDistFrac = Double.infinity
        let discArea = Double.pi * layout.pictureR * layout.pictureR

        for p in poses {
            if p.occluded { occludedCount += 1 }
            if p.overFace && p.alpha > 0.001 {
                frontCount += 1
                weightedArea += p.alpha * Double.pi * p.r * p.r
                if p.r > maxRadius { maxRadius = p.r }
                if p.alpha > maxAlpha { maxAlpha = p.alpha }
                let distFrac = hypot(p.x - layout.cx, p.y - layout.cy) / layout.pictureR
                if distFrac < minDistFrac { minDistFrac = distFrac }
            }
        }

        return CompanionCosmicV2FaceMetrics(
            frontCount: frontCount,
            occludedCount: occludedCount,
            alphaWeightedCoverage: discArea > 0 ? weightedArea / discArea : 0.0,
            maxFaceRadiusPx: maxRadius,
            maxFaceAlpha: maxAlpha,
            minFrontDistFrac: minDistFrac
        )
    }
}
