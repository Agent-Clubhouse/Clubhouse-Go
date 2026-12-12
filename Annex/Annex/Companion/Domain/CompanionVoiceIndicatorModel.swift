#if canImport(SwiftUI)
import SwiftUI

/// Per-indicator render state. Not observed: the Canvas reads it each frame; SwiftUI only re-renders the
/// accessibility label when the coarse state changes.
@MainActor final class CompanionVoiceIndicatorModel {
    // ARC-only teardown: value state and an LRU of CGImages; no tasks or observers; see docs/isolated-deinit.md.
    nonisolated deinit {}

    static let paletteCacheCapacity = 24

    var input: CompanionVoiceIndicatorInput
    private(set) var clock = CompanionVoiceIndicatorClock()
    private(set) var engine: CompanionVoiceIndicatorEngine
    let field = CompanionVoiceParticleField()
    var adapter = CompanionVoiceIndicatorAdapter()
    private let sprites = CompanionVoiceLRU<String, CompanionVoiceIndicatorSprites>(capacity: paletteCacheCapacity)
    private(set) var paletteKey: String?
    private var paletteGeneration = 0
    private(set) var mounted = false
    private(set) var running = false
    private var current: CompanionVoiceIndicatorSprites?

    init(input: CompanionVoiceIndicatorInput) {
        self.input = input
        engine = CompanionVoiceIndicatorEngine(initial: input)
    }

    /// Sets the palette for the current key, extracting at most once per key (never per frame).
    func usePalette(pictureKey: String?, sample: () -> [UInt8]?) {
        let key = CompanionVoiceIndicatorPalette.cacheKey(pictureKey: pictureKey, fallbackColor: input.fallbackColor, highContrast: input.highContrast)
        guard key != paletteKey || current == nil else { return }
        let fallback = input.fallbackColor, hc = input.highContrast
        let built = sprites.value(for: key) {
            let palette = CompanionVoiceIndicatorPalette.extract(rgba: pictureKey == nil ? nil : sample(), fallbackColor: fallback, highContrast: hc)
            return CompanionVoiceIndicatorSprites(palette: palette)
                ?? CompanionVoiceIndicatorSprites(palette: .derive(primaryHue: 230, secondaryHue: nil, highContrast: hc, source: .agentColorFallback))!
        }
        paletteKey = key; current = built
    }

    func setActivity(mounted: Bool, inViewport: Bool, sceneActive: Bool) {
        self.mounted = mounted
        running = mounted && inViewport && sceneActive
        if !running { clock.suspend() }
        if !mounted { releaseResources() }
    }

    /// Both the Canvas and stats loop use this same admission state, including after an async poll.
    @discardableResult func advanceFrame(now: Double) -> Bool {
        guard running else { return false }
        if let dt = clock.tick(now: now, reducedMotion: input.reducedMotion) {
            engine.step(input, realDt: dt.realDt, visualDt: dt.visualDt)
        }
        return true
    }

    func pollLevel(_ load: () async -> Double) async -> Double? {
        guard running else { return nil }
        let value = await load()
        return running && !Task.isCancelled ? value : nil
    }

    struct PaletteRead { let generation: Int; let key: String?; let identity: String }
    func beginPaletteRead(pictureKey: String?) -> PaletteRead? {
        guard mounted else { return nil }
        paletteGeneration += 1
        usePalette(pictureKey: nil) { nil }
        return .init(generation: paletteGeneration, key: pictureKey,
                     identity: CompanionVoiceIndicatorPalette.cacheKey(pictureKey: pictureKey, fallbackColor: input.fallbackColor, highContrast: input.highContrast))
    }
    func completePaletteRead(_ read: PaletteRead, sample: [UInt8]?) {
        guard mounted, read.generation == paletteGeneration, !Task.isCancelled,
              read.identity == CompanionVoiceIndicatorPalette.cacheKey(pictureKey: input.picture?.cacheKey, fallbackColor: input.fallbackColor, highContrast: input.highContrast) else { return }
        usePalette(pictureKey: read.key) { sample }
    }

    func frame(_ ctx: inout GraphicsContext, size: CGSize, now: Double) {
        guard advanceFrame(now: now) else { return }
        guard let current else { return }
        let side = min(size.width, size.height)
        let field = field, engine = engine, input = input
        ctx.translateBy(x: (size.width - side) / 2, y: (size.height - side) / 2)
        ctx.withCGContext { cg in
            CompanionVoiceIndicatorRenderer.draw(in: cg, size: side, engine: engine, input: input, field: field, sprites: current)
        }
    }

    func suspend() { clock.suspend() }

    /// Unmount: release every cached sprite set.
    func releaseResources() { paletteGeneration += 1; sprites.removeAll(); current = nil; paletteKey = nil; clock.suspend() }
}

#endif
