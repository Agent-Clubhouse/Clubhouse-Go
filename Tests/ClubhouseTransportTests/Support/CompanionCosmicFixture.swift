import Foundation

/// One comparison fixture from the shared Cosmic orbital spec: render the same frames on both platforms.
public nonisolated struct CompanionCosmicFixture: Equatable, Sendable {
    public nonisolated struct RGB: Equatable, Hashable, Sendable {
        public let r: Int
        public let g: Int
        public let b: Int
        public init(r: Int, g: Int, b: Int) { self.r = r; self.g = g; self.b = b }
    }

    public nonisolated enum State: String, Equatable, Sendable {
        case idle, connecting, listen, speak, think
    }

    public struct Entry: Equatable, Sendable {
        public let fromS: Double
        public let state: State
        public let level: Double
        public init(fromS: Double, state: State, level: Double) {
            self.fromS = fromS; self.state = state; self.level = level
        }
    }

    public let id: String
    public let width: Double
    public let height: Double
    public let dpr: Double
    public let backdrop: RGB
    public let agentColor: String
    public let initials: String
    public let highContrast: Bool
    public let reducedMotion: Bool
    public let muted: Bool
    public let seed: UInt32
    public let timeline: [Entry]
    public let captureAtS: [Double]

    public init(
        id: String, width: Double, height: Double, dpr: Double, backdrop: RGB, agentColor: String, initials: String,
        highContrast: Bool, reducedMotion: Bool, muted: Bool, seed: UInt32, timeline: [Entry], captureAtS: [Double]
    ) {
        self.id = id; self.width = width; self.height = height; self.dpr = dpr; self.backdrop = backdrop
        self.agentColor = agentColor; self.initials = initials; self.highContrast = highContrast
        self.reducedMotion = reducedMotion; self.muted = muted; self.seed = seed
        self.timeline = timeline; self.captureAtS = captureAtS
    }

    public func stateAt(_ t: Double) -> Entry {
        var cur = timeline[0]
        for e in timeline where t >= e.fromS { cur = e }
        return cur
    }

    public static let dark = RGB(r: 30, g: 30, b: 46)
    public static let light = RGB(r: 239, g: 241, b: 245)
    public static let call: [Entry] = [
        Entry(fromS: 0, state: .connecting, level: 0),
        Entry(fromS: 3, state: .listen, level: 0.1),
        Entry(fromS: 7, state: .speak, level: 0.7),
        Entry(fromS: 11, state: .listen, level: 0.1),
    ]
    public static let listen: [Entry] = [Entry(fromS: 0, state: .listen, level: 0.1)]
    public static let speak: [Entry] = [Entry(fromS: 0, state: .speak, level: 0.7)]

    private static func make(
        _ id: String, _ w: Double, _ h: Double, _ dpr: Double, _ bg: RGB,
        _ timeline: [Entry], _ capture: [Double],
        highContrast: Bool = false, reducedMotion: Bool = false, muted: Bool = false
    ) -> CompanionCosmicFixture {
        CompanionCosmicFixture(
            id: id, width: w, height: h, dpr: dpr, backdrop: bg, agentColor: "#e86f51", initials: "NV",
            highContrast: highContrast, reducedMotion: reducedMotion, muted: muted, seed: 1208,
            timeline: timeline, captureAtS: capture
        )
    }

    public static let all: [CompanionCosmicFixture] = [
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
