import CoreGraphics
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import XCTest
import AnnexTestSupport
@testable import ClubhouseGo

/// #1044 Cosmic orbital (spec v1.0.0) render checks on the live SwiftUI Canvas path, plus optional proof
/// captures: set TEST_RUNNER_GO_1044_CAPTURE_DIR to write native stills for the spec's comparison fixtures
/// (same sizes, dpr, timeline and capture times as the desktop reference media), phone-stage stills and
/// short motion GIFs.
final class CompanionCosmicOrbitalCaptureTests: XCTestCase {
    private typealias Fixture = CompanionCosmicFixture

    private func indicatorState(_ s: Fixture.State) -> CompanionVoiceIndicatorState {
        switch s {
        case .idle, .connecting: .idle
        case .listen: .listen
        case .speak: .speak
        case .think: .think
        }
    }

    /// Step a fixture at 60 fps from t = 0 and call `capture` on every wanted frame (whole 60 fps frames).
    private func run(
        _ f: Fixture,
        scene: CompanionCosmicV2Scene,
        frames wanted: Set<Int>,
        capture: (Int, CompanionCosmicV2Clock) throws -> Void
    ) rethrows {
        let first = f.stateAt(0)
        var clock = CompanionCosmicV2Clock(
            state: indicatorState(first.state), reducedMotion: f.reducedMotion, connecting: first.state == .connecting
        )
        scene.resetMorph()
        let last = wanted.max() ?? 0
        for frame in 0...last {
            let s = f.stateAt(Double(frame) / 60)
            let input = CompanionVoiceIndicatorInput(
                state: indicatorState(s.state), muted: f.muted, level: s.level,
                reducedMotion: f.reducedMotion, highContrast: f.highContrast, fallbackColor: f.agentColor
            )
            clock.step(nowMs: Double(frame) * 1000 / 60, input: input, connecting: s.state == .connecting)
            scene.morph.step(clock: clock)
            if wanted.contains(frame) {
                scene.evaluate(clock: clock)
                try capture(frame, clock)
            }
        }
    }

    @MainActor
    private func render(_ f: Fixture, scene: CompanionCosmicV2Scene, clock: CompanionCosmicV2Clock, scale: Double) throws -> CGImage {
        let backdrop = CompanionCosmicV2Backdrop.from(rgb: CompanionCosmicV2RGB(r: f.backdrop.r, g: f.backdrop.g, b: f.backdrop.b))
        let pal = CompanionCosmicV2Palette.fromColor(f.agentColor, highContrast: f.highContrast, backdrop: backdrop)
        let sprites = try XCTUnwrap(CompanionCosmicV2Sprites(palette: pal))
        let rs = CompanionCosmicV2RenderState(
            input: CompanionVoiceIndicatorInput(state: .listen, muted: false, level: 0, reducedMotion: false, fallbackColor: f.agentColor), backdrop: backdrop
        )
        let disc = rs.avatarDisc(for: scene.layout, palette: pal, initials: f.initials)
        let bg = Color(.sRGB, red: backdrop.rgb.red, green: backdrop.rgb.green, blue: backdrop.rgb.blue, opacity: 1)
        let layout = scene.layout
        let c = clock
        let view = ZStack(alignment: .topLeading) {
            bg
            Canvas(rendersAsynchronously: false) { ctx, _ in
                CompanionCosmicV2Renderer.draw(in: &ctx, scene: scene, clock: c, sprites: sprites, avatarDisc: disc, initials: f.initials)
            }
            if f.muted {
                CompanionCosmicV2MutedBadge(diameter: CGFloat(layout.mutedBadgeSize), dark: backdrop.mode == .dark)
                    .position(x: CGFloat(layout.mutedBadgeCenter.x), y: CGFloat(layout.mutedBadgeCenter.y))
            }
        }
        .frame(width: f.width, height: f.height)
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        return try XCTUnwrap(renderer.cgImage)
    }

    private func phoneVariant(_ f: Fixture, id: String, width: Double, height: Double) -> Fixture {
        Fixture(
            id: id, width: width, height: height, dpr: 3, backdrop: f.backdrop, agentColor: f.agentColor, initials: f.initials,
            highContrast: f.highContrast, reducedMotion: f.reducedMotion, muted: f.muted, seed: f.seed,
            timeline: f.timeline, captureAtS: f.captureAtS
        )
    }

    // MARK: - Always-on checks

    /// The call states put dust both behind (occluded by the opaque disc) and in front of the face, and nothing
    /// is drawn outside the containment ellipse (stage corners stay transparent) on the phone hero stage.
    @MainActor
    func testPhoneStageRingsPassBehindAndInFrontOfTheFace() throws {
        let f = phoneVariant(Fixture.all[0], id: "phone", width: 393, height: 220)
        let scene = try XCTUnwrap(CompanionCosmicV2Scene(width: f.width, height: f.height))
        XCTAssertEqual(Set(scene.dust.map(\.ring).filter { $0 >= 0 }), [0, 1, 2], "three rings on the phone stage")
        try run(f, scene: scene, frames: [6 * 60]) { _, _ in
            let drawn = scene.poses.filter { $0.alpha > 0.002 && $0.r > 0.05 }
            XCTAssertGreaterThan(drawn.filter(\.occluded).count, 0, "rear arcs pass behind the avatar")
            XCTAssertGreaterThan(drawn.filter { $0.z >= 0 }.count, 0)
            XCTAssertGreaterThan(drawn.filter { $0.blur > CompanionCosmicOrbitalSpec.softFrom }.count, 0, "near arcs defocus")
            for p in drawn {
                let dx = (p.x - scene.layout.cx) / scene.layout.rx
                let dy = (p.y - scene.layout.cy) / scene.layout.ry
                XCTAssertLessThan(dx * dx + dy * dy, 1.0001, "dust stays inside containment")
            }
        }
        let pill = try XCTUnwrap(CompanionCosmicV2Scene(width: 56, height: 56))
        XCTAssertEqual(Set(pill.dust.map(\.ring).filter { $0 >= 0 }), [0, 1], "two rings in the 56 pt pill")
    }

    /// Frame cost on the phone hero stage (evaluate + Canvas draw), printed as COSMIC_ORBITAL_PERF.
    @MainActor
    func testPhoneStageFrameCost() throws {
        let f = phoneVariant(Fixture.all[0], id: "phone", width: 393, height: 220)
        let scene = try XCTUnwrap(CompanionCosmicV2Scene(width: f.width, height: f.height))
        let backdrop = CompanionCosmicV2Backdrop.from(rgb: CompanionCosmicV2RGB(r: f.backdrop.r, g: f.backdrop.g, b: f.backdrop.b))
        let pal = CompanionCosmicV2Palette.fromColor(f.agentColor, highContrast: false, backdrop: backdrop)
        let sprites = try XCTUnwrap(CompanionCosmicV2Sprites(palette: pal))
        var samples: [Double] = []
        var evalSamples: [Double] = []
        let wanted = Set(stride(from: 6 * 60, to: 10 * 60, by: 4))
        try run(f, scene: scene, frames: wanted) { _, clock in
            let t0 = CFAbsoluteTimeGetCurrent()
            scene.evaluate(clock: clock)
            let t1 = CFAbsoluteTimeGetCurrent()
            let c = clock
            let canvas = Canvas(rendersAsynchronously: false) { ctx, _ in
                CompanionCosmicV2Renderer.draw(in: &ctx, scene: scene, clock: c, sprites: sprites, avatarDisc: nil, initials: "NV")
            }.frame(width: f.width, height: f.height)
            let r = ImageRenderer(content: canvas)
            r.scale = 3
            _ = r.cgImage
            let t2 = CFAbsoluteTimeGetCurrent()
            samples.append((t2 - t0) * 1000)
            evalSamples.append((t1 - t0) * 1000)
        }
        samples.sort()
        evalSamples.sort()
        // Main-thread stalls: a scene (dust population) is rebuilt whenever the stage size changes, so time one
        // build, then replay an animated stage resize (as at call start / hang-up) through the live render-state path.
        var builds: [Double] = []
        for _ in 0..<9 {
            let t0 = CFAbsoluteTimeGetCurrent()
            _ = CompanionCosmicV2Scene(width: 393, height: 220)
            builds.append((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        }
        builds.sort()
        let rs = CompanionCosmicV2RenderState(
            input: CompanionVoiceIndicatorInput(state: .listen, muted: false, level: 0.1, reducedMotion: false, fallbackColor: f.agentColor),
            backdrop: backdrop
        )
        rs.setActivity(mounted: true, inViewport: true, sceneActive: true)
        rs.usePalette(pictureKey: nil) { nil }
        var resizeFrames: [Double] = []
        var now = 1000.0
        for h in stride(from: 60.0, through: 220.0, by: 160.0 / 18.0) { // ~0.3 s grow at 60 fps
            now += 1.0 / 60.0
            let t0 = CFAbsoluteTimeGetCurrent()
            if let sc = rs.advanceAndEvaluate(size: CGSize(width: 393, height: h), nowSeconds: now), let sp = rs.sprites {
                let disc = rs.avatarDisc(for: sc.layout, palette: sp.palette, initials: "NV")
                let c = rs.clock
                let canvas = Canvas(rendersAsynchronously: false) { ctx, _ in
                    CompanionCosmicV2Renderer.draw(in: &ctx, scene: sc, clock: c, sprites: sp, avatarDisc: disc, initials: "NV")
                }.frame(width: 393, height: h)
                let r = ImageRenderer(content: canvas)
                r.scale = 3
                _ = r.cgImage
            }
            resizeFrames.append((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        }
        // Hold the final size: the debounced scene settles to it (one rebuild, not one per animation frame).
        var settled: CompanionCosmicV2Scene?
        for _ in 0..<20 {
            now += 1.0 / 60.0
            settled = rs.advanceAndEvaluate(size: CGSize(width: 393, height: 220), nowSeconds: now)
        }
        XCTAssertEqual(settled?.layout.height ?? 0, 220, accuracy: 0.5, "scene settles at the final stage size")
        let resizeSorted = resizeFrames.sorted()
        let line = "COSMIC_ORBITAL_PERF phone_393x220_motes=\(scene.dust.count) listen+speak median=\(String(format: "%.2f", samples[samples.count / 2]))ms p95=\(String(format: "%.2f", samples[Int(Double(samples.count) * 0.95)]))ms evalMedian=\(String(format: "%.3f", evalSamples[evalSamples.count / 2]))ms"
            + "\nCOSMIC_ORBITAL_SCENE_BUILD 393x220 median=\(String(format: "%.2f", builds[builds.count / 2]))ms max=\(String(format: "%.2f", builds.last!))ms"
            + "\nCOSMIC_ORBITAL_ANIMATED_RESIZE frames=\(resizeFrames.count) median=\(String(format: "%.2f", resizeSorted[resizeSorted.count / 2]))ms max=\(String(format: "%.2f", resizeSorted.last!))ms total=\(String(format: "%.1f", resizeFrames.reduce(0, +)))ms"
        print(line)
        if let dir = ProcessInfo.processInfo.environment["GO_1044_CAPTURE_DIR"], !dir.isEmpty {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try line.write(toFile: dir + "/perf-orbital.txt", atomically: true, encoding: .utf8)
        }
    }

    // MARK: - Optional proof captures

    @MainActor
    func testProofCaptures() throws {
        guard let outDir = ProcessInfo.processInfo.environment["GO_1044_CAPTURE_DIR"], !outDir.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_GO_1044_CAPTURE_DIR to write #1044 proof captures")
        }
        let dir = URL(fileURLWithPath: outDir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1) The spec's 10 fixtures at the desktop reference sizes, dpr and capture times.
        for f in Fixture.all {
            let scene = try XCTUnwrap(CompanionCosmicV2Scene(width: f.width, height: f.height))
            let frames = Set(f.captureAtS.map { Int(($0 * 60).rounded()) })
            try run(f, scene: scene, frames: frames) { frame, clock in
                let img = try render(f, scene: scene, clock: clock, scale: f.dpr)
                try writePNG(img, to: dir.appending(path: "native-\(f.id)-t\(String(format: "%.1f", Double(frame) / 60)).png"))
            }
        }

        // 2) The same timelines on phone stages: portrait hero, landscape hero, large AX text (the stage is
        //    fixed-height, so AX text leaves it unchanged), narrow width, and the 56 pt pill.
        let byId = Dictionary(uniqueKeysWithValues: Fixture.all.map { ($0.id, $0) })
        let phone: [(String, String, Double, Double)] = [
            ("call-dark-wide", "phone-portrait-call-dark", 393, 220),
            ("call-light-wide", "phone-portrait-call-light", 393, 220),
            ("call-dark-wide", "phone-landscape-call-dark", 680, 148),
            ("narrow-dark", "phone-narrow-320-dark", 320, 220),
            ("ax-large-dark", "phone-ax-large-dark", 393, 220),
            ("high-contrast-dark", "phone-high-contrast-dark", 393, 220),
            ("high-contrast-light", "phone-high-contrast-light", 393, 220),
            ("muted-dark", "phone-muted-dark", 393, 220),
            ("muted-light", "phone-muted-light", 393, 220),
            ("reduce-motion-dark", "phone-reduce-motion-dark", 393, 220),
            ("compact-pill-dark", "phone-compact-pill-dark", 56, 56),
        ]
        for (src, id, w, h) in phone {
            let f = phoneVariant(byId[src]!, id: id, width: w, height: h)
            let scene = try XCTUnwrap(CompanionCosmicV2Scene(width: w, height: h))
            let frames = Set(f.captureAtS.map { Int(($0 * 60).rounded()) })
            try run(f, scene: scene, frames: frames) { frame, clock in
                let img = try render(f, scene: scene, clock: clock, scale: 3)
                try writePNG(img, to: dir.appending(path: "\(id)-t\(String(format: "%.1f", Double(frame) / 60)).png"))
            }
        }

        // 3) Motion: the call timeline (connecting -> listen -> speak -> listen) at 15 fps, desktop size and phone stage;
        //    plus call start (t 2.5-6 s) on the phone stage at 30 fps to show the swirl spiralling into the rings.
        let gifs: [(Fixture, String, Double, Double, Double, Int)] = [
            (Fixture.all[0], "native-call-dark-wide", 0, 13, 1, 4),
            (phoneVariant(Fixture.all[0], id: "p", width: 393, height: 220), "phone-portrait-call-dark", 0, 13, 2, 4),
            (phoneVariant(Fixture.all[0], id: "p", width: 393, height: 220), "phone-call-start-dark", 2.5, 6, 2, 2),
            (phoneVariant(byId["reduce-motion-dark"]!, id: "p", width: 393, height: 220), "phone-reduce-motion-dark", 0, 13, 2, 5),
        ]
        for (f, name, from, to, scale, step) in gifs {
            let scene = try XCTUnwrap(CompanionCosmicV2Scene(width: f.width, height: f.height))
            let frames = Set(stride(from: Int(from * 60), through: Int(to * 60), by: step))
            var images: [CGImage] = []
            try run(f, scene: scene, frames: frames) { _, clock in
                images.append(try render(f, scene: scene, clock: clock, scale: scale))
            }
            try writeGIF(images, delay: Double(step) / 60, to: dir.appending(path: "\(name).gif"))
        }
    }

    private func writePNG(_ image: CGImage, to url: URL) throws {
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }

    private func writeGIF(_ images: [CGImage], delay: Double, to url: URL) throws {
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, images.count, nil))
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let frameProps = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]] as CFDictionary
        for img in images { CGImageDestinationAddImage(dest, img, frameProps) }
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }
}
