import Foundation

// Voice indicator, cosmic V1 (#1024): the call screen's "cloud of nanites" around the Dispatcher.
// Source of truth: docs/voice/VISUAL_CONTRACT.md, version cosmic-v1-1208, author SHA-256
// 3dfe5d0d4b9835d44688ac2530bb81fcd34babbd0139e49ce4312ee4a88ffb9b (a test pins the vendored copy's hash).
// This file is the platform-free part: inputs, clocks, envelopes, integrated phases, particles and LOD.
// Visual only: it reads call state and never changes it, never answers approvals, and sends nothing anywhere.

nonisolated enum CompanionVoiceIndicatorContract {
    static let version = "cosmic-v1-1208"
    static let sha256 = "3dfe5d0d4b9835d44688ac2530bb81fcd34babbd0139e49ce4312ee4a88ffb9b"
    static let byteCount = 11_521

    // §2 timebase
    static let reducedMotionMinInterval = 1.0 / 12.0
    static let maximumRealDt = 0.14
    static let reducedMotionVisualScale = 0.22
    // §2 smoothing (seconds)
    static let envFastAttack = 0.042, envFastRelease = 0.165
    static let envSlowAttack = 0.175, envSlowRelease = 0.620
    static let stateTau = 0.160
    static let modifierTau = 0.180
    // §2 silence hold
    static let silenceThreshold = 0.04
    static let silenceHoldSeconds = 0.45
    static let aliveFloor = 0.15
    // §3 waveform
    static let barTau = 0.055
    static let peakTau = 0.48
    static let barCount = 9
    static let compactBarCount = 7
    static let compactSize = 140.0
    static let harmonicTraceMinimumSize = 220.0
    // §3 PRNG
    static let defaultSeed: UInt32 = 1208
    // §5 containment: alpha reaches 0 by this normalized radius (NDC, of the half-width).
    static let containmentRadius = 0.88
    // §1 muted listen corona dim
    static let mutedCoronaDim = 0.45
    // §4 palette
    static let attentionHex = "#f5b942"
}

// MARK: Inputs (§1, the desktop's names)

nonisolated enum CompanionVoiceIndicatorState: String, CaseIterable, Sendable { case idle, think, listen, speak }

nonisolated struct CompanionVoiceIndicatorPicture: Equatable, Sendable {
    /// Stable key for the local cached image (never uploaded).
    let cacheKey: String
}

nonisolated struct CompanionVoiceIndicatorInput: Equatable, Sendable {
    var state: CompanionVoiceIndicatorState
    var muted: Bool
    var level: Double
    var inputLevel: Double? = nil
    var outputLevel: Double? = nil
    var approvalPending: Bool = false
    var reducedMotion: Bool
    var highContrast: Bool = false
    var picture: CompanionVoiceIndicatorPicture? = nil
    var initials: String? = nil
    var fallbackColor: String
    var seed: UInt32 = CompanionVoiceIndicatorContract.defaultSeed

    /// §2.1 active raw level.
    var rawAmplitude: Double {
        switch state {
        case .listen: muted ? 0 : voiceClamp(inputLevel ?? level)
        case .speak: voiceClamp(outputLevel ?? level)
        case .idle, .think: 0
        }
    }
}

@inline(__always) nonisolated func voiceClamp(_ v: Double, _ lo: Double = 0, _ hi: Double = 1) -> Double { v < lo ? lo : v > hi ? hi : v }
@inline(__always) nonisolated func voiceSmoothstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
    let t = voiceClamp((x - a) / (b - a)); return t * t * (3 - 2 * t)
}

// MARK: Clocks (§2.2)

/// Separate real and visual clocks. Real time advances 1.00× only during active cadence (normal, or ≤12 fps under
/// Reduce Motion), pauses while suspended, clamps stalls to 0.14 s and never catches up after a resume.
nonisolated struct CompanionVoiceIndicatorClock: Equatable, Sendable {
    private(set) var lastTimestamp: Double?
    private(set) var realClock = 0.0
    private(set) var visualTime = 42.0
    private(set) var wasSuspended = false

    struct Step: Equatable, Sendable { let realDt: Double; let visualDt: Double }

    /// Returns nil when the frame is skipped (Reduce Motion throttle) or while there's nothing to advance.
    mutating func tick(now: Double, reducedMotion: Bool) -> Step? {
        guard let last = lastTimestamp, !wasSuspended else {
            // First frame or resume: re-anchor with 0 s catch-up.
            lastTimestamp = now; wasSuspended = false
            return nil
        }
        let elapsed = now - last
        // Return BEFORE updating lastTimestamp so a skipped frame never loses real elapsed time.
        if reducedMotion, elapsed < CompanionVoiceIndicatorContract.reducedMotionMinInterval { return nil }
        lastTimestamp = now
        let realDt = voiceClamp(elapsed, 0, CompanionVoiceIndicatorContract.maximumRealDt)
        guard realDt > 0 else { return nil }
        realClock += realDt
        let visualDt = realDt * (reducedMotion ? CompanionVoiceIndicatorContract.reducedMotionVisualScale : 1)
        visualTime += visualDt
        return Step(realDt: realDt, visualDt: visualDt)
    }

    /// Hidden, offscreen, backgrounded or paused: stop ticking until the next frame re-anchors.
    mutating func suspend() { wasSuspended = true }
}

// MARK: Engine (§2–3)

nonisolated struct CompanionVoiceIndicatorWeights: Equatable, Sendable {
    var idle = 0.0, listen = 1.0, think = 0.0, speak = 0.0
    subscript(_ s: CompanionVoiceIndicatorState) -> Double {
        get { switch s { case .idle: idle; case .listen: listen; case .think: think; case .speak: speak } }
        set { switch s { case .idle: idle = newValue; case .listen: listen = newValue; case .think: think = newValue; case .speak: speak = newValue } }
    }
    var sum: Double { idle + listen + think + speak }
}

/// Envelopes, crossfades, silence hold, integrated phases and waveform bars. Advanced only by the clock's dt.
nonisolated struct CompanionVoiceIndicatorEngine: Equatable, Sendable {
    static let tau = 2 * Double.pi

    private(set) var weights = CompanionVoiceIndicatorWeights()
    private(set) var mutedWeight = 0.0
    private(set) var approvalWeight = 0.0
    private(set) var motionAmp = 1.0
    private(set) var rawAmp = 0.0
    private(set) var envFast = 0.0
    private(set) var envSlow = 0.0
    private(set) var silenceSeconds = 0.0
    private(set) var inSilenceHold = false
    private(set) var yawPhase = 0.65
    private(set) var orbitPhase = 42.0
    private(set) var fluidPhase = 42.0
    private(set) var harmonicPhase = 0.0
    private(set) var thinkPhase = 0.0
    private(set) var pulsePhase = 0.0
    private(set) var visualTime = 42.0
    private(set) var bars = [Double](repeating: 0.18, count: CompanionVoiceIndicatorContract.barCount)
    private(set) var peaks = [Double](repeating: 0.18, count: CompanionVoiceIndicatorContract.barCount)

    init(initial: CompanionVoiceIndicatorInput? = nil) {
        if let initial {
            weights = .init(idle: 0, listen: 0, think: 0, speak: 0); weights[initial.state] = 1
            mutedWeight = initial.muted ? 1 : 0
            approvalWeight = initial.approvalPending ? 1 : 0
            motionAmp = initial.reducedMotion ? CompanionVoiceIndicatorContract.reducedMotionVisualScale : 1
        }
    }

    private static func k(_ dt: Double, _ tau: Double) -> Double { 1 - exp(-dt / tau) }

    mutating func step(_ input: CompanionVoiceIndicatorInput, realDt: Double, visualDt: Double) {
        typealias C = CompanionVoiceIndicatorContract
        guard realDt > 0 else { return }
        rawAmp = input.rawAmplitude

        let kState = Self.k(realDt, C.stateTau)
        for s in CompanionVoiceIndicatorState.allCases {
            weights[s] += ((s == input.state ? 1 : 0) - weights[s]) * kState
        }
        let total = weights.sum
        if total > 0 { for s in CompanionVoiceIndicatorState.allCases { weights[s] /= total } }

        let kMod = Self.k(realDt, C.modifierTau)
        mutedWeight += ((input.muted ? 1 : 0) - mutedWeight) * kMod
        approvalWeight += ((input.approvalPending ? 1 : 0) - approvalWeight) * kMod
        motionAmp += ((input.reducedMotion ? C.reducedMotionVisualScale : 1) - motionAmp) * kMod

        envFast += (rawAmp - envFast) * Self.k(realDt, rawAmp > envFast ? C.envFastAttack : C.envFastRelease)
        envSlow += (rawAmp - envSlow) * Self.k(realDt, rawAmp > envSlow ? C.envSlowAttack : C.envSlowRelease)

        // §2.4: silence never changes state; it only marks the hold.
        let isVoice = input.state == .listen || input.state == .speak
        if isVoice, !input.muted, rawAmp < C.silenceThreshold {
            silenceSeconds += realDt
            if silenceSeconds >= C.silenceHoldSeconds { inSilenceHold = true }
        } else {
            silenceSeconds = 0; inSilenceHold = false
        }

        // §3: integrate every variable-speed phase (never time × rate). Exact contract rates; muting calms listen
        // through rawAmp = 0, not by changing the formulas.
        let (wI, wL, wT, wS) = (weights.idle, weights.listen, weights.think, weights.speak)
        let yawRate = 0.05 + wT * 0.14 + wS * 0.05
        let orbitRate = wI * 0.35 + wL * (0.72 + envSlow * 0.35) + wT * 1.15 + wS * (0.95 + envSlow * 0.65)
        let fluidRate = wI * 0.30 + wL * (0.55 + envFast * 0.50) + wT * 0.75 + wS * (0.85 + envFast * 0.90)
        yawPhase = (yawPhase + visualDt * yawRate).truncatingRemainder(dividingBy: Self.tau)
        orbitPhase += visualDt * orbitRate
        fluidPhase += visualDt * fluidRate
        thinkPhase = (thinkPhase + visualDt * 1.25).truncatingRemainder(dividingBy: Self.tau)
        pulsePhase = (pulsePhase + visualDt * 0.65 * Self.tau).truncatingRemainder(dividingBy: Self.tau)
        harmonicPhase = (harmonicPhase + visualDt * (6.4 - 2.2 * wT)).truncatingRemainder(dividingBy: Self.tau)
        visualTime += visualDt

        // Waveform (alive floor; flat muted baseline in listen overrides the carrier).
        let t = visualTime
        let kBar = Self.k(realDt, C.barTau), kPeak = Self.k(realDt, C.peakTau)
        for i in 0..<C.barCount {
            let u = Double(i - 4) / 4
            let bell = exp(-u * u * 1.35)
            let hIdle = 0.15 + 0.05 * bell * (0.5 + 0.5 * sin(t * 1.3 + Double(i) * 0.55))
            let lHarm = 0.62 + 0.38 * sin(t * 7.6 + Double(i) * 1.12)
            let hListen = input.muted ? Self.mutedBaseline
                : 0.15 + 0.05 * bell * (0.5 + 0.5 * sin(t * 2.2 + Double(i) * 0.7)) + envFast * (0.28 + 0.54 * bell) * lHarm
            let phaseWave = 0.5 + 0.5 * sin(t * 4.2 - Double(i) * 0.76)
            let hThink = 0.16 + (0.10 + 0.30 * bell) * pow(phaseWave, 1.5)
            let sHarm = 0.68 + 0.32 * sin(t * 9.0 + Double(abs(i - 4)) * 1.05 + 0.4)
            let hSpeak = 0.16 + 0.06 * bell * (0.5 + 0.5 * sin(t * 2.6 + Double(i) * 0.6))
                + (envFast * 0.72 + envSlow * 0.28) * (0.34 + 0.62 * bell) * sHarm
            let target = voiceClamp(wI * hIdle + wL * hListen + wT * hThink + wS * hSpeak, C.aliveFloor, 0.98)
            bars[i] += (target - bars[i]) * kBar
            if bars[i] >= peaks[i] { peaks[i] = bars[i] } else { peaks[i] += (bars[i] - peaks[i]) * kPeak }
        }
    }

    /// Muted listen is flat: exactly the alive floor, no carrier.
    static let mutedBaseline = CompanionVoiceIndicatorContract.aliveFloor
}

// MARK: PRNG and particles (§3)

/// mulberry32, bit-exact with the reference (uint32 arithmetic).
nonisolated struct CompanionMulberry32: Sendable {
    private var a: UInt32
    init(seed: UInt32) { a = seed }
    mutating func next() -> Double {
        a = a &+ 0x6d2b79f5
        var t = a
        t = (t ^ (t >> 15)) &* (t | 1)
        t ^= t &+ ((t ^ (t >> 7)) &* (t | 61))
        return Double(t ^ (t >> 14)) / 4_294_967_296
    }
}

nonisolated struct CompanionVoiceParticle: Equatable, Sendable {
    enum Layer: Int, CaseIterable, Sendable { case background = 0, middle = 1, foreground = 2 }
    let theta0: Double
    let radius: Double
    let height: Double
    let keplerK: Double
    let layer: Layer
    let sizeBase: Double
    let tintMix: Double
    let seed: Double
}

nonisolated struct CompanionVoicePuff: Equatable, Sendable {
    let theta0, radius, keplerK, radiusFraction: Double
    let useSecondary: Bool
    let seed: Double
}

/// The seeded dust field, generated once. LOD stratifies: every depth layer keeps a proportional share.
nonisolated struct CompanionVoiceParticleField: Equatable, Sendable {
    static let innerRadius = 0.76
    /// Generated count; the M tier upper bound (§5: 900–1,400). Never grows at runtime.
    static let maximumCount = 1_400

    let particles: [CompanionVoiceParticle]
    let puffs: [CompanionVoicePuff]
    /// Indices per layer, in generation order (a random sample of that layer).
    let byLayer: [[Int]]

    init(count: Int = maximumCount, seed: UInt32 = CompanionVoiceIndicatorContract.defaultSeed) {
        var r = CompanionMulberry32(seed: seed)
        func gauss() -> Double { sqrt(-2 * log(r.next() + 1e-9)) * cos(2 * Double.pi * r.next()) }
        var out: [CompanionVoiceParticle] = []
        out.reserveCapacity(count)
        let rin = Self.innerRadius
        for _ in 0..<count {
            let uLayer = r.next()
            let layer: CompanionVoiceParticle.Layer = uLayer < 0.34 ? .background : uLayer > 0.78 ? .foreground : .middle
            var rad: Double, h: Double, size: Double, tint: Double
            if r.next() < 0.14 {
                rad = 1.24 + pow(r.next(), 1.3) * 0.44
                h = gauss() * (layer == .background ? 0.28 : 0.18)
                size = layer == .background ? 2.2 + r.next() * 2.8 : 0.9 + r.next() * 1.4
                tint = layer == .background ? 0.12 + r.next() * 0.32 : 0.35 + r.next() * 0.45
            } else {
                repeat {
                    rad = rin + 0.54 * (1 - sqrt(1 - r.next()))
                    let ringlet = 0.62 + 0.38 * pow(cos(rad * 42), 2)
                    let gap = (rad > 1.04 && rad < 1.07) ? 0.25 : 1.0
                    if r.next() < ringlet * gap { break }
                } while true
                let depth = rad - rin
                h = gauss() * (0.025 + depth * 0.16) + (layer == .background ? -0.14 : layer == .foreground ? 0.14 : 0)
                let innerRim = depth < 0.055
                switch layer {
                case .background: size = 2.6 + r.next() * 3.4; tint = innerRim ? 0.55 : 0.05 + r.next() * 0.42
                case .middle: size = innerRim ? 1.4 + r.next() * 1.6 : 1.1 + r.next() * 1.9; tint = innerRim ? 0.78 + r.next() * 0.22 : 0.38 + r.next() * 0.46
                case .foreground: size = innerRim ? 1.1 + r.next() * 1.5 : 0.85 + r.next() * 1.35; tint = innerRim ? 0.85 + r.next() * 0.15 : 0.58 + r.next() * 0.40
                }
            }
            let jitter = r.next()
            let parallax = layer == .background ? 0.68 : layer == .foreground ? 1.24 : 1.0
            out.append(.init(theta0: r.next() * 2 * Double.pi, radius: rad, height: h,
                             keplerK: (0.14 / pow(rad, 1.5)) * (0.85 + 0.30 * jitter) * parallax,
                             layer: layer, sizeBase: size, tintMix: tint, seed: r.next()))
        }
        var puffs: [CompanionVoicePuff] = []
        for p in 0..<14 {
            puffs.append(.init(theta0: Double(p) / 14 * 2 * Double.pi + (r.next() - 0.5) * 0.32, radius: 0.94 + r.next() * 0.24,
                               keplerK: 0.085 + r.next() * 0.045, radiusFraction: 0.16 + r.next() * 0.09,
                               useSecondary: p % 3 == 1, seed: r.next()))
        }
        particles = out
        self.puffs = puffs
        byLayer = CompanionVoiceParticle.Layer.allCases.map { layer in out.indices.filter { out[$0].layer == layer } }
    }

    /// §5 tier counts (targets): S ≤ 140 pt, M 220–390 pt; in between scales linearly.
    static func budget(forSize size: Double) -> Int {
        if size <= CompanionVoiceIndicatorContract.compactSize { return 420 }
        if size >= 220 { return 1_100 }
        return Int((420 + (size - 140) / 80 * (1_100 - 420)).rounded())
    }

    /// Stratified LOD: each layer keeps budget × its share (at least one), drawn back to front.
    func activeIndices(budget: Int) -> [Int] {
        let total = particles.count
        guard budget < total else { return byLayer.flatMap { $0 } }
        var result: [Int] = []
        for layer in byLayer {
            let share = max(1, Int((Double(budget) * Double(layer.count) / Double(total)).rounded()))
            result.append(contentsOf: layer.prefix(share))
        }
        return result
    }

    /// Divergence-free streamfunction (§3) and its finite-difference curl.
    static func psi(_ x: Double, _ y: Double, _ phase: Double) -> Double {
        0.52 * sin(x * 1.85 + phase * 0.72) * cos(y * 1.75 - phase * 0.58)
            + 0.32 * sin((x * 2.65 - y * 2.15) + phase * 1.05)
            + 0.16 * cos((x * 3.4 + y * 3.1) - phase * 1.38)
    }
    static func curl(_ x: Double, _ y: Double, _ phase: Double) -> (Double, Double) {
        let eps = 0.04
        let dy = (psi(x, y + eps, phase) - psi(x, y - eps, phase)) / (2 * eps)
        let dx = (psi(x + eps, y, phase) - psi(x - eps, y, phase)) / (2 * eps)
        return (dy, -dx)
    }
}

// MARK: Accessibility (port caution 4)

/// Announces only meaningful changes: state, mute and attention. Never per frame or per level.
nonisolated struct CompanionVoiceIndicatorAnnouncer: Equatable, Sendable {
    private var last: Snapshot?
    struct Snapshot: Equatable, Sendable { let state: CompanionVoiceIndicatorState; let muted: Bool; let attention: Bool }

    static func label(_ s: Snapshot, name: String) -> String {
        var parts: [String]
        switch s.state {
        case .idle: parts = ["\(name) is idle"]
        case .think: parts = ["\(name) is thinking"]
        case .listen: parts = [s.muted ? "\(name) is listening, you're muted" : "\(name) is listening"]
        case .speak: parts = ["\(name) is speaking"]
        }
        if s.muted, s.state != .listen { parts.append("you're muted") }
        if s.attention { parts.append("approval needed") }
        return parts.joined(separator: ", ")
    }

    /// The announcement for this update, or nil when nothing meaningful changed. Level isn't an input, and turn
    /// taking (listen ⇄ speak) only updates the label: announcing every turn would talk over the Dispatcher.
    mutating func update(state: CompanionVoiceIndicatorState, muted: Bool, attention: Bool, name: String) -> String? {
        let now = Snapshot(state: state, muted: muted, attention: attention)
        defer { last = now }
        guard let last, Self.announced(last) != Self.announced(now) else { return nil }
        return Self.label(now, name: name)
    }

    private static func announced(_ s: Snapshot) -> Snapshot {
        Snapshot(state: s.state == .speak ? .listen : s.state, muted: s.muted, attention: s.attention)
    }
}

// MARK: Call state → indicator (phone adapter)

/// Maps the voice call to the indicator's inputs. Read-only: it never changes call state.
/// Honest limits: the phone exposes the REMOTE audio level only; there's no local mic level yet, so `listen`
/// shows its alive carrier rather than your voice. Speech is inferred from that level or a non-final voice line.
nonisolated struct CompanionVoiceIndicatorAdapter: Equatable, Sendable {
    static let speakingThreshold = 0.06
    /// How long `speak` holds after the level drops, so word gaps don't flicker the state.
    static let speakingRelease = 0.6

    private(set) var speaking = false
    private var quietSince: Double?

    mutating func state(phase: CompanionVoicePhase, isStandby: Bool, isInterrupted: Bool, remoteLevel: Double,
                        voiceLineInProgress: Bool, now: Double) -> CompanionVoiceIndicatorState {
        switch phase {
        case .connecting, .reconnecting:
            reset(); return .think
        case .live where isStandby || isInterrupted:
            reset(); return .idle
        case .live:
            if remoteLevel >= Self.speakingThreshold || voiceLineInProgress {
                speaking = true; quietSince = nil
            } else if speaking {
                let since = quietSince ?? now
                quietSince = since
                if now - since >= Self.speakingRelease { reset() }
            }
            return speaking ? .speak : .listen
        default:
            reset(); return .idle
        }
    }

    private mutating func reset() { speaking = false; quietSince = nil }
}
