import CoreGraphics
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// Voice indicator, cosmic orbital (#1044). Hosts the shared desktop/phone Cosmic orbital spec v1.0.0
// (Agent-Clubhouse/Clubhouse 2352786a5, desktop Cosmic V3): three tilted rings (two in the pill) whose rear
// arcs pass behind the opaque avatar and whose front arcs sweep beneath it, with size/focus/light depth cues,
// defocus sprites and no decorative rim glow. Geometry lives in CompanionCosmicV3Orbit; V2 layout, clock and
// palette are reused (they match the desktop). Type names keep the V2 prefix so the hosting API is unchanged.
// Transparent 3D orbital particle volume centred on the Dispatcher's avatar. Lives strictly inside the
// call stage (no overlays, no safe-area changes, no waveform bars, no black void/sanctuary).
// Local-only picture reading: never starts a network request, never uploads.

// MARK: - Sprite Cache, Cached Avatar Disc & Scene State

/// Five pre-rendered 32x32 soft radial dust sprites for one V2 palette.
/// Stored in a bounded LRU and released on eviction or unmount.
nonisolated final class CompanionCosmicV2Sprites {
    // ARC-only teardown: immutable value palette, CGImages and SwiftUI Image wrappers; no UIKit/tasks/observers.
    nonisolated deinit {}

    let palette: CompanionCosmicV2Palette
    let primaryCG: CGImage
    let secondaryCG: CGImage
    let analogousCG: CGImage
    let flareCG: CGImage
    let sparkCG: CGImage

    let primaryImage: Image
    let secondaryImage: Image
    let analogousImage: Image
    let flareImage: Image
    let sparkImage: Image

    /// Flat-topped defocus (bokeh) sprites, one per tint: motes far from the face plane cross-fade into these.
    let softCG: [CompanionCosmicV2Tint: CGImage]
    let softImages: [CompanionCosmicV2Tint: Image]

    init?(palette: CompanionCosmicV2Palette) {
        let side = CompanionCosmicV2Palette.spritePx
        guard let p = Self.makeSprite(palette.primary, mode: palette.mode, size: side),
              let s = Self.makeSprite(palette.secondary, mode: palette.mode, size: side),
              let a = Self.makeSprite(palette.analogous, mode: palette.mode, size: side),
              let f = Self.makeSprite(palette.flare, mode: palette.mode, size: side),
              let sp = Self.makeSprite(palette.spark, mode: palette.mode, size: side) else {
            return nil
        }
        self.palette = palette
        self.primaryCG = p
        self.secondaryCG = s
        self.analogousCG = a
        self.flareCG = f
        self.sparkCG = sp
        self.primaryImage = Image(decorative: p, scale: 1.0)
        self.secondaryImage = Image(decorative: s, scale: 1.0)
        self.analogousImage = Image(decorative: a, scale: 1.0)
        self.flareImage = Image(decorative: f, scale: 1.0)
        self.sparkImage = Image(decorative: sp, scale: 1.0)
        var soft: [CompanionCosmicV2Tint: CGImage] = [:]
        for tint in CompanionCosmicV2Tint.allCases {
            let color: CompanionCosmicV2RGB
            switch tint {
            case .primary: color = palette.primary
            case .secondary: color = palette.secondary
            case .analogous: color = palette.analogous
            case .flare: color = palette.flare
            case .spark: color = palette.spark
            }
            guard let img = Self.makeSoftSprite(color, mode: palette.mode, size: side) else { return nil }
            soft[tint] = img
        }
        self.softCG = soft
        self.softImages = soft.mapValues { Image(decorative: $0, scale: 1.0) }
    }

    func softCGImage(for tint: CompanionCosmicV2Tint) -> CGImage {
        softCG[tint] ?? cgImage(for: tint)
    }

    /// Desktop `makeSoftSprite`: flat-topped disc with a soft shoulder and no bright core (reads as out of focus, not glow).
    private static func makeSoftSprite(_ color: CompanionCosmicV2RGB, mode: CompanionCosmicV2BackdropMode, size: Int) -> CGImage? {
        let peak = mode == .dark ? 0.62 : 0.58
        return makeGradientSprite(color, stops: [(0.0, peak), (0.5, peak * 0.86), (0.78, peak * 0.34), (1.0, 0.0)], size: size)
    }

    func cgImage(for tint: CompanionCosmicV2Tint) -> CGImage {
        switch tint {
        case .primary: primaryCG
        case .secondary: secondaryCG
        case .analogous: analogousCG
        case .flare: flareCG
        case .spark: sparkCG
        }
    }

    private static func makeSprite(_ color: CompanionCosmicV2RGB, mode: CompanionCosmicV2BackdropMode, size: Int) -> CGImage? {
        let stops: [(CGFloat, Double)] = mode == .dark
            ? [(0.0, 1.0), (0.24, 0.78), (0.55, 0.22), (1.0, 0.0)]
            : [(0.0, 0.95), (0.32, 0.65), (0.65, 0.16), (1.0, 0.0)]
        return makeGradientSprite(color, stops: stops, size: size)
    }

    private static func makeGradientSprite(_ color: CompanionCosmicV2RGB, stops: [(CGFloat, Double)], size: Int) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: size,
                height: size,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        let colors = stops.map {
            CGColor(srgbRed: color.red, green: color.green, blue: color.blue, alpha: $0.1)
        } as CFArray
        let locations = stops.map(\.0)
        guard let gradient = CGGradient(colorsSpace: space, colors: colors, locations: locations) else {
            return nil
        }
        let mid = CGFloat(size) / 2.0
        ctx.drawRadialGradient(
            gradient,
            startCenter: CGPoint(x: mid, y: mid),
            startRadius: 0,
            endCenter: CGPoint(x: mid, y: mid),
            endRadius: mid,
            options: []
        )
        return ctx.makeImage()
    }
}

/// Pre-rendered opaque avatar disc (solid backing + clipped photo or initials + 1 pt rim) so each frame
/// blits a single cached image instead of allocating an offscreen `ctx.drawLayer` per frame.
nonisolated struct CompanionCosmicV2AvatarDisc: Sendable {
    struct Key: Equatable, Hashable, Sendable {
        let radiusHalfPt: Int
        let discFill: CompanionCosmicV2RGB
        let rimStroke: CompanionCosmicV2RGB
        let textColor: CompanionCosmicV2RGB
        let mode: CompanionCosmicV2BackdropMode
        let icon: CompanionIconReference?
        let hasAvatarImage: Bool
        let initials: String
    }

    static let paddingPt = 2.0
    static let rasterScale = 3.0

    let key: Key
    let cgImage: CGImage
    let image: Image
    let logicalSide: Double

    static func make(
        key: Key,
        pictureR: Double,
        palette: CompanionCosmicV2Palette,
        avatarImage: CGImage?,
        initials: String
    ) -> CompanionCosmicV2AvatarDisc? {
        let logicalSide = (pictureR + paddingPt) * 2.0
        let pxSide = max(8, Int((logicalSide * rasterScale).rounded(.up)))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let cg = CGContext(
                data: nil,
                width: pxSide,
                height: pxSide,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        let scale = Double(pxSide) / logicalSide
        cg.translateBy(x: 0, y: CGFloat(pxSide))
        cg.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))

        let center = logicalSide / 2.0
        CompanionCosmicV2Renderer.drawCGAvatarDisc(
            in: cg,
            cx: center,
            cy: center,
            pictureR: pictureR,
            palette: palette,
            avatarImage: avatarImage,
            initials: initials
        )
        guard let rendered = cg.makeImage() else { return nil }
        return CompanionCosmicV2AvatarDisc(
            key: key,
            cgImage: rendered,
            image: Image(decorative: rendered, scale: CGFloat(scale)),
            logicalSide: logicalSide
        )
    }
}

/// Pre-allocated scene geometry + pose buffer for one layout size and seed (zero per-frame heap allocations).
nonisolated final class CompanionCosmicV2Scene {
    // ARC-only teardown: plain value arrays and layout struct.
    nonisolated deinit {}

    let layout: CompanionCosmicV2Layout
    let seed: UInt32
    let dust: [CompanionCosmicV3Mote]
    var poses: [CompanionCosmicV3Pose]
    /// Visual-time morph of each mote's orbital targets + ring phase (desktop `MorphState`).
    var morph = CompanionCosmicV3Morph()

    init?(width: Double, height: Double, seed: UInt32 = CompanionCosmicV2Orbit.defaultSeed) {
        guard let layout = CompanionCosmicV2Layout.layout(width: width, height: height) else { return nil }
        self.layout = layout
        self.seed = seed
        // Particle counts are a per-platform performance choice in the spec: the phone keeps its 900-mote budget
        // for tier M (the call-screen hero); S (pill) and L use the spec counts. Ring luminance is normalised by
        // density, so the look holds. The golden parity test checks the spec counts.
        self.dust = CompanionCosmicV3Orbit.dust(
            for: layout, seed: seed, particles: layout.tier == .m ? CompanionCosmicV2Orbit.phoneMoteCount : nil
        )
        self.poses = CompanionCosmicV3Orbit.allocatePoses(count: dust.count)
    }

    /// Restart the morph (the next evaluate snaps it to the clock's weights, as desktop does on mount).
    func resetMorph() {
        morph = CompanionCosmicV3Morph()
    }

    func evaluate(clock: CompanionCosmicV2Clock) {
        morph.step(clock: clock)
        CompanionCosmicV3Orbit.evaluatePoses(
            dust: dust,
            poses: &poses,
            layout: layout,
            clock: clock,
            corona: clock.coronaAlpha,
            morph: morph
        )
    }
}

/// Non-observable per-view V2 render state: owns clock, adapter, cached scene, bounded sprite LRU,
/// cached avatar disc bitmap, and cached avatar CGImage. Mutated on MainActor by `CompanionCosmicV2View`
/// and its `Canvas`; never triggers SwiftUI view invalidations per frame.
nonisolated final class CompanionCosmicV2RenderState {
    // ARC-only teardown: value state, bounded LRU of CGImages, optional CGImage; no UIKit/tasks/observers.
    nonisolated deinit {}

    struct PaletteRead {
        let generation: Int
        let key: String?
        let identity: String
    }

    var input: CompanionVoiceIndicatorInput
    var backdrop: CompanionCosmicV2Backdrop
    var seed: UInt32
    var clock: CompanionCosmicV2Clock
    var adapter = CompanionVoiceIndicatorAdapter()
    var running = false
    var mounted = false
    /// The call is connecting: render the desktop `connecting` look (idle swirl + arrival streams) that then
    /// spirals into the rings on hand-off to listen. The indicator state itself stays as the adapter derives it.
    var connecting = false

    private let cache = CompanionVoiceLRU<String, CompanionCosmicV2Sprites>(capacity: CompanionCosmicV2Palette.cacheCapacity)
    private(set) var paletteKey: String?
    private(set) var sprites: CompanionCosmicV2Sprites?
    private(set) var paletteGeneration = 0

    private var scene: CompanionCosmicV2Scene?
    private var sceneKey: (Int, Int, UInt32)?
    /// A size the stage is moving to, and when it was first seen (debounces rebuilds during animated resizes).
    private var pendingKey: (Int, Int, UInt32)?
    private var pendingSince = 0.0
    /// Seconds a new stage size must hold before the dust population is regenerated. While the stage is still
    /// resizing (call start, hang-up, attention row), the current scene is drawn uniformly scaled instead, so the
    /// main thread never regenerates the population on every animation frame.
    static let resizeSettleSeconds = 0.2

    var avatarImage: CGImage?
    var loadedIcon: CompanionIconReference?
    private var cachedAvatarDisc: CompanionCosmicV2AvatarDisc?

    init(
        input: CompanionVoiceIndicatorInput,
        backdrop: CompanionCosmicV2Backdrop = .default,
        seed: UInt32 = CompanionCosmicV2Orbit.defaultSeed
    ) {
        self.input = input
        self.backdrop = backdrop
        self.seed = seed
        self.clock = CompanionCosmicV2Clock(state: input.state, reducedMotion: input.reducedMotion)
    }

    func setActivity(mounted: Bool, inViewport: Bool, sceneActive: Bool) {
        self.mounted = mounted
        self.running = mounted && inViewport && sceneActive
        if !running { clock.suspend() }
        if !mounted { releaseResources() }
    }

    func releaseResources() {
        paletteGeneration += 1
        cache.removeAll()
        sprites = nil
        paletteKey = nil
        scene = nil
        sceneKey = nil
        avatarImage = nil
        loadedIcon = nil
        cachedAvatarDisc = nil
        clock.suspend()
    }

    func resetClockState(to state: CompanionVoiceIndicatorState, reducedMotion: Bool) {
        clock = CompanionCosmicV2Clock(state: connecting ? .idle : state, reducedMotion: reducedMotion, connecting: connecting)
        scene?.resetMorph()
    }

    /// Look up or build the 5-sprite set for `pictureKey`. Fails soft (`sprites = nil`) if bitmap allocation fails.
    func usePalette(pictureKey: String?, sample: () -> [UInt8]?) {
        let key = CompanionCosmicV2Palette.cacheKey(
            pictureKey: pictureKey,
            fallbackColor: input.fallbackColor,
            highContrast: input.highContrast,
            backdropKey: backdrop.key
        )
        guard key != paletteKey || sprites == nil else { return }
        if let cached = cache.value(for: key) {
            paletteKey = key
            sprites = cached
            cachedAvatarDisc = nil
            return
        }
        let fallback = input.fallbackColor
        let hc = input.highContrast
        let bg = backdrop
        let palette = pictureKey == nil
            ? CompanionCosmicV2Palette.fromColor(fallback, highContrast: hc, backdrop: bg)
            : CompanionCosmicV2Palette.fromPixels(sample(), fallbackColor: fallback, highContrast: hc, backdrop: bg)
        let built = CompanionCosmicV2Sprites(palette: palette)
            ?? CompanionCosmicV2Sprites(palette: CompanionCosmicV2Palette.fromColor("#6366f1", highContrast: hc, backdrop: bg))
        if let built {
            _ = cache.value(for: key) { built }
        }
        paletteKey = key
        sprites = built
        cachedAvatarDisc = nil
    }

    func beginPaletteRead(pictureKey: String?) -> PaletteRead? {
        guard mounted else { return nil }
        paletteGeneration += 1
        if sprites == nil || pictureKey == nil {
            usePalette(pictureKey: nil) { nil }
        }
        let identity = CompanionCosmicV2Palette.cacheKey(
            pictureKey: pictureKey,
            fallbackColor: input.fallbackColor,
            highContrast: input.highContrast,
            backdropKey: backdrop.key
        )
        return PaletteRead(generation: paletteGeneration, key: pictureKey, identity: identity)
    }

    func completePaletteRead(
        _ read: PaletteRead,
        icon: CompanionIconReference? = nil,
        avatarImage newAvatar: CGImage? = nil,
        sample: [UInt8]?
    ) {
        guard mounted, read.generation == paletteGeneration else { return }
        let currentIdentity = CompanionCosmicV2Palette.cacheKey(
            pictureKey: input.picture?.cacheKey,
            fallbackColor: input.fallbackColor,
            highContrast: input.highContrast,
            backdropKey: backdrop.key
        )
        guard read.identity == currentIdentity else { return }
        if let icon {
            self.avatarImage = newAvatar
            self.loadedIcon = newAvatar == nil ? nil : icon
            self.cachedAvatarDisc = nil
        }
        usePalette(pictureKey: read.key) { sample }
    }

    func clearAvatar() {
        avatarImage = nil
        loadedIcon = nil
        cachedAvatarDisc = nil
    }

    /// Return the pre-rendered opaque avatar disc image for this layout/palette/avatar, rebuilding only when inputs change.
    func avatarDisc(for layout: CompanionCosmicV2Layout, palette: CompanionCosmicV2Palette, initials: String) -> CompanionCosmicV2AvatarDisc? {
        let textColor = palette.mode == .dark ? palette.flare : palette.primary
        let key = CompanionCosmicV2AvatarDisc.Key(
            radiusHalfPt: Int((layout.pictureR * 2.0).rounded()),
            discFill: palette.discFill,
            rimStroke: palette.rimStroke,
            textColor: textColor,
            mode: palette.mode,
            icon: loadedIcon,
            hasAvatarImage: avatarImage != nil,
            initials: initials
        )
        if let existing = cachedAvatarDisc, existing.key == key {
            return existing
        }
        let built = CompanionCosmicV2AvatarDisc.make(
            key: key,
            pictureR: layout.pictureR,
            palette: palette,
            avatarImage: avatarImage,
            initials: initials
        )
        cachedAvatarDisc = built
        return built
    }

    func sceneFor(size: CGSize, nowSeconds: Double? = nil) -> CompanionCosmicV2Scene? {
        // Quantize to half-point increments so tiny floating-point rounding never rebuilds the dust array.
        let qw = Int((size.width * 2.0).rounded())
        let qh = Int((size.height * 2.0).rounded())
        let key = (qw, qh, seed)
        if let existing = scene, let existingKey = sceneKey, existingKey == key {
            pendingKey = nil
            return existing
        }
        // Debounce: keep drawing the current scene (scaled by the caller) until the new size settles.
        if let existing = scene, let now = nowSeconds, CompanionCosmicV2Layout.layout(width: Double(qw) / 2.0, height: Double(qh) / 2.0) != nil {
            if let p = pendingKey, p == key {
                if now - pendingSince < Self.resizeSettleSeconds { return existing }
            } else {
                pendingKey = key
                pendingSince = now
                return existing
            }
        }
        pendingKey = nil
        let built = CompanionCosmicV2Scene(width: Double(qw) / 2.0, height: Double(qh) / 2.0, seed: seed)
        scene = built
        sceneKey = key
        return built
    }

    @discardableResult
    func advanceAndEvaluate(size: CGSize, nowSeconds: Double) -> CompanionCosmicV2Scene? {
        guard let activeScene = sceneFor(size: size, nowSeconds: nowSeconds) else { return nil }
        if running {
            var stepInput = input
            if connecting { stepInput.state = .idle }
            _ = clock.step(nowSeconds: nowSeconds, input: stepInput, connecting: connecting)
        }
        activeScene.evaluate(clock: clock)
        return activeScene
    }
}

// MARK: - GPU-Backed SwiftUI Canvas & Headless CGContext Renderers

/// Draws one complete Cosmic V2 frame into either a GPU-accelerated SwiftUI `GraphicsContext`
/// (live view) or a `CGContext` (headless unit tests and visual verification captures).
nonisolated enum CompanionCosmicV2Renderer {
    // MARK: SwiftUI GraphicsContext (GPU-backed, zero per-frame drawLayer)

    static func draw(
        in ctx: inout GraphicsContext,
        scene: CompanionCosmicV2Scene,
        clock: CompanionCosmicV2Clock,
        sprites: CompanionCosmicV2Sprites,
        avatarDisc: CompanionCosmicV2AvatarDisc?,
        initials: String
    ) {
        let L = scene.layout
        let pal = sprites.palette

        // No rim glow (spec: no decorative glows/rims/halos). Depth comes from the dust itself.
        // 1) Rear dust bucket (z < 0), with defocus.
        drawDustBucket(in: &ctx, scene: scene, sprites: sprites, front: false)

        // 2) Opaque avatar disc: occludes every rear mote inside the silhouette (single cached image blit).
        drawAvatarDisc(in: &ctx, layout: L, palette: pal, avatarDisc: avatarDisc, initials: initials)

        // 3) Front dust bucket (z >= 0): front arcs sweep beneath the face; crossing lanes pass over it, face-safe.
        drawDustBucket(in: &ctx, scene: scene, sprites: sprites, front: true)

        // 4) Calm amber approval beacon (when waiting on the person), strictly inside containment.
        if clock.approvalWeight > 0.01 {
            drawApprovalBeacon(in: &ctx, layout: L, palette: pal, clock: clock)
        }
    }

    private static func swiftUIColor(_ rgb: CompanionCosmicV2RGB, alpha: Double = 1.0) -> Color {
        Color(.sRGB, red: rgb.red, green: rgb.green, blue: rgb.blue, opacity: alpha)
    }

    private static func drawDustBucket(
        in ctx: inout GraphicsContext,
        scene: CompanionCosmicV2Scene,
        sprites: CompanionCosmicV2Sprites,
        front: Bool
    ) {
        let sPrimary = ctx.resolve(sprites.primaryImage)
        let sSecondary = ctx.resolve(sprites.secondaryImage)
        let sAnalogous = ctx.resolve(sprites.analogousImage)
        let sFlare = ctx.resolve(sprites.flareImage)
        let sSpark = ctx.resolve(sprites.sparkImage)
        func soft(_ tint: CompanionCosmicV2Tint, _ fallback: GraphicsContext.ResolvedImage) -> GraphicsContext.ResolvedImage {
            sprites.softImages[tint].map { ctx.resolve($0) } ?? fallback
        }
        let bPrimary = soft(.primary, sPrimary)
        let bSecondary = soft(.secondary, sSecondary)
        let bAnalogous = soft(.analogous, sAnalogous)
        let bFlare = soft(.flare, sFlare)
        let bSpark = soft(.spark, sSpark)

        ctx.blendMode = sprites.palette.composite == .lighter ? .plusLighter : .normal

        let dust = scene.dust
        let poses = scene.poses
        let count = min(dust.count, poses.count)
        for i in 0..<count {
            let pose = poses[i]
            if (pose.z >= 0) != front { continue }
            if pose.alpha <= 0.002 || pose.r <= 0.05 { continue }

            let d = pose.r * 2.0
            let rect = CGRect(x: pose.x - pose.r, y: pose.y - pose.r, width: d, height: d)
            let crisp: GraphicsContext.ResolvedImage
            let blurred: GraphicsContext.ResolvedImage
            switch dust[i].tint {
            case .primary: crisp = sPrimary; blurred = bPrimary
            case .secondary: crisp = sSecondary; blurred = bSecondary
            case .analogous: crisp = sAnalogous; blurred = bAnalogous
            case .flare: crisp = sFlare; blurred = bFlare
            case .spark: crisp = sSpark; blurred = bSpark
            }
            // Focus cue: cross-fade crisp -> defocus sprite for blur in [0.4, 0.6]; one stamp outside the band.
            let t = CompanionCosmicV3Orbit.softMix(pose.blur)
            if t < 1 {
                ctx.opacity = pose.alpha * (1 - t)
                ctx.draw(crisp, in: rect)
            }
            if t > 0 {
                ctx.opacity = pose.alpha * t
                ctx.draw(blurred, in: rect)
            }
        }

        ctx.opacity = 1.0
        ctx.blendMode = .normal
    }

    private static func drawAvatarDisc(
        in ctx: inout GraphicsContext,
        layout L: CompanionCosmicV2Layout,
        palette pal: CompanionCosmicV2Palette,
        avatarDisc: CompanionCosmicV2AvatarDisc?,
        initials: String
    ) {
        ctx.blendMode = .normal
        ctx.opacity = 1.0
        if let avatarDisc {
            let half = avatarDisc.logicalSide / 2.0
            let rect = CGRect(x: L.cx - half, y: L.cy - half, width: avatarDisc.logicalSide, height: avatarDisc.logicalSide)
            let resolved = ctx.resolve(avatarDisc.image)
            ctx.draw(resolved, in: rect)
            return
        }

        // Soft fallback if cached disc image couldn't be created: plain opaque fill + initials + rim (no drawLayer).
        let discRect = CGRect(x: L.cx - L.pictureR, y: L.cy - L.pictureR, width: L.pictureR * 2, height: L.pictureR * 2)
        let discPath = Path(ellipseIn: discRect)
        ctx.fill(discPath, with: .color(swiftUIColor(pal.discFill, alpha: 1.0)))
        let letters = String(initials.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2))
        if !letters.isEmpty {
            let fontSize = max(10.0, (L.pictureR * 0.78).rounded())
            let textColor = swiftUIColor(pal.mode == .dark ? pal.flare : pal.primary, alpha: 1.0)
            let text = Text(letters).font(.system(size: fontSize, weight: .semibold)).foregroundStyle(textColor)
            ctx.draw(text, at: CGPoint(x: L.cx, y: L.cy), anchor: .center)
        }
        let rimAlpha = pal.mode == .dark ? 0.34 : 0.42
        ctx.stroke(discPath, with: .color(swiftUIColor(pal.rimStroke, alpha: rimAlpha)), lineWidth: 1.0)
    }

    private static func drawApprovalBeacon(
        in ctx: inout GraphicsContext,
        layout L: CompanionCosmicV2Layout,
        palette pal: CompanionCosmicV2Palette,
        clock: CompanionCosmicV2Clock
    ) {
        let innerR = L.pictureR * 1.18
        let outerR = min(min(L.rx, L.ry) * 0.92, L.pictureR * 1.72)
        guard outerR > innerR + 1.0 else { return }
        let midR = (innerR + outerR) * 0.5
        let pulse = clock.approvalWeight * (0.18 + 0.14 * sin(clock.pulsePhase))
        let midLoc = min(0.85, (midR - innerR) / (outerR - innerR))
        let gradient = Gradient(stops: [
            Gradient.Stop(color: swiftUIColor(pal.attention, alpha: 0.0), location: 0.0),
            Gradient.Stop(color: swiftUIColor(pal.attention, alpha: pulse), location: midLoc),
            Gradient.Stop(color: swiftUIColor(pal.attention, alpha: 0.0), location: 1.0)
        ])
        let ring = Path(ellipseIn: CGRect(x: L.cx - outerR, y: L.cy - outerR, width: outerR * 2, height: outerR * 2))
        ctx.blendMode = .normal
        ctx.opacity = 1.0
        ctx.fill(ring, with: .radialGradient(gradient, center: CGPoint(x: L.cx, y: L.cy), startRadius: innerR, endRadius: outerR))
    }

    private static func aspectFillRect(imageWidth: CGFloat, imageHeight: CGFloat, in target: CGRect) -> CGRect {
        guard imageWidth > 0, imageHeight > 0 else { return target }
        let scale = max(target.width / imageWidth, target.height / imageHeight)
        let w = imageWidth * scale
        let h = imageHeight * scale
        return CGRect(x: target.midX - w / 2, y: target.midY - h / 2, width: w, height: h)
    }

    // MARK: CoreGraphics Bitmap Renderer (cached avatar disc + headless tests)

    static func drawCGAvatarDisc(
        in cg: CGContext,
        cx: Double,
        cy: Double,
        pictureR: Double,
        palette pal: CompanionCosmicV2Palette,
        avatarImage: CGImage?,
        initials: String
    ) {
        func cgColor(_ rgb: CompanionCosmicV2RGB, _ alpha: Double = 1.0) -> CGColor {
            CGColor(srgbRed: rgb.red, green: rgb.green, blue: rgb.blue, alpha: alpha)
        }
        let discRect = CGRect(x: cx - pictureR, y: cy - pictureR, width: pictureR * 2, height: pictureR * 2)
        cg.saveGState()
        cg.setBlendMode(.normal)
        cg.setAlpha(1.0)
        cg.setFillColor(cgColor(pal.discFill, 1.0))
        cg.fillEllipse(in: discRect)

        cg.saveGState()
        cg.addEllipse(in: discRect)
        cg.clip()
        if let avatarImage {
            let drawRect = aspectFillRect(
                imageWidth: CGFloat(avatarImage.width),
                imageHeight: CGFloat(avatarImage.height),
                in: discRect
            )
            cg.translateBy(x: 0, y: drawRect.minY + drawRect.maxY)
            cg.scaleBy(x: 1, y: -1)
            cg.draw(avatarImage, in: drawRect)
        } else {
            let letters = String(initials.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2))
            if !letters.isEmpty {
                #if canImport(UIKit)
                let fontSize = max(10.0, (pictureR * 0.78).rounded())
                let uiColor = UIColor(
                    red: pal.mode == .dark ? pal.flare.red : pal.primary.red,
                    green: pal.mode == .dark ? pal.flare.green : pal.primary.green,
                    blue: pal.mode == .dark ? pal.flare.blue : pal.primary.blue,
                    alpha: 1.0
                )
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: fontSize, weight: .semibold),
                    .foregroundColor: uiColor
                ]
                let ns = letters as NSString
                let sz = ns.size(withAttributes: attrs)
                UIGraphicsPushContext(cg)
                ns.draw(at: CGPoint(x: cx - sz.width / 2, y: cy - sz.height / 2), withAttributes: attrs)
                UIGraphicsPopContext()
                #endif
            }
        }
        cg.restoreGState()

        cg.setStrokeColor(cgColor(pal.rimStroke, pal.mode == .dark ? 0.34 : 0.42))
        cg.setLineWidth(1.0)
        cg.strokeEllipse(in: discRect)
        cg.restoreGState()
    }

    static func drawCG(
        in cg: CGContext,
        scene: CompanionCosmicV2Scene,
        clock: CompanionCosmicV2Clock,
        sprites: CompanionCosmicV2Sprites,
        avatarImage: CGImage?,
        initials: String
    ) {
        let L = scene.layout
        let pal = sprites.palette
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return }

        func cgColor(_ rgb: CompanionCosmicV2RGB, _ alpha: Double = 1.0) -> CGColor {
            CGColor(srgbRed: rgb.red, green: rgb.green, blue: rgb.blue, alpha: alpha)
        }

        // No rim glow (spec v1.0.0).
        // 2) Rear bucket (z < 0)
        drawCGDustBucket(in: cg, scene: scene, sprites: sprites, front: false)

        // 3) Opaque avatar disc
        drawCGAvatarDisc(in: cg, cx: L.cx, cy: L.cy, pictureR: L.pictureR, palette: pal, avatarImage: avatarImage, initials: initials)

        // 4) Front bucket (z >= 0)
        drawCGDustBucket(in: cg, scene: scene, sprites: sprites, front: true)

        // 5) Calm amber approval beacon
        if clock.approvalWeight > 0.01 {
            let innerR = L.pictureR * 1.18
            let outerR = min(min(L.rx, L.ry) * 0.92, L.pictureR * 1.72)
            if outerR > innerR + 1.0 {
                let midR = (innerR + outerR) * 0.5
                let pulse = clock.approvalWeight * (0.18 + 0.14 * sin(clock.pulsePhase))
                let midLoc = min(0.85, (midR - innerR) / (outerR - innerR))
                if let grad = CGGradient(
                    colorsSpace: space,
                    colors: [cgColor(pal.attention, 0.0), cgColor(pal.attention, pulse), cgColor(pal.attention, 0.0)] as CFArray,
                    locations: [0.0, CGFloat(midLoc), 1.0]
                ) {
                    cg.saveGState()
                    cg.setBlendMode(.normal)
                    cg.drawRadialGradient(
                        grad,
                        startCenter: CGPoint(x: L.cx, y: L.cy),
                        startRadius: innerR,
                        endCenter: CGPoint(x: L.cx, y: L.cy),
                        endRadius: outerR,
                        options: []
                    )
                    cg.restoreGState()
                }
            }
        }
    }

    private static func drawCGDustBucket(
        in cg: CGContext,
        scene: CompanionCosmicV2Scene,
        sprites: CompanionCosmicV2Sprites,
        front: Bool
    ) {
        cg.saveGState()
        cg.setBlendMode(sprites.palette.composite == .lighter ? .plusLighter : .normal)
        let dust = scene.dust
        let poses = scene.poses
        let count = min(dust.count, poses.count)
        for i in 0..<count {
            let pose = poses[i]
            if (pose.z >= 0) != front { continue }
            if pose.alpha <= 0.002 || pose.r <= 0.05 { continue }
            let d = pose.r * 2.0
            let rect = CGRect(x: pose.x - pose.r, y: pose.y - pose.r, width: d, height: d)
            let t = CompanionCosmicV3Orbit.softMix(pose.blur)
            if t < 1 {
                cg.setAlpha(pose.alpha * (1 - t))
                cg.draw(sprites.cgImage(for: dust[i].tint), in: rect)
            }
            if t > 0 {
                cg.setAlpha(pose.alpha * t)
                cg.draw(sprites.softCGImage(for: dust[i].tint), in: rect)
            }
        }
        cg.restoreGState()
    }

    /// Render a single V2 frame into an RGBA8 CGImage at the given logical size and scale (for tests & captures).
    static func renderImage(
        width: Double,
        height: Double,
        scale: Double = 2.0,
        backdrop: CompanionCosmicV2Backdrop = .default,
        fillBackdrop: Bool = false,
        scene: CompanionCosmicV2Scene,
        clock: CompanionCosmicV2Clock,
        sprites: CompanionCosmicV2Sprites,
        avatarImage: CGImage? = nil,
        initials: String = ""
    ) -> CGImage? {
        let backing = CompanionCosmicV2BackingSize.compute(width: width, height: height, devicePixelRatio: scale)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let cg = CGContext(
                data: nil,
                width: backing.width,
                height: backing.height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        cg.translateBy(x: 0, y: CGFloat(backing.height))
        cg.scaleBy(x: CGFloat(backing.scale), y: -CGFloat(backing.scale))
        if fillBackdrop {
            cg.setFillColor(CGColor(srgbRed: backdrop.rgb.red, green: backdrop.rgb.green, blue: backdrop.rgb.blue, alpha: 1.0))
            cg.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        drawCG(in: cg, scene: scene, clock: clock, sprites: sprites, avatarImage: avatarImage, initials: initials)
        return cg.makeImage()
    }
}

// MARK: - SwiftUI View

/// Drop-in Cosmic V2 call stage visual exposing the exact same interface as `CompanionVoiceIndicatorView`.
struct CompanionCosmicV2View: View {
    private struct AvatarTaskID: Equatable {
        let visible: Bool
        let icon: CompanionIconReference?
        let pictureKey: String?
        let fallbackColor: String
        let highContrast: Bool
        let backdropKey: String
    }

    @Bindable var voice: CompanionVoiceController
    let agent: CompanionAgent?
    let name: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.self) private var environment

    @State private var renderState: CompanionCosmicV2RenderState?
    @State private var state: CompanionVoiceIndicatorState
    @State private var announcer = CompanionVoiceIndicatorAnnouncer()
    @State private var visible = false
    @State private var inViewport = false

    /// Public hosting initializer matching `CompanionVoiceIndicatorView` (`model:` is accepted for drop-in
    /// interface compatibility and intentionally not stepped by V2).
    init(voice: CompanionVoiceController, agent: CompanionAgent?, name: String, model: CompanionVoiceIndicatorModel? = nil) {
        _ = model
        self.voice = voice
        self.agent = agent
        self.name = name
        _state = State(initialValue: Self.derivedState(for: voice))
    }

    /// Internal test initializer allowing hosted visibility/pause tests to inspect V2's render state directly.
    init(voice: CompanionVoiceController, agent: CompanionAgent?, name: String, renderState: CompanionCosmicV2RenderState) {
        self.voice = voice
        self.agent = agent
        self.name = name
        _renderState = State(initialValue: renderState)
        _state = State(initialValue: Self.derivedState(for: voice))
    }

    static func derivedState(for voice: CompanionVoiceController) -> CompanionVoiceIndicatorState {
        var adapter = CompanionVoiceIndicatorAdapter()
        let lineInProgress = voice.lines.last.map { $0.speaker == .voice && !$0.isFinal } ?? false
        return adapter.state(
            phase: voice.phase,
            isStandby: voice.isStandby,
            isInterrupted: voice.isInterrupted,
            remoteLevel: 0,
            voiceLineInProgress: lineInProgress,
            now: 0
        )
    }

    private var fallbackColor: String {
        let c = CompanionIdentityColor.agentRGB(agent?.color)
        return CompanionVoiceRGB(r: c.red, g: c.green, b: c.blue).hex
    }

    private var pictureKey: String? {
        agent?.icon.map { "\($0.host)/\($0.kind.rawValue)/\($0.id)@\($0.version)" }
    }

    private var initials: String {
        CompanionAgentFace.initials(agent?.name ?? name)
    }

    private var attention: Bool { !voice.attention.isEmpty }
    /// Call start: the desktop `connecting` look (swirl + arrival streams) that spirals into the rings on listen.
    private var isConnecting: Bool { voice.phase == .connecting || voice.phase == .reconnecting }
    private var running: Bool { visible && inViewport && scenePhase == .active }

    /// Fixed decorative stage height (independent of Dynamic Type so large text never jitters the stage).
    private var defaultStageHeight: CGFloat {
        verticalSizeClass == .compact ? 148 : 220
    }

    /// Resolve the active stage surface backdrop, matching iOS's elevated dark modal sheet (`#1c1c1e` / `#242426`)
    /// and light sheet (`#ffffff`) rather than assuming flat `#000000`.
    private var resolvedBackdrop: CompanionCosmicV2Backdrop {
        #if canImport(UIKit)
        let style: UIUserInterfaceStyle = colorScheme == .dark ? .dark : .light
        let uiContrast: UIAccessibilityContrast = contrast == .increased ? .high : .normal
        // Check SwiftUI's live environment first; if dark mode resolves flat #000000 (base), elevate to match
        // the modal call sheet's elevated dark surface (#1c1c1e std / #242426 high-contrast).
        let envResolved = Color(uiColor: .systemBackground).resolve(in: environment)
        let envR = Int((Double(envResolved.red) * 255.0).rounded())
        let envG = Int((Double(envResolved.green) * 255.0).rounded())
        let envB = Int((Double(envResolved.blue) * 255.0).rounded())
        if colorScheme == .light || envR > 0 || envG > 0 || envB > 0 {
            return CompanionCosmicV2Backdrop.from(rgb: CompanionCosmicV2RGB(r: envR, g: envG, b: envB))
        }
        let elevatedTraits = UITraitCollection { traits in
            traits.userInterfaceStyle = style
            traits.accessibilityContrast = uiContrast
            traits.userInterfaceLevel = .elevated
        }
        let uiColor = UIColor.systemBackground.resolvedColor(with: elevatedTraits)
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        if uiColor.getRed(&r, green: &g, blue: &b, alpha: &a) {
            return CompanionCosmicV2Backdrop.from(rgb: CompanionCosmicV2RGB(
                r: Int((r * 255.0).rounded()),
                g: Int((g * 255.0).rounded()),
                b: Int((b * 255.0).rounded())
            ))
        }
        #endif
        return colorScheme == .dark
            ? CompanionCosmicV2Backdrop.from(rgb: CompanionCosmicV2RGB(r: 28, g: 28, b: 30))
            : CompanionCosmicV2Backdrop.from(rgb: CompanionCosmicV2RGB(r: 255, g: 255, b: 255))
    }

    private var avatarTaskID: AvatarTaskID {
        AvatarTaskID(
            visible: visible,
            icon: agent?.icon,
            pictureKey: pictureKey,
            fallbackColor: fallbackColor,
            highContrast: contrast == .increased,
            backdropKey: resolvedBackdrop.key
        )
    }

    private var accessibilityText: String {
        let snapshot = CompanionVoiceIndicatorAnnouncer.Snapshot(state: state, muted: voice.isMuted, attention: attention)
        return CompanionVoiceIndicatorAnnouncer.label(snapshot, name: name)
    }

    // Body is split into small explicitly typed pieces for Xcode 26.0.1 Release type-checking.
    var body: some View {
        observingLifecycle(accessibleStage)
    }

    private var accessibleStage: some View {
        GeometryReader { (geo: GeometryProxy) in
            stageLayers(in: geo.size)
        }
        .frame(maxWidth: .infinity)
        .frame(minHeight: 48, idealHeight: defaultStageHeight, maxHeight: 300)
        .clipped()
        .accessibilityElement()
        .accessibilityLabel(accessibilityText)
        .accessibilityIdentifier("voice-avatar")
    }

    @ViewBuilder
    private func stageLayers(in size: CGSize) -> some View {
        let layout = CompanionCosmicV2Layout.layout(width: Double(size.width), height: Double(size.height))
        ZStack(alignment: .topLeading) {
            if let renderState {
                animatedCanvas(renderState: renderState)
            }
            if voice.isMuted, let layout {
                mutedBadgeView(layout: layout)
            }
        }
    }

    private func animatedCanvas(renderState: CompanionCosmicV2RenderState) -> TimelineView<AnimationTimelineSchedule, Canvas<EmptyView>> {
        let interval: Double = reduceMotion ? 1.0 / 12.0 : 1.0 / 30.0
        let schedule: AnimationTimelineSchedule = .animation(minimumInterval: interval, paused: !running)
        let avatarLetters = initials
        return TimelineView(schedule) { (timeline: TimelineViewDefaultContext) -> Canvas<EmptyView> in
            Canvas(rendersAsynchronously: false) { (ctx: inout GraphicsContext, size: CGSize) in
                let now = timeline.date.timeIntervalSinceReferenceDate
                guard let scene = renderState.advanceAndEvaluate(size: size, nowSeconds: now),
                      let sprites = renderState.sprites else {
                    return
                }
                let disc = renderState.avatarDisc(for: scene.layout, palette: sprites.palette, initials: avatarLetters)
                // Mid-resize the scene may still be laid out for the previous size: map it uniformly onto this one.
                let L = scene.layout
                if abs(L.width - Double(size.width)) > 0.5 || abs(L.height - Double(size.height)) > 0.5 {
                    let unit = min(0.47 * Double(size.width), 0.46 * Double(size.height))
                    let k = L.unit > 0 ? unit / L.unit : 1
                    ctx.translateBy(x: size.width / 2 - CGFloat(L.cx * k), y: size.height / 2 - CGFloat(L.cy * k))
                    ctx.scaleBy(x: CGFloat(k), y: CGFloat(k))
                }
                CompanionCosmicV2Renderer.draw(
                    in: &ctx,
                    scene: scene,
                    clock: renderState.clock,
                    sprites: sprites,
                    avatarDisc: disc,
                    initials: avatarLetters
                )
            }
        }
    }

    private func mutedBadgeView(layout: CompanionCosmicV2Layout) -> some View {
        let center = layout.mutedBadgeCenter
        let diameter = CGFloat(layout.mutedBadgeSize)
        return CompanionCosmicV2MutedBadge(diameter: diameter, dark: resolvedBackdrop.mode == .dark)
            .position(x: CGFloat(center.x), y: CGFloat(center.y))
    }

    private func observingLifecycle<Content: View>(_ content: Content) -> some View {
        observingInputs(
            content
                .onAppear { handleAppear() }
                .onDisappear { handleDisappear() }
                .onScrollVisibilityChange(threshold: 0.01) { visibleInScroll in
                    inViewport = visibleInScroll
                    syncActivity()
                }
                .onChange(of: running) { _, _ in syncActivity() }
        )
        .task(id: voice.phase == .live && running) { await pollLevels() }
        .task(id: avatarTaskID) { await loadPaletteAndAvatar() }
    }

    private func observingInputs<Content: View>(_ content: Content) -> some View {
        content
            .onChange(of: reduceMotion) { _, _ in syncInput(level: currentLevel) }
            .onChange(of: contrast) { _, _ in syncInput(level: currentLevel) }
            .onChange(of: colorScheme) { _, _ in syncBackdrop() }
            .onChange(of: agent?.color) { _, _ in syncInput(level: currentLevel) }
            .onChange(of: voice.isMuted) { _, _ in update(level: currentLevel) }
            .onChange(of: attention) { _, _ in update(level: currentLevel) }
            .onChange(of: voice.phase) { _, _ in update(level: 0) }
            .onChange(of: voice.isStandby) { _, _ in update(level: currentLevel) }
            .onChange(of: voice.isInterrupted) { _, _ in update(level: currentLevel) }
            .onChange(of: voice.lines.last?.isFinal) { _, _ in update(level: currentLevel) }
    }

    private var currentLevel: Double {
        renderState?.input.level ?? 0
    }

    private func handleAppear() {
        visible = true
        let initial = Self.derivedState(for: voice)
        if state != initial { state = initial }
        let initialInput = makeInput(state: initial, level: 0)
        if renderState == nil {
            let created = CompanionCosmicV2RenderState(input: initialInput, backdrop: resolvedBackdrop)
            created.connecting = isConnecting
            created.resetClockState(to: initial, reducedMotion: reduceMotion)
            renderState = created
        } else {
            renderState?.connecting = isConnecting
            renderState?.backdrop = resolvedBackdrop
            renderState?.input = initialInput
            renderState?.resetClockState(to: initial, reducedMotion: reduceMotion)
        }
        syncActivity()
        renderState?.usePalette(pictureKey: nil) { nil }
        update(level: 0)
    }

    private func handleDisappear() {
        visible = false
        syncActivity()
    }

    private func syncBackdrop() {
        renderState?.backdrop = resolvedBackdrop
    }

    private func syncInput(level: Double) {
        renderState?.input = makeInput(state: state, level: level)
    }

    private func syncActivity() {
        renderState?.setActivity(mounted: visible, inViewport: inViewport, sceneActive: scenePhase == .active)
    }

    private func pollLevels() async {
        syncActivity()
        guard voice.phase == .live, running else { return }
        while !Task.isCancelled && running {
            let level = await voice.remoteAudioLevel()
            guard !Task.isCancelled, running else { return }
            update(level: level)
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        }
    }

    private func makeInput(state indicatorState: CompanionVoiceIndicatorState, level: Double) -> CompanionVoiceIndicatorInput {
        CompanionVoiceIndicatorInput(
            state: indicatorState,
            muted: voice.isMuted,
            level: level,
            inputLevel: 0,
            outputLevel: level,
            approvalPending: attention,
            reducedMotion: reduceMotion,
            highContrast: contrast == .increased,
            picture: pictureKey.map { CompanionVoiceIndicatorPicture(cacheKey: $0) },
            initials: initials,
            fallbackColor: fallbackColor
        )
    }

    private func update(level: Double) {
        guard let renderState else { return }
        let lineInProgress = voice.lines.last.map { $0.speaker == .voice && !$0.isFinal } ?? false
        let next = renderState.adapter.state(
            phase: voice.phase,
            isStandby: voice.isStandby,
            isInterrupted: voice.isInterrupted,
            remoteLevel: level,
            voiceLineInProgress: lineInProgress,
            now: Date().timeIntervalSinceReferenceDate
        )
        if next != state { state = next }
        renderState.connecting = isConnecting
        renderState.input = makeInput(state: next, level: level)
        if let message = announcer.update(state: next, muted: voice.isMuted, attention: attention, name: name) {
            AccessibilityNotification.Announcement(message).post()
        }
    }

    /// Structured `.task(id:)` palette & local-only avatar loader. Automatically cancelled on disappear or input change,
    /// and guards completion on generation + mounted state so late results can never resurrect unmounted state.
    private func loadPaletteAndAvatar() async {
        guard visible, let renderState, renderState.mounted else { return }
        let icon = agent?.icon
        let key = pictureKey
        renderState.backdrop = resolvedBackdrop
        renderState.input = makeInput(state: state, level: currentLevel)

        guard let read = renderState.beginPaletteRead(pictureKey: key) else { return }
        guard let icon, key != nil else {
            renderState.clearAvatar()
            return
        }

        // Retain an already-loaded local avatar CGImage across contrast/theme changes (no empty-disc flicker).
        if renderState.loadedIcon == icon, let existingCG = renderState.avatarImage {
            let sample = CompanionVoiceIndicatorRenderer.paletteSample(existingCG)
            renderState.completePaletteRead(read, icon: icon, avatarImage: existingCG, sample: sample)
            return
        }

        // Local cache only: never starts a network request, never uploads.
        let image = await CompanionVoiceIndicatorBadgeImage.load(icon: icon, points: 120)
        guard !Task.isCancelled, visible, renderState.mounted, renderState.paletteGeneration == read.generation else {
            return
        }
        guard let image else {
            if renderState.loadedIcon != icon {
                renderState.clearAvatar()
            }
            return
        }
        let sample = CompanionVoiceIndicatorRenderer.paletteSample(image.cgImage)
        renderState.completePaletteRead(read, icon: icon, avatarImage: image.cgImage, sample: sample)
    }
}

/// Struck-through microphone badge shown whenever muted on the lower-right rim of the avatar disc (min 12 pt).
struct CompanionCosmicV2MutedBadge: View {
    let diameter: CGFloat
    let dark: Bool

    var body: some View {
        let bg = dark
            ? Color(.sRGB, red: 0.043, green: 0.102, blue: 0.141, opacity: 0.92)
            : Color(.sRGB, red: 0.96, green: 0.96, blue: 0.97, opacity: 0.94)
        let stroke = dark
            ? Color(.sRGB, red: 0.35, green: 0.42, blue: 0.48, opacity: 0.85)
            : Color(.sRGB, red: 0.65, green: 0.68, blue: 0.72, opacity: 0.9)
        let fg = dark ? Color.white : Color.black
        ZStack {
            Circle().fill(bg)
            Circle().stroke(stroke, lineWidth: 1.0)
            Image(systemName: "mic.slash")
                .font(.system(size: max(7, diameter * 0.54), weight: .semibold))
                .foregroundStyle(fg)
        }
        .frame(width: diameter, height: diameter)
        .accessibilityHidden(true)
    }
}
