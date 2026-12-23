import Foundation

// The orbital families and flow helpers that `CompanionCosmicV3Orbit` shares with the desktop's Cosmic V2 indicator
// (indicator-v2-orbit.ts and indicator-field.ts, PR #5200, aeaa03228). Pure and deterministic.

nonisolated enum CompanionCosmicV2OrbitFamily: String, CaseIterable, Equatable, Hashable, Sendable {
    case halo
    case beltA
    case beltB
    case outer
    case crossingA
    case crossingB
}

nonisolated enum CompanionCosmicV2Orbit {
    static let defaultSeed: UInt32 = 1208

    /// Single constant controlling the phone stage (tier M, minDim <= 300 pt) mote budget.
    /// Tuned to 900 so phone portrait density matches desktop poster delicacy.
    static let phoneMoteCount = 900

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
}
