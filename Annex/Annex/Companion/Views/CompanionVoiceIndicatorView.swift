import SwiftUI

// Voice indicator, cosmic V1 (#1024; docs/voice/VISUAL_CONTRACT.md). Replaces the call screen's avatar ring.
// Visual only: reads the call, never changes it, never answers approvals, uploads nothing. The palette comes
// from the LOCAL cached Dispatcher picture or the agent colour; no picture leaves the phone.

struct CompanionVoiceIndicatorView: View {
    @Bindable var voice: CompanionVoiceController
    let agent: CompanionAgent?
    let name: String
    /// Defaults to Cosmic V2 (#1044). Kept toggleable to `v1Body` for easy revert and V1-specific tests.
    private let useV1: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.scenePhase) private var scenePhase
    @State private var model: CompanionVoiceIndicatorModel?
    @State private var state: CompanionVoiceIndicatorState = .idle
    @State private var announcer = CompanionVoiceIndicatorAnnouncer()
    @State private var visible = false
    @State private var inViewport = false

    init(voice: CompanionVoiceController, agent: CompanionAgent?, name: String, model: CompanionVoiceIndicatorModel? = nil, useV1: Bool = false) {
        self.voice = voice; self.agent = agent; self.name = name; self.useV1 = useV1
        _model = State(initialValue: model)
    }

    private var fallbackColor: String {
        let c = CompanionIdentityColor.agentRGB(agent?.color)
        return CompanionVoiceRGB(r: c.red, g: c.green, b: c.blue).hex
    }
    private var pictureKey: String? {
        agent?.icon.map { "\($0.host)/\($0.kind.rawValue)/\($0.id)@\($0.version)" }
    }
    private var attention: Bool { !voice.attention.isEmpty }
    private var running: Bool { visible && inViewport && scenePhase == .active }

    // `body` hosts Cosmic V2 (#1044) by default; `v1Body` stays split into explicitly typed pieces so
    // Xcode 26.0.1 Release builds type-check cleanly and reverting is one line.
    @ViewBuilder
    var body: some View {
        if useV1 {
            v1Body
        } else {
            CompanionCosmicV2View(voice: voice, agent: agent, name: name, model: model)
        }
    }

    private var v1Body: some View {
        observingLifecycle(accessibleIndicator)
    }

    private var accessibleIndicator: some View {
        GeometryReader { (geo: GeometryProxy) in layers(in: geo.size) }
            .aspectRatio(1, contentMode: .fit)
            .frame(maxWidth: 300)
            .accessibilityElement()
            .accessibilityLabel(accessibilityText)
            .accessibilityIdentifier("voice-avatar")
    }

    private var accessibilityText: String {
        let snapshot = CompanionVoiceIndicatorAnnouncer.Snapshot(state: state, muted: voice.isMuted, attention: attention)
        return CompanionVoiceIndicatorAnnouncer.label(snapshot, name: name)
    }

    /// Same tree as before the split: an optional animated frame, then the optional badge layer.
    @ViewBuilder private func layers(in size: CGSize) -> some View {
        let side: CGFloat = min(size.width, size.height)
        let layout = CompanionVoiceIndicatorRenderer.Layout(size: side)
        ZStack(alignment: .topLeading) {
            if let model { animatedFrame(model) }
            if layout.showsBadge { badgeLayer(layout: layout, size: size, side: side) }
        }
    }

    private func animatedFrame(_ model: CompanionVoiceIndicatorModel) -> TimelineView<AnimationTimelineSchedule, Canvas<EmptyView>> {
        let interval: Double = reduceMotion ? 1.0 / 12 : 1.0 / 30
        let schedule: AnimationTimelineSchedule = .animation(minimumInterval: interval, paused: !running)
        return TimelineView(schedule) { (timeline: TimelineViewDefaultContext) -> Canvas<EmptyView> in
            Canvas(rendersAsynchronously: false) { (ctx: inout GraphicsContext, size: CGSize) in
                model.frame(&ctx, size: size, now: timeline.date.timeIntervalSinceReferenceDate)
            }
        }
    }

    @ViewBuilder private func badgeLayer(layout: CompanionVoiceIndicatorRenderer.Layout, size: CGSize, side: CGFloat) -> some View {
        let dx: CGFloat = (size.width - side) / 2, dy: CGFloat = (size.height - side) / 2
        CompanionVoiceIndicatorBadge(agent: agent, name: name, size: layout.badgeRadius * 2)
            .position(x: dx + layout.badgeCenter.x, y: dy + layout.badgeCenter.y)
        if voice.isMuted {
            // Re-stamp the muted glyph above the picture so the face never hides it.
            CompanionVoiceMutedGlyph(radius: layout.mutedGlyphRadius)
                .position(x: dx + layout.mutedGlyphCenter.x, y: dy + layout.mutedGlyphCenter.y)
        }
    }

    private func observingLifecycle<Content: View>(_ content: Content) -> some View {
        observingInputs(content
            .onAppear {
                visible = true
                if model == nil { model = CompanionVoiceIndicatorModel(input: input(level: 0)) }
                syncActivity()
                refreshPalette()
            }
            .onDisappear { visible = false; syncActivity() }
            .onScrollVisibilityChange(threshold: 0.01) { inViewport = $0; syncActivity() }
            .onChange(of: running) { _, _ in syncActivity() })
        .task(id: voice.phase == .live && running) { await pollLevels() }
    }

    private func observingInputs<Content: View>(_ content: Content) -> some View {
        content
            .onChange(of: reduceMotion) { _, _ in model?.input = input(level: model?.input.level ?? 0) }
            .onChange(of: contrast) { _, _ in model?.input = input(level: model?.input.level ?? 0); refreshPalette() }
            .onChange(of: agent?.color) { _, _ in model?.input = input(level: model?.input.level ?? 0); refreshPalette() }
            .onChange(of: agent?.icon) { _, _ in refreshPalette() }
            .onChange(of: voice.isMuted) { _, _ in update(level: model?.input.level ?? 0) }
            .onChange(of: attention) { _, _ in update(level: model?.input.level ?? 0) }
            .onChange(of: voice.phase) { _, _ in update(level: 0) }
    }

    private func pollLevels() async {
        syncActivity()
        guard voice.phase == .live, running else { return }
        while !Task.isCancelled {
            guard let model, let level = await model.pollLevel({ await voice.remoteAudioLevel() }) else { return }
            update(level: level)
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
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

    private func syncActivity() {
        model?.setActivity(mounted: visible, inViewport: inViewport, sceneActive: scenePhase == .active)
    }

    private func refreshPalette() {
        guard let model else { return }
        let icon = agent?.icon, key = pictureKey
        model.input = input(level: model.input.level)
        guard let read = model.beginPaletteRead(pictureKey: key) else { return }
        guard let icon, key != nil else { return }
        Task {
            // Local cache only: never starts a request, never uploads.
            let image = await CompanionIconStore.shared.cachedImage(for: icon, points: 48)
            guard let image else { return }
            let sample = CompanionVoiceIndicatorRenderer.paletteSample(image.cgImage)
            model.completePaletteRead(read, sample: sample)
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

/// Badge requests use exactly the same cache-only loader tested in SwiftPM. A miss shows initials.
private struct CompanionVoiceIndicatorBadge: View {
    let agent: CompanionAgent?
    let name: String
    let size: Double
    @State private var image: CompanionIconImage?
    @State private var loadedIcon: CompanionIconReference?
    var body: some View {
        Group {
            if loadedIcon == agent?.icon, let image {
                Image(uiImage: UIImage(cgImage: image.cgImage)).resizable().scaledToFill()
            } else {
                CompanionIdentityFace(name: agent?.name ?? name, color: agent?.color, emoji: nil, icon: nil, size: size, cachedOnly: true)
            }
        }
        .frame(width: size, height: size).clipShape(Circle()).accessibilityHidden(true)
        .task(id: agent?.icon) {
            let icon = agent?.icon
            image = nil; loadedIcon = nil
            guard let icon else { return }
            let cached = await CompanionVoiceIndicatorBadgeImage.load(icon: icon, points: size)
            guard !Task.isCancelled else { return }
            image = cached; loadedIcon = icon
        }
    }
}
