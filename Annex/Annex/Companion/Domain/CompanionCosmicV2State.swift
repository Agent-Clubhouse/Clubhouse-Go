import Foundation

// Cosmic V2 layout, backing-store bounds, and deterministic clock/state machine.
// Port of desktop src/renderer/features/dispatcher/voice/indicator-v2/indicator-v2-state.ts
// and the shared indicator-state.ts clock/envelopes/phase integration (PR #5200, aeaa03228).
// Pure and platform-free: injectable timestamps, zero global clocks, zero DOM/UIKit.

nonisolated enum CompanionCosmicV2Contract {
    static let version = "cosmic-v2-0605"

    /// Maximum in-plane curl + swarm push in isotropic NDC (clamped per mote).
    static let maxPlanePushNdc = 0.024
    /// Maximum base emitter sprite radius in CSS/point px at desktop scale (used to derive swap-safe minOrbitNdc).
    static let maxInnerSpritePx = 3.6
    /// Minimum radial scale the cloud ever reaches (cloudScale listen = 0.94).
    static let minCloudScale = 0.94
    /// Maximum horizontal reach ratio (rx / unit) used to distribute wide tilted belts.
    static let maxWideReach = 2.6

    /// Backing store bounds: DPR <= 2, longest side <= 2400 px, total area <= 2.4M px.
    static let maxDpr = 2.0
    static let maxBackingPx = 2400
    static let maxBackingPixels = 2_400_000
    /// Below this minimum box side, the indicator draws nothing rather than overflowing.
    static let minIndicatorSize = 48

    // Timebase & smoothing constants (matching desktop indicator-state.ts)
    static let realDtMaxSeconds = 0.14
    static let reducedMinIntervalSeconds = 1.0 / 12.0
    static let reducedIntervalToleranceSeconds = 0.001
    static let reducedMotionAmp = 0.22
    static let envFastAttack = 0.042
    static let envFastRelease = 0.165
    static let envSlowAttack = 0.175
    static let envSlowRelease = 0.62
    static let stateWeightTau = 0.16
    static let modifierTau = 0.18
    static let silenceRaw = 0.04
    static let silenceHoldSeconds = 0.45
    static let aliveFloor = 0.15
}

nonisolated enum CompanionCosmicV2Tier: String, CaseIterable, Equatable, Hashable, Sendable {
    case s = "S"
    case m = "M"
    case l = "L"
}

/// Isotropic 3D stage layout for Cosmic V2.
///
/// `unit = min(rx, ry)` is 1.0 NDC in both x and y (no post-projection aspect stretch).
/// Wide stages gain horizontal extent from tilted 3D orbital rings whose major axis reaches
/// up to `maxReachX` NDC while their foreshortened minor axis stays within `1.0` NDC vertically.
nonisolated struct CompanionCosmicV2Layout: Equatable, Sendable {
    let width: Double
    let height: Double
    /// Exact centre of both the orbital volume and the avatar disc (points).
    let cx: Double
    let cy: Double
    /// Elliptical containment half-extents (points); alpha reaches strictly 0 by (rx, ry).
    let rx: Double
    let ry: Double
    /// Isotropic reference scale in points (1.0 NDC = unit points in both x and y).
    let unit: Double
    /// Horizontal half-extent in isotropic NDC (rx / unit, capped at maxWideReach).
    let maxReachX: Double
    /// Avatar disc radius in points (~56–60 on desktop stage, ~11–12 on 56 pt pill).
    let pictureR: Double
    /// Avatar disc radius in isotropic NDC (pictureR / unit).
    let pictureNdc: Double
    /// Actual worst-case inner/halo sprite radius in isotropic NDC.
    let maxInnerSpriteNdc: Double
    /// Minimum 3D orbit radius in isotropic NDC so z = 0 node crossings always occur
    /// strictly outside pictureR + sprite radius + max in-plane push.
    let minOrbitNdc: Double
    /// Perspective camera focal distance in isotropic NDC.
    let focalNdc: Double
    /// Particle LOD tier.
    let tier: CompanionCosmicV2Tier
    /// Always 0 in V2 (no bar waveform).
    let bars: Int

    /// Compute the V2 stage layout for `width` x `height` points, or nil if below `minIndicatorSize`.
    static func layout(width: Double, height: Double) -> CompanionCosmicV2Layout? {
        typealias C = CompanionCosmicV2Contract
        let w = width.isFinite ? max(0.0, width) : 0.0
        let h = height.isFinite ? max(0.0, height) : 0.0
        let minDim = Int(floor(min(w, h)))
        guard minDim >= C.minIndicatorSize else { return nil }

        let rx = 0.47 * w
        let ry = 0.46 * h
        let unit = min(rx, ry)
        let maxReachX = min(C.maxWideReach, rx / unit)

        let desktopR = min(60.0, unit * 0.31)
        let compactFloorR = min(13.0, unit * 0.43)
        let pictureR = max(desktopR, compactFloorR)
        let pictureNdc = pictureR / unit

        let sizeScale = min(1.0, max(0.56, unit / 95.0))
        let maxInnerSpriteNdc = (C.maxInnerSpritePx * sizeScale) / unit

        let safeSwapNdc = pictureNdc + maxInnerSpriteNdc + C.maxPlanePushNdc * 1.25 + 0.015
        let minOrbitNdc = safeSwapNdc / C.minCloudScale

        let maxOrbitR = max(1.0, maxReachX * 0.94)
        let focalNdc = max(3.0, maxOrbitR * 2.65)

        let tier: CompanionCosmicV2Tier = minDim <= 140 ? .s : (minDim <= 300 ? .m : .l)

        return CompanionCosmicV2Layout(
            width: w,
            height: h,
            cx: w / 2.0,
            cy: h / 2.0,
            rx: rx,
            ry: ry,
            unit: unit,
            maxReachX: maxReachX,
            pictureR: pictureR,
            pictureNdc: pictureNdc,
            maxInnerSpriteNdc: maxInnerSpriteNdc,
            minOrbitNdc: minOrbitNdc,
            focalNdc: focalNdc,
            tier: tier,
            bars: 0
        )
    }

    /// Muted mic badge placement on the lower-right rim of the avatar disc (45 deg), >= 12 pt.
    var mutedBadgeCenter: (x: Double, y: Double) {
        let offset = pictureR * 0.76
        return (x: cx + offset, y: cy + offset)
    }

    var mutedBadgeSize: Double {
        max(12.0, min(22.0, (pictureR * 0.36).rounded()))
    }
}

nonisolated struct CompanionCosmicV2BackingSize: Equatable, Sendable {
    let width: Int
    let height: Int
    let scale: Double

    /// Backing canvas dimensions for Cosmic V2:
    /// DPR capped at 2, longest side capped at 2400 px, total pixel area capped at 2.4M px.
    static func compute(width: Double, height: Double, devicePixelRatio: Double) -> CompanionCosmicV2BackingSize {
        typealias C = CompanionCosmicV2Contract
        let w = width.isFinite ? max(0.0, width) : 0.0
        let h = height.isFinite ? max(0.0, height) : 0.0
        var scale = min(C.maxDpr, (devicePixelRatio.isFinite && devicePixelRatio > 0) ? devicePixelRatio : 1.0)

        let longest = max(w, h) * scale
        if longest > Double(C.maxBackingPx) && longest > 0 {
            scale *= Double(C.maxBackingPx) / longest
        }
        let pixels = w * scale * h * scale
        if pixels > Double(C.maxBackingPixels) && pixels > 0 {
            scale *= sqrt(Double(C.maxBackingPixels) / pixels)
        }
        return CompanionCosmicV2BackingSize(
            width: max(1, Int(floor(w * scale))),
            height: max(1, Int(floor(h * scale))),
            scale: scale
        )
    }
}

/// Pure, deterministic clock and state machine for Cosmic V2, matching desktop `indicator-state.ts`.
nonisolated struct CompanionCosmicV2Clock: Equatable, Sendable {
    static let tau = 2.0 * Double.pi

    nonisolated enum StepOutcome: Equatable, Sendable {
        case anchored
        case advanced
        case throttled
    }

    /// Last counted timestamp in milliseconds, or nil before the first frame or after suspension.
    var lastMs: Double?
    var realClock: Double
    var visualTime: Double
    var envFast: Double
    var envSlow: Double
    /// [idle, listen, think, speak] weights summing to 1.
    var weights: CompanionVoiceIndicatorWeights
    /// 0..1 toward muted listening (dims outer corona; speaking is never dimmed by mic mute).
    var mutedWeight: Double
    var approvalWeight: Double
    /// 0..1 toward the connecting look (idle swirl + inward arrival streams); eases with tau 1.2 s.
    var connectingWeight: Double
    /// Visual seconds spent connecting (drives the 9 s arrival-stream cycle).
    var connectingTime: Double
    /// 0 -> 1 fade-in of the arrival streams under Reduce Motion (tau 2.4 s).
    var connectingFade: Double
    /// 1.0 normal, 0.22 under Reduce Motion, smoothed.
    var motionAmp: Double
    var silenceSeconds: Double
    var inSilenceHold: Bool
    var yawPhase: Double
    var orbitPhase: Double
    var fluidPhase: Double
    var thinkPhase: Double
    var pulsePhase: Double

    init(state: CompanionVoiceIndicatorState = .idle, reducedMotion: Bool = false, connecting: Bool = false) {
        var initialWeights = CompanionVoiceIndicatorWeights(idle: 0, listen: 0, think: 0, speak: 0)
        initialWeights[state] = 1
        self.lastMs = nil
        self.realClock = 0
        self.visualTime = 0
        self.envFast = 0
        self.envSlow = 0
        self.weights = initialWeights
        self.mutedWeight = 0
        self.approvalWeight = 0
        self.connectingWeight = connecting ? 1 : 0
        self.connectingTime = 0
        self.connectingFade = 0
        self.motionAmp = reducedMotion ? CompanionCosmicV2Contract.reducedMotionAmp : 1.0
        self.silenceSeconds = 0
        self.inSilenceHold = false
        self.yawPhase = 0
        self.orbitPhase = 0
        self.fluidPhase = 0
        self.thinkPhase = 0
        self.pulsePhase = 0
    }

    static func approach(_ from: Double, _ to: Double, dt: Double, tau: Double) -> Double {
        guard dt > 0 else { return from }
        return from + (to - from) * (1.0 - exp(-dt / tau))
    }

    static func rawLevel(_ input: CompanionVoiceIndicatorInput) -> Double {
        func clamp01(_ value: Double?) -> Double {
            guard let value, value.isFinite else { return 0 }
            return min(1.0, max(0.0, value))
        }
        switch input.state {
        case .listen:
            return input.muted ? 0.0 : clamp01(input.inputLevel ?? input.level)
        case .speak:
            return clamp01(input.outputLevel ?? input.level)
        case .idle, .think:
            return 0.0
        }
    }

    /// Phase integration rates for the current weights and envelopes.
    static func phaseRates(weights: CompanionVoiceIndicatorWeights, envFast: Double, envSlow: Double) -> (yaw: Double, orbit: Double, fluid: Double) {
        let wI = weights.idle, wL = weights.listen, wT = weights.think, wS = weights.speak
        return (
            yaw: 0.05 + wT * 0.14 + wS * 0.05,
            orbit: wI * 0.35 + wL * (0.72 + envSlow * 0.35) + wT * 1.15 + wS * (0.95 + envSlow * 0.65),
            fluid: wI * 0.3 + wL * (0.55 + envFast * 0.5) + wT * 0.75 + wS * (0.85 + envFast * 0.9)
        )
    }

    /// How bright the outer dust is: dimmed ~45% while listening muted. Speaking is never dimmed.
    var coronaAlpha: Double {
        1.0 - 0.45 * mutedWeight
    }

    /// Radial scale of the cloud per state: listen draws in, speak expands with the voice.
    var cloudScale: Double {
        weights.idle * 1.0
            + weights.listen * 0.94
            + weights.think * 1.0
            + weights.speak * (1.03 + 0.06 * envSlow + 0.04 * envFast)
    }

    /// Pause counting while hidden/offscreen/backgrounded; next frame re-anchors with 0 s catch-up.
    mutating func suspend() {
        lastMs = nil
    }

    /// Advance to `nowMs` (milliseconds). Returns `.throttled` without mutating state when Reduce Motion skips a frame.
    @discardableResult
    /// `connecting` is the desktop `connecting` state: weights target idle while the arrival streams run.
    mutating func step(nowMs: Double, input: CompanionVoiceIndicatorInput, connecting: Bool = false) -> StepOutcome {
        typealias C = CompanionCosmicV2Contract
        guard let last = lastMs, nowMs.isFinite else {
            lastMs = nowMs.isFinite ? nowMs : nil
            return .anchored
        }
        let elapsed = (nowMs - last) / 1000.0
        if input.reducedMotion && elapsed < C.reducedMinIntervalSeconds - C.reducedIntervalToleranceSeconds {
            return .throttled
        }

        let realDt = min(C.realDtMaxSeconds, max(0.0, elapsed))
        let visualDt = realDt * (input.reducedMotion ? C.reducedMotionAmp : 1.0)

        let raw = Self.rawLevel(input)
        envFast = Self.approach(envFast, raw, dt: realDt, tau: raw > envFast ? C.envFastAttack : C.envFastRelease)
        envSlow = Self.approach(envSlow, raw, dt: realDt, tau: raw > envSlow ? C.envSlowAttack : C.envSlowRelease)

        let nextIdle = Self.approach(weights.idle, input.state == .idle ? 1.0 : 0.0, dt: realDt, tau: C.stateWeightTau)
        let nextListen = Self.approach(weights.listen, input.state == .listen ? 1.0 : 0.0, dt: realDt, tau: C.stateWeightTau)
        let nextThink = Self.approach(weights.think, input.state == .think ? 1.0 : 0.0, dt: realDt, tau: C.stateWeightTau)
        let nextSpeak = Self.approach(weights.speak, input.state == .speak ? 1.0 : 0.0, dt: realDt, tau: C.stateWeightTau)
        let sum = nextIdle + nextListen + nextThink + nextSpeak
        let denom = sum > 0 ? sum : 1.0
        weights = CompanionVoiceIndicatorWeights(
            idle: nextIdle / denom,
            listen: nextListen / denom,
            think: nextThink / denom,
            speak: nextSpeak / denom
        )

        let mutedTarget = (input.state == .listen && input.muted) ? 1.0 : 0.0
        mutedWeight = Self.approach(mutedWeight, mutedTarget, dt: realDt, tau: C.modifierTau)
        approvalWeight = Self.approach(approvalWeight, input.approvalPending ? 1.0 : 0.0, dt: realDt, tau: C.modifierTau)
        motionAmp = Self.approach(motionAmp, input.reducedMotion ? C.reducedMotionAmp : 1.0, dt: realDt, tau: C.modifierTau)
        connectingWeight = Self.approach(connectingWeight, connecting ? 1.0 : 0.0, dt: realDt, tau: 1.2)
        connectingTime += connecting ? visualDt : 0.0
        connectingFade = Self.approach(connectingFade, 1.0, dt: realDt, tau: 2.4)

        let live = input.state == .speak || (input.state == .listen && !input.muted)
        silenceSeconds = (live && raw < C.silenceRaw) ? (silenceSeconds + realDt) : 0.0
        inSilenceHold = silenceSeconds >= C.silenceHoldSeconds

        let rates = Self.phaseRates(weights: weights, envFast: envFast, envSlow: envSlow)
        lastMs = nowMs
        realClock += realDt
        visualTime += visualDt
        yawPhase = (yawPhase + visualDt * rates.yaw).truncatingRemainder(dividingBy: Self.tau)
        orbitPhase += visualDt * rates.orbit
        fluidPhase += visualDt * rates.fluid
        thinkPhase = (thinkPhase + visualDt * 1.25).truncatingRemainder(dividingBy: Self.tau)
        pulsePhase = (pulsePhase + visualDt * 0.65 * Self.tau).truncatingRemainder(dividingBy: Self.tau)
        return .advanced
    }

    /// Convenience stepping with seconds (e.g. `Date.timeIntervalSinceReferenceDate`).
    @discardableResult
    mutating func step(nowSeconds: Double, input: CompanionVoiceIndicatorInput, connecting: Bool = false) -> StepOutcome {
        step(nowMs: nowSeconds * 1000.0, input: input, connecting: connecting)
    }

    /// Functional helper matching desktop `stepClock(clock, nowMs, props)`.
    func stepped(nowMs: Double, input: CompanionVoiceIndicatorInput) -> CompanionCosmicV2Clock {
        var copy = self
        _ = copy.step(nowMs: nowMs, input: input)
        return copy
    }
}
