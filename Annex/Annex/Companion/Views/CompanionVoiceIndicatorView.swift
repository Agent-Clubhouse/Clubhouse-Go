import SwiftUI

// Voice indicator, cosmic V1 (#1024; docs/voice/VISUAL_CONTRACT.md). Replaces the call screen's avatar ring.
// Visual only: reads the call, never changes it, never answers approvals, uploads nothing. The palette comes
// from the LOCAL cached Dispatcher picture or the agent colour; no picture leaves the phone.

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
    private var paletteKey: String?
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

    func frame(_ ctx: inout GraphicsContext, size: CGSize, now: Double) {
        if let dt = clock.tick(now: now, reducedMotion: input.reducedMotion) {
            engine.step(input, realDt: dt.realDt, visualDt: dt.visualDt)
        }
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
    func releaseResources() { sprites.removeAll(); current = nil; paletteKey = nil; clock.suspend() }
}

struct CompanionVoiceIndicatorView: View {
    @Bindable var voice: CompanionVoiceController
    let agent: CompanionAgent?
    let name: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.scenePhase) private var scenePhase
    @State private var model: CompanionVoiceIndicatorModel?
    @State private var state: CompanionVoiceIndicatorState = .idle
    @State private var announcer = CompanionVoiceIndicatorAnnouncer()
    @State private var visible = false

    private var fallbackColor: String {
        let c = CompanionIdentityColor.agentRGB(agent?.color)
        return CompanionVoiceRGB(r: c.red, g: c.green, b: c.blue).hex
    }
    private var pictureKey: String? {
        agent?.icon.map { "\($0.host)/\($0.kind.rawValue)/\($0.id)@\($0.version)" }
    }
    private var attention: Bool { !voice.attention.isEmpty }
    private var running: Bool { visible && scenePhase == .active }

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let layout = CompanionVoiceIndicatorRenderer.Layout(size: side)
            ZStack(alignment: .topLeading) {
                if let model {
                    TimelineView(.animation(minimumInterval: reduceMotion ? 1.0 / 12 : 1.0 / 30, paused: !running)) { timeline in
                        Canvas(rendersAsynchronously: false) { ctx, size in
                            model.frame(&ctx, size: size, now: timeline.date.timeIntervalSinceReferenceDate)
                        }
                    }
                }
                if layout.showsBadge {
                    let dx = (geo.size.width - side) / 2, dy = (geo.size.height - side) / 2
                    CompanionVoiceFace(agent: agent, name: name, size: layout.badgeRadius * 2)
                        .position(x: dx + layout.badgeCenter.x, y: dy + layout.badgeCenter.y)
                    if voice.isMuted {
                        // Re-stamp the muted glyph above the picture so the face never hides it.
                        CompanionVoiceMutedGlyph(radius: layout.mutedGlyphRadius)
                            .position(x: dx + layout.mutedGlyphCenter.x, y: dy + layout.mutedGlyphCenter.y)
                    }
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .frame(maxWidth: 300)
        .accessibilityElement()
        .accessibilityLabel(CompanionVoiceIndicatorAnnouncer.label(.init(state: state, muted: voice.isMuted, attention: attention), name: name))
        .accessibilityIdentifier("voice-avatar")
        .onAppear {
            visible = true
            if model == nil { model = CompanionVoiceIndicatorModel(input: input(level: 0)) }
            refreshPalette()
        }
        .onDisappear { visible = false; model?.releaseResources() }
        .onChange(of: running) { _, now in if !now { model?.suspend() } }
        .onChange(of: reduceMotion) { _, _ in model?.input = input(level: model?.input.level ?? 0) }
        .onChange(of: contrast) { _, _ in model?.input = input(level: model?.input.level ?? 0); refreshPalette() }
        .onChange(of: agent?.color) { _, _ in model?.input = input(level: model?.input.level ?? 0); refreshPalette() }
        .onChange(of: agent?.icon) { _, _ in refreshPalette() }
        .onChange(of: voice.isMuted) { _, _ in update(level: model?.input.level ?? 0) }
        .onChange(of: attention) { _, _ in update(level: model?.input.level ?? 0) }
        .onChange(of: voice.phase) { _, _ in update(level: 0) }
        .task(id: voice.phase == .live && running) {
            guard voice.phase == .live, running else { return }
            while !Task.isCancelled {
                update(level: await voice.remoteAudioLevel())
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
        }
    }

    private func input(level: Double) -> CompanionVoiceIndicatorInput {
        CompanionVoiceIndicatorInput(state: state, muted: voice.isMuted, level: level, inputLevel: 0, outputLevel: level,
                                     approvalPending: attention, reducedMotion: reduceMotion,
                                     highContrast: contrast == .increased, picture: pictureKey.map { .init(cacheKey: $0) },
                                     initials: nil, fallbackColor: fallbackColor)
    }

    private func update(level: Double) {
        guard let model else { return }
        let lineInProgress = voice.lines.last.map { $0.speaker == .voice && !$0.isFinal } ?? false
        let next = model.adapter.state(phase: voice.phase, isStandby: voice.isStandby, isInterrupted: voice.isInterrupted,
                                       remoteLevel: level, voiceLineInProgress: lineInProgress,
                                       now: Date().timeIntervalSinceReferenceDate)
        if next != state { state = next }
        model.input = input(level: level)
        model.input.state = next
        if let message = announcer.update(state: next, muted: voice.isMuted, attention: attention, name: name) {
            AccessibilityNotification.Announcement(message).post()
        }
    }

    private func refreshPalette() {
        guard let model else { return }
        let icon = agent?.icon, key = pictureKey
        model.usePalette(pictureKey: nil) { nil }
        guard let icon, let key else { return }
        Task {
            // Local cache only: never starts a request, never uploads.
            let image = await CompanionIconStore.shared.cachedImage(for: icon, points: 48)
            guard let image else { return }
            let sample = CompanionVoiceIndicatorRenderer.paletteSample(image.cgImage)
            model.usePalette(pictureKey: key) { sample }
        }
    }
}

/// The explicit muted cue (circle and slash), matching the renderer's glyph.
struct CompanionVoiceMutedGlyph: View {
    let radius: Double
    var body: some View {
        let red = Color(red: 1, green: 123 / 255, blue: 137 / 255)
        ZStack {
            Circle().fill(Color(red: 0.039, green: 0.051, blue: 0.071))
            Circle().stroke(red, lineWidth: 1.8)
            Path { p in
                p.move(to: CGPoint(x: radius * 0.48, y: radius * 0.48))
                p.addLine(to: CGPoint(x: radius * 1.52, y: radius * 1.52))
            }
            .stroke(red, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
        }
        .frame(width: radius * 2, height: radius * 2)
        .accessibilityHidden(true)
    }
}
