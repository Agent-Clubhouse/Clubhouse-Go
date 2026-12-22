import CoreGraphics
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import ClubhouseGo

/// Essential parity, lifecycle pause, render, performance, and visual capture tests for Cosmic V2 (#1044).
/// Golden fixture values come directly from desktop Agent-Clubhouse/Clubhouse PR #5200 (aeaa03228).
final class CompanionCosmicV2Tests: XCTestCase {
    private func makeInput(
        _ state: CompanionVoiceIndicatorState,
        level: Double = 0,
        muted: Bool = false,
        reducedMotion: Bool = false,
        approval: Bool = false,
        fallback: String = "cyan"
    ) -> CompanionVoiceIndicatorInput {
        CompanionVoiceIndicatorInput(
            state: state,
            muted: muted,
            level: level,
            approvalPending: approval,
            reducedMotion: reducedMotion,
            fallbackColor: fallback
        )
    }

    // MARK: - 1. Layout, Backing Bounds & State Transitions Parity

    func testLayoutAndBackingMatchDesktopGoldenFixtures() throws {
        XCTAssertNil(CompanionCosmicV2Layout.layout(width: 47, height: 47))

        let desktop = try XCTUnwrap(CompanionCosmicV2Layout.layout(width: 1160, height: 400))
        XCTAssertEqual(desktop.tier, .l)
        XCTAssertEqual(desktop.cx, 580, accuracy: 1e-12)
        XCTAssertEqual(desktop.cy, 200, accuracy: 1e-12)
        XCTAssertEqual(desktop.unit, 184, accuracy: 1e-12)
        XCTAssertEqual(desktop.maxReachX, 2.6, accuracy: 1e-12)
        XCTAssertEqual(desktop.pictureR, 57.04, accuracy: 1e-12)
        XCTAssertEqual(desktop.minOrbitNdc, 0.3984736355226642, accuracy: 1e-12)
        XCTAssertEqual(desktop.focalNdc, 6.4765999999999995, accuracy: 1e-12)

        let phone = try XCTUnwrap(CompanionCosmicV2Layout.layout(width: 360, height: 220))
        XCTAssertEqual(phone.tier, .m)
        XCTAssertEqual(phone.cx, 180, accuracy: 1e-12)
        XCTAssertEqual(phone.cy, 110, accuracy: 1e-12)
        XCTAssertEqual(phone.maxReachX, 1.6719367588932805, accuracy: 1e-12)
        XCTAssertEqual(phone.pictureR, 31.372, accuracy: 1e-12)
        XCTAssertEqual(phone.minOrbitNdc, 0.4155033218400471, accuracy: 1e-12)
        XCTAssertEqual(phone.focalNdc, 4.164794466403161, accuracy: 1e-12)

        let pill = try XCTUnwrap(CompanionCosmicV2Layout.layout(width: 56, height: 56))
        XCTAssertEqual(pill.tier, .s)
        XCTAssertEqual(pill.pictureR, 11.0768, accuracy: 1e-12)
        XCTAssertEqual(pill.minOrbitNdc, 0.5885753931544867, accuracy: 1e-12)

        let stage = CompanionCosmicV2BackingSize.compute(width: 1200, height: 400, devicePixelRatio: 2)
        XCTAssertEqual(stage, CompanionCosmicV2BackingSize(width: 2400, height: 800, scale: 2))

        let huge = CompanionCosmicV2BackingSize.compute(width: 1600, height: 1600, devicePixelRatio: 2)
        XCTAssertEqual(huge.width, 1549)
        XCTAssertEqual(huge.height, 1549)
        XCTAssertLessThanOrEqual(huge.width * huge.height, CompanionCosmicV2Contract.maxBackingPixels)

        let ultra = CompanionCosmicV2BackingSize.compute(width: 2000, height: 500, devicePixelRatio: 3)
        XCTAssertEqual(ultra.width, 2400)
        XCTAssertEqual(ultra.height, 600)
        XCTAssertEqual(ultra.scale, 1.2, accuracy: 1e-12)
    }

    func testStateTransitionsAndReducedMotionMatchDesktop() {
        var clock = CompanionCosmicV2Clock(state: .listen, reducedMotion: false)
        let listen = makeInput(.listen, level: 0.25)
        let speak = makeInput(.speak, level: 0.85, approval: true)

        for i in 0...30 {
            clock.step(nowMs: Double(i) * 1000.0 / 30.0, input: listen)
        }
        XCTAssertEqual(clock.realClock, 1.0, accuracy: 1e-9)
        XCTAssertEqual(clock.envFast, 0.24999999998858186, accuracy: 1e-9)
        XCTAssertEqual(clock.envSlow, 0.24917537356101524, accuracy: 1e-9)
        XCTAssertEqual(clock.yawPhase, 0.05, accuracy: 1e-9)
        XCTAssertEqual(clock.orbitPhase, 0.7936454156724453, accuracy: 1e-9)
        XCTAssertEqual(clock.fluidPhase, 0.6715606104019386, accuracy: 1e-9)
        XCTAssertEqual(clock.cloudScale, 0.94, accuracy: 1e-12)

        for i in 31...60 {
            clock.step(nowMs: Double(i) * 1000.0 / 30.0, input: speak)
        }
        XCTAssertEqual(clock.realClock, 2.0, accuracy: 1e-9)
        XCTAssertEqual(clock.envFast, 0.8499999999725965, accuracy: 1e-9)
        XCTAssertEqual(clock.envSlow, 0.8480181765113811, accuracy: 1e-9)
        XCTAssertEqual(clock.weights.listen, 0.001930454136227708, accuracy: 1e-9)
        XCTAssertEqual(clock.weights.speak, 0.9980695458637723, accuracy: 1e-9)
        XCTAssertEqual(clock.approvalWeight, 0.9961340798605272, accuracy: 1e-9)
        XCTAssertEqual(clock.yawPhase, 0.1428183097966576, accuracy: 1e-9)
        XCTAssertEqual(clock.orbitPhase, 2.176906692384127, accuracy: 1e-9)
        XCTAssertEqual(clock.fluidPhase, 2.184418043834028, accuracy: 1e-9)
        XCTAssertEqual(clock.pulsePhase, 1.884955592153875, accuracy: 1e-9)
        XCTAssertEqual(clock.cloudScale, 1.11454349066491, accuracy: 1e-9)

        // Muted listen dims corona; speak is unaffected by mic mute.
        var mutedClock = CompanionCosmicV2Clock(state: .listen, reducedMotion: false)
        let mutedListen = makeInput(.listen, level: 0.9, muted: true)
        for i in 0...60 { mutedClock.step(nowMs: Double(i) * 1000.0 / 30.0, input: mutedListen) }
        XCTAssertLessThan(mutedClock.coronaAlpha, 0.56)
        XCTAssertEqual(mutedClock.envFast, 0.0, accuracy: 1e-12)

        // Reduce Motion throttles to <= 12 fps at 0.22x visual speed, and suspend has 0 catch-up.
        var rm = CompanionCosmicV2Clock(state: .speak, reducedMotion: true)
        let rmInput = makeInput(.speak, level: 0.9, reducedMotion: true)
        rm.step(nowMs: 0, input: rmInput)
        var drawn = 0
        for ms in stride(from: 16.0, through: 2000.0, by: 16.0) {
            if rm.step(nowMs: ms, input: rmInput) == .advanced { drawn += 1 }
        }
        XCTAssertLessThanOrEqual(drawn, 25)
        XCTAssertGreaterThanOrEqual(drawn, 20)
        XCTAssertEqual(rm.visualTime / rm.realClock, CompanionCosmicV2Contract.reducedMotionAmp, accuracy: 1e-6)

        let beforeSuspend = rm.realClock
        rm.suspend()
        XCTAssertEqual(rm.step(nowMs: 600_000, input: rmInput), .anchored)
        XCTAssertEqual(rm.realClock, beforeSuspend, accuracy: 1e-12)
    }

    // MARK: - 2. Orbit, Kepler & Projection Parity

    func testOrbitKeplerAndPosesMatchDesktopGoldenFixtures() throws {
        let phone = try XCTUnwrap(CompanionCosmicV2Layout.layout(width: 360, height: 220))
        let desktop = try XCTUnwrap(CompanionCosmicV2Layout.layout(width: 1160, height: 400))

        let phoneDust = CompanionCosmicV2Orbit.dust(for: phone, seed: CompanionCosmicV2Orbit.defaultSeed)
        let desktopDust = CompanionCosmicV2Orbit.dust(for: desktop, seed: CompanionCosmicV2Orbit.defaultSeed)
        XCTAssertEqual(phoneDust.count, CompanionCosmicV2Orbit.phoneMoteCount)
        XCTAssertEqual(phoneDust.count, 900)
        XCTAssertEqual(desktopDust.count, 2800)

        let phoneCrossing = phoneDust.filter(\.crossing)
        let desktopCrossing = desktopDust.filter(\.crossing)
        let phoneCrossShare = Double(phoneCrossing.count) / Double(phoneDust.count)
        XCTAssertGreaterThanOrEqual(phoneCrossShare, 0.07)
        XCTAssertLessThanOrEqual(phoneCrossShare, 0.09)
        XCTAssertEqual(desktopCrossing.count, 213)

        // Exact desktop tier L golden mote parameters (PRNG + Kepler + inclination + node)
        let dc10 = desktopCrossing[10]
        XCTAssertEqual(dc10.index, 137)
        XCTAssertEqual(dc10.family, .crossingB)
        XCTAssertEqual(dc10.a, 0.8323912053303049, accuracy: 1e-12)
        XCTAssertEqual(dc10.theta0, 1.0838019622562927, accuracy: 1e-12)
        XCTAssertEqual(dc10.kepler, 0.21138411354898984, accuracy: 1e-12)
        XCTAssertEqual(dc10.inc, 1.3360476143546376, accuracy: 1e-12)
        XCTAssertEqual(dc10.omega0, 0.38673825192458705, accuracy: 1e-12)
        XCTAssertEqual(dc10.tint, .analogous)

        // Advance clock 1s listen + 1s speak (matching desktop golden script)
        var clock = CompanionCosmicV2Clock(state: .listen, reducedMotion: false)
        let listen = makeInput(.listen, level: 0.25)
        let speak = makeInput(.speak, level: 0.85, approval: true)
        for i in 0...30 { clock.step(nowMs: Double(i) * 1000.0 / 30.0, input: listen) }
        for i in 31...60 { clock.step(nowMs: Double(i) * 1000.0 / 30.0, input: speak) }

        let poseDesktop10 = CompanionCosmicV2Orbit.motePose(dc10, layout: desktop, clock: clock, corona: clock.coronaAlpha)
        XCTAssertEqual(poseDesktop10.x, 709.8406791386699, accuracy: 1e-9)
        XCTAssertEqual(poseDesktop10.y, 257.05294967411083, accuracy: 1e-9)
        XCTAssertEqual(poseDesktop10.z, 0.5031571687483928, accuracy: 1e-9)
        XCTAssertEqual(poseDesktop10.persp, 1.0842323569443062, accuracy: 1e-9)
        XCTAssertEqual(poseDesktop10.r, 1.6435596998073898, accuracy: 1e-9)
        XCTAssertEqual(poseDesktop10.alpha, 0.7219449633383631, accuracy: 1e-9)

        // Phone stage invariants: Kepler bounds, safe z=0 floor, face caps, elliptical containment, yaw wrap
        for m in phoneDust {
            XCTAssertGreaterThanOrEqual(m.a, phone.minOrbitNdc)
            let baseK = 0.14 / pow(max(0.35, m.a), 1.5)
            XCTAssertGreaterThanOrEqual(m.kepler, baseK * 0.85 - 1e-12)
            XCTAssertLessThanOrEqual(m.kepler, baseK * 1.15 + 1e-12)
        }

        var poses = CompanionCosmicV2Orbit.allocatePoses(count: phoneDust.count)
        CompanionCosmicV2Orbit.evaluatePoses(dust: phoneDust, poses: &poses, layout: phone, clock: clock, corona: clock.coronaAlpha)
        let metrics = CompanionCosmicV2Orbit.faceMetrics(poses: poses, layout: phone)
        XCTAssertLessThanOrEqual(metrics.frontCount, CompanionCosmicV2Orbit.faceCountCap(.m))
        XCTAssertLessThanOrEqual(metrics.alphaWeightedCoverage, CompanionCosmicV2Orbit.maxFaceCoverage)
        XCTAssertLessThanOrEqual(metrics.maxFaceRadiusPx, CompanionCosmicV2Orbit.maxFaceRadiusPx + 1e-6)
        XCTAssertLessThanOrEqual(metrics.maxFaceAlpha, CompanionCosmicV2Orbit.maxFaceAlpha + 1e-6)
        if metrics.frontCount > 0 {
            XCTAssertGreaterThan(metrics.minFrontDistFrac, CompanionCosmicV2Orbit.middleThirdFrac)
        }
        for p in poses where p.alpha > 0 {
            XCTAssertLessThanOrEqual(abs(p.x - phone.cx) + p.r, phone.rx + 1e-6)
            XCTAssertLessThanOrEqual(abs(p.y - phone.cy) + p.r, phone.ry + 1e-6)
        }

        // Zero teleport across yawPhase 2pi wrap
        var wrapClock = CompanionCosmicV2Clock(state: .listen, reducedMotion: false)
        wrapClock.lastMs = 0
        wrapClock.yawPhase = CompanionCosmicV2Clock.tau - 0.002
        var prev = CompanionCosmicV2Orbit.allocatePoses(count: phoneDust.count)
        var curr = CompanionCosmicV2Orbit.allocatePoses(count: phoneDust.count)
        CompanionCosmicV2Orbit.evaluatePoses(dust: phoneDust, poses: &prev, layout: phone, clock: wrapClock, corona: 1)
        var sawWrap = false
        var maxJump = 0.0
        for f in 1...12 {
            let before = wrapClock.yawPhase
            wrapClock.step(nowMs: Double(f) * 1000.0 / 60.0, input: listen)
            if wrapClock.yawPhase < before { sawWrap = true }
            CompanionCosmicV2Orbit.evaluatePoses(dust: phoneDust, poses: &curr, layout: phone, clock: wrapClock, corona: 1)
            for i in 0..<phoneDust.count {
                maxJump = max(maxJump, hypot(curr[i].x - prev[i].x, curr[i].y - prev[i].y))
            }
            prev = curr
        }
        XCTAssertTrue(sawWrap)
        XCTAssertLessThanOrEqual(maxJump, 2.0)
    }

    // MARK: - 3. Palette Parity (Dispatcher Colour, Contrast, Hue Separation & Pixels)

    func testPaletteMatchesDesktopGoldenFixtures() {
        XCTAssertEqual(CompanionCosmicV2RGB.parseCssColor("rgb(11, 26, 36)"), CompanionCosmicV2RGB(r: 11, g: 26, b: 36))
        XCTAssertEqual(CompanionCosmicV2RGB.parseCssColor("30 30 46"), CompanionCosmicV2RGB(r: 30, g: 30, b: 46))
        XCTAssertEqual(CompanionCosmicV2RGB.parseCssColor("#0b1a24"), CompanionCosmicV2RGB(r: 11, g: 26, b: 36))
        XCTAssertNil(CompanionCosmicV2RGB.parseCssColor("rgba(0, 0, 0, 0)"))
        XCTAssertNil(CompanionCosmicV2RGB.parseCssColor("transparent"))

        let auroraNavy = CompanionCosmicV2Backdrop.from(rgb: CompanionCosmicV2RGB(r: 0x0b, g: 0x1a, b: 0x24))
        let auroraTeal = CompanionCosmicV2Backdrop.from(rgb: CompanionCosmicV2RGB(r: 0x0c, g: 0x35, b: 0x30))
        let lightLatte = CompanionCosmicV2Backdrop.from(rgb: CompanionCosmicV2RGB(r: 0xef, g: 0xf1, b: 0xf5))

        let cyanDark = CompanionCosmicV2Palette.fromColor("cyan", highContrast: false, backdrop: auroraNavy)
        XCTAssertEqual(cyanDark.primary, CompanionCosmicV2RGB(r: 67, g: 244, b: 250))
        XCTAssertEqual(cyanDark.secondary, CompanionCosmicV2RGB(r: 98, g: 122, b: 244))
        XCTAssertEqual(cyanDark.analogous, CompanionCosmicV2RGB(r: 59, g: 237, b: 148))
        XCTAssertEqual(cyanDark.flare, CompanionCosmicV2RGB(r: 208, g: 246, b: 242))
        XCTAssertEqual(cyanDark.spark, CompanionCosmicV2RGB(r: 251, g: 126, b: 202))
        XCTAssertEqual(cyanDark.discFill, CompanionCosmicV2RGB(r: 14, g: 40, b: 48))
        XCTAssertEqual(cyanDark.mode, .dark)
        XCTAssertEqual(cyanDark.composite, .lighter)
        XCTAssertGreaterThanOrEqual(CompanionCosmicV2RGB.contrastBetween(cyanDark.primary, auroraNavy.rgb), 4.6)

        let cyanHC = CompanionCosmicV2Palette.fromColor("cyan", highContrast: true, backdrop: auroraNavy)
        XCTAssertEqual(cyanHC.secondary, CompanionCosmicV2RGB(r: 133, g: 152, b: 247))
        XCTAssertEqual(cyanHC.flare, CompanionCosmicV2RGB(r: 229, g: 250, b: 248))
        XCTAssertGreaterThanOrEqual(CompanionCosmicV2RGB.contrastBetween(cyanHC.primary, auroraNavy.rgb), 7.0)

        let tealCollision = CompanionCosmicV2Palette.fromColor("#14b8a6", highContrast: false, backdrop: auroraTeal)
        XCTAssertEqual(tealCollision.primary, CompanionCosmicV2RGB(r: 80, g: 198, b: 236))
        XCTAssertGreaterThanOrEqual(CompanionCosmicV2Palette.hueDist(tealCollision.primary.hsl.h, auroraTeal.hue), 20.0)
        XCTAssertGreaterThanOrEqual(CompanionCosmicV2RGB.contrastBetween(tealCollision.primary, auroraTeal.rgb), 4.6)

        let indigoLight = CompanionCosmicV2Palette.fromColor("indigo", highContrast: false, backdrop: lightLatte)
        XCTAssertEqual(indigoLight.primary, CompanionCosmicV2RGB(r: 18, g: 22, b: 203))
        XCTAssertEqual(indigoLight.secondary, CompanionCosmicV2RGB(r: 84, g: 17, b: 127))
        XCTAssertEqual(indigoLight.flare, CompanionCosmicV2RGB(r: 8, g: 19, b: 84))
        XCTAssertEqual(indigoLight.mode, .light)
        XCTAssertEqual(indigoLight.composite, .sourceOver)

        // Pixel extraction parity
        let side = 16
        var rgba = [UInt8](repeating: 0, count: side * side * 4)
        for i in 0..<(side * side) {
            rgba[i * 4] = i % 4 == 0 ? 255 : (i % 4 == 1 ? 180 : 40)
            rgba[i * 4 + 1] = i % 4 == 0 ? 200 : (i % 4 == 1 ? 90 : 210)
            rgba[i * 4 + 2] = i % 4 == 0 ? 60 : 245
            rgba[i * 4 + 3] = 255
        }
        let fromPx = CompanionCosmicV2Palette.fromPixels(rgba, fallbackColor: "indigo", highContrast: false, backdrop: auroraNavy)
        XCTAssertEqual(fromPx.source, .picture)
        XCTAssertEqual(fromPx.primary, CompanionCosmicV2RGB(r: 70, g: 241, b: 246))
        XCTAssertEqual(fromPx.secondary, CompanionCosmicV2RGB(r: 238, g: 190, b: 68))
        XCTAssertEqual(fromPx.analogous, CompanionCosmicV2RGB(r: 94, g: 118, b: 237))
        XCTAssertEqual(fromPx.spark, CompanionCosmicV2RGB(r: 214, g: 162, b: 251))

        XCTAssertNotEqual(
            CompanionCosmicV2Palette.cacheKey(pictureKey: "k:1", fallbackColor: "indigo", highContrast: false, backdropKey: auroraNavy.key),
            CompanionCosmicV2Palette.cacheKey(pictureKey: "k:1", fallbackColor: "indigo", highContrast: false, backdropKey: lightLatte.key)
        )
    }

    // MARK: - 4. Mounted Lifecycle Pause, Initial State & Late Read Safety

    @Observable final class HostedControls {
        nonisolated deinit {}
        var bottom = false
        var phase: ScenePhase = .active
    }

    private struct HostedStageFixture: View {
        let voice: CompanionVoiceController
        let renderState: CompanionCosmicV2RenderState
        var agent: CompanionAgent? = nil
        @Bindable var controls: HostedControls

        var body: some View {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack {
                        CompanionCosmicV2View(voice: voice, agent: agent, name: "Dispatcher", renderState: renderState)
                            .frame(width: 360, height: 220)
                            .id("indicator")
                        Color.clear.frame(height: 2400)
                        Text("Bottom").id("bottom")
                    }
                }
                .onChange(of: controls.bottom) { _, bottom in
                    proxy.scrollTo(bottom ? "bottom" : "indicator", anchor: bottom ? .bottom : .top)
                }
            }
            .environment(\.scenePhase, controls.phase)
        }
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Condition not met within timeout")
    }

    @MainActor
    private func makeVoiceController(peer: CompanionMockVoicePeer) -> CompanionVoiceController {
        CompanionVoiceController(
            broker: CompanionMockVoiceBroker(),
            makePeer: { peer },
            audio: CompanionMockVoiceAudio(),
            pathMonitor: CompanionMockVoicePath(),
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion)
        )
    }

    @MainActor
    private func mountInWindow<V: View>(_ view: V) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        window.rootViewController?.view.layoutIfNeeded()
        return window
    }

    @MainActor
    func testMountedScrollOffscreenAndBackgroundPauseAndResumeWithoutCatchup() async throws {
        let peer = CompanionMockVoicePeer()
        let controls = HostedControls()
        let voice = makeVoiceController(peer: peer)
        await voice.start(hostID: "fixture", hostName: "Fixture", targetName: "Dispatcher")
        defer { voice.shutdown() }

        let renderState = CompanionCosmicV2RenderState(input: makeInput(.listen))
        let window = try mountInWindow(HostedStageFixture(voice: voice, renderState: renderState, controls: controls))
        defer { window.isHidden = true; window.rootViewController = nil }

        try await waitUntil { renderState.running && renderState.clock.realClock > 0 && peer.levelReads > 0 }

        // Scroll off-screen: stays mounted, stops running, suspends clock, stops level polling.
        controls.bottom = true
        try await waitUntil { !renderState.running }
        XCTAssertTrue(renderState.mounted)
        XCTAssertNil(renderState.clock.lastMs)
        let offscreenClock = renderState.clock.realClock
        let offscreenPolls = peer.levelReads
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(renderState.clock.realClock, offscreenClock)
        XCTAssertEqual(peer.levelReads, offscreenPolls)

        // Scroll back on-screen: resumes with zero catch-up.
        controls.bottom = false
        try await waitUntil { renderState.running && renderState.clock.lastMs != nil }
        XCTAssertLessThan(renderState.clock.realClock - offscreenClock, 0.14)
        try await waitUntil { peer.levelReads > offscreenPolls }

        // App backgrounded: pauses and suspends cleanly.
        controls.phase = .background
        try await waitUntil { !renderState.running }
        XCTAssertNil(renderState.clock.lastMs)
        let bgClock = renderState.clock.realClock
        let bgPolls = peer.levelReads
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(renderState.clock.realClock, bgClock)
        XCTAssertEqual(peer.levelReads, bgPolls)

        // App foregrounded: resumes with zero catch-up.
        controls.phase = .active
        try await waitUntil { renderState.running && renderState.clock.lastMs != nil }
        XCTAssertLessThan(renderState.clock.realClock - bgClock, 0.14)
    }

    private actor IconRequests {
        var count = 0
        func fetch() -> CompanionIconStore.Response { count += 1; return .init(status: 404, contentType: "", data: Data()) }
    }

    @MainActor
    func testMountedStagePictureCacheMissNeverCallsRemoteFetcher() async throws {
        let host = "voice-stage-fixture-\(UUID())", requests = IconRequests()
        await CompanionIconStore.shared.setFetcher(for: host) { _, _ in await requests.fetch() }
        let icon = CompanionIconReference(host: host, kind: .agent, id: "dispatcher", version: "v1")
        var agent = CompanionAgent(id: .init(hostID: host, projectID: "p", agentID: "dispatcher"), name: "Dispatcher", subtitle: "", status: .idle)
        agent.icon = icon
        let voice = makeVoiceController(peer: CompanionMockVoicePeer())
        let renderState = CompanionCosmicV2RenderState(input: makeInput(.listen))
        let window = try mountInWindow(HostedStageFixture(voice: voice, renderState: renderState, agent: agent, controls: HostedControls()))
        defer { window.isHidden = true; window.rootViewController = nil; voice.shutdown() }
        // `paletteGeneration` advances when the stage starts its picture read.
        try await waitUntil { renderState.mounted && renderState.paletteKey != nil && renderState.paletteGeneration > 0 }
        try await Task.sleep(for: .milliseconds(350))
        let stageRequests = await requests.count
        XCTAssertEqual(stageRequests, 0, "The stage reads the picture from the local cache only")
        XCTAssertNil(renderState.avatarImage)
        _ = await CompanionIconStore.shared.image(for: icon, points: 48)
        let positiveControl = await requests.count
        XCTAssertEqual(positiveControl, 1, "The fetcher must be live for the zero-request assertion to be meaningful")
        await CompanionIconStore.shared.remove(host: host)
    }

    @MainActor
    private final class PendingVoiceBroker: CompanionVoiceBroker {
        nonisolated deinit {}
        var pending: CheckedContinuation<CompanionVoiceSession, Error>?
        func start(hostID: String, _ request: CompanionVoiceStartRequest) async throws -> CompanionVoiceSession {
            try await withCheckedThrowingContinuation { cont in self.pending = cont }
        }
        func reoffer(hostID: String, sessionID: String, offerSDP: String) async throws -> String { "" }
        func hangUp(hostID: String, sessionID: String) async {}
        func heartbeat(hostID: String, sessionID: String, seq: Int, playbackDrained: Bool) async {}
        func cancel() { pending?.resume(throwing: CancellationError()); pending = nil }
    }

    /// The agent's picture can change mid-call while the old one is still being read.
    @MainActor
    func testSlowReadOfTheOldPictureNeverReplacesTheNewOneWhileMounted() throws {
        let old = CompanionIconReference(host: "h", kind: .agent, id: "a", version: "1")
        let new = CompanionIconReference(host: "h", kind: .agent, id: "a", version: "2")
        let oldKey = "h/agent/a@1", newKey = "h/agent/a@2"
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let oldImage = try XCTUnwrap(context.makeImage()), newImage = try XCTUnwrap(context.makeImage())
        let sample = [UInt8](repeating: 255, count: 48 * 48 * 4)
        let state = CompanionCosmicV2RenderState(input: makeInput(.listen))
        state.setActivity(mounted: true, inViewport: true, sceneActive: true)
        state.input.picture = CompanionVoiceIndicatorPicture(cacheKey: oldKey)
        let oldRead = try XCTUnwrap(state.beginPaletteRead(pictureKey: oldKey))

        // The picture has changed but its read has not begun: the identity alone rejects the old result.
        state.input.picture = CompanionVoiceIndicatorPicture(cacheKey: newKey)
        state.completePaletteRead(oldRead, icon: old, avatarImage: oldImage, sample: sample)
        XCTAssertNil(state.loadedIcon)
        XCTAssertNil(state.avatarImage)

        let newRead = try XCTUnwrap(state.beginPaletteRead(pictureKey: newKey))
        state.completePaletteRead(newRead, icon: new, avatarImage: newImage, sample: sample)
        let paletteKey = try XCTUnwrap(state.paletteKey)
        XCTAssertEqual(state.loadedIcon, new)

        state.completePaletteRead(oldRead, icon: old, avatarImage: oldImage, sample: sample)
        XCTAssertEqual(state.loadedIcon, new)
        XCTAssertTrue(state.avatarImage === newImage)
        XCTAssertEqual(state.paletteKey, paletteKey)

        // Changed back before the first read lands: same identity again, so only the generation rejects it.
        state.input.picture = CompanionVoiceIndicatorPicture(cacheKey: oldKey)
        state.completePaletteRead(oldRead, icon: old, avatarImage: oldImage, sample: sample)
        XCTAssertEqual(state.loadedIcon, new)
    }

    @MainActor
    func testConnectingPhaseDerivesThinkAndLateUnmountedReadIsIgnored() async throws {
        // Mounted view appearing during .connecting must derive .think immediately (never stuck at .idle).
        let broker = PendingVoiceBroker()
        let peer = CompanionMockVoicePeer()
        let voice = CompanionVoiceController(
            broker: broker,
            makePeer: { peer },
            audio: CompanionMockVoiceAudio(),
            pathMonitor: CompanionMockVoicePath(),
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion)
        )
        let startTask = Task { await voice.start(hostID: "fixture", hostName: "Fixture", targetName: "Navi") }
        defer { broker.cancel(); startTask.cancel(); voice.shutdown() }
        try await waitUntil { voice.phase == .connecting }

        XCTAssertEqual(CompanionCosmicV2View.derivedState(for: voice), .think)
        let connectingState = CompanionCosmicV2RenderState(input: makeInput(.idle))
        let window = try mountInWindow(
            CompanionCosmicV2View(voice: voice, agent: nil, name: "Navi", renderState: connectingState)
                .frame(width: 360, height: 220)
        )
        defer { window.isHidden = true; window.rootViewController = nil }
        try await waitUntil { connectingState.mounted && connectingState.input.state == .think }
        XCTAssertEqual(connectingState.input.state, .think)
        // Spec v1.0.0 (#1044): connecting renders the idle swirl + arrival streams (not think's Saturn bands),
        // which then spirals into the rings on listen. The announced state stays "thinking".
        XCTAssertTrue(connectingState.connecting)
        XCTAssertEqual(connectingState.clock.weights.idle, 1.0, accuracy: 1e-6)
        XCTAssertEqual(connectingState.clock.connectingWeight, 1.0, accuracy: 1e-6)
        XCTAssertEqual(
            CompanionVoiceIndicatorAnnouncer.label(.init(state: connectingState.input.state, muted: false, attention: false), name: "Navi"),
            "Navi is thinking"
        )

        // .reconnecting also maps to .think.
        var adapter = CompanionVoiceIndicatorAdapter()
        XCTAssertEqual(
            adapter.state(phase: .reconnecting, isStandby: false, isInterrupted: false, remoteLevel: 0, voiceLineInProgress: false, now: 0),
            .think
        )

        // Late avatar/palette completion after unmount must not resurrect state.
        let icon = CompanionIconReference(host: "h", kind: .agent, id: "a", version: "1")
        let rs = CompanionCosmicV2RenderState(input: makeInput(.listen))
        rs.setActivity(mounted: true, inViewport: true, sceneActive: true)
        rs.input.picture = CompanionVoiceIndicatorPicture(cacheKey: "h/agent/a@1")
        let read = try XCTUnwrap(rs.beginPaletteRead(pictureKey: "h/agent/a@1"))
        rs.setActivity(mounted: false, inViewport: false, sceneActive: true)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let cg = try XCTUnwrap(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let fakeImg = try XCTUnwrap(cg.makeImage())
        rs.completePaletteRead(read, icon: icon, avatarImage: fakeImg, sample: [UInt8](repeating: 255, count: 48 * 48 * 4))
        XCTAssertNil(rs.avatarImage)
        XCTAssertNil(rs.loadedIcon)
        XCTAssertNil(rs.sprites)
        XCTAssertNil(rs.paletteKey)

        // Cached avatar disc reuses the same bitmap across frames without rebuilding.
        rs.setActivity(mounted: true, inViewport: true, sceneActive: true)
        let layout = try XCTUnwrap(CompanionCosmicV2Layout.layout(width: 393, height: 220))
        let pal = CompanionCosmicV2Palette.fromColor("cyan", highContrast: false, backdrop: .default)
        let disc1 = try XCTUnwrap(rs.avatarDisc(for: layout, palette: pal, initials: "NV"))
        let disc2 = try XCTUnwrap(rs.avatarDisc(for: layout, palette: pal, initials: "NV"))
        XCTAssertTrue(disc1.cgImage === disc2.cgImage)
        let disc3 = try XCTUnwrap(rs.avatarDisc(for: layout, palette: pal, initials: "AB"))
        XCTAssertFalse(disc1.cgImage === disc3.cgImage)
    }

    // MARK: - 5. Render Verification, Frame Budget Perf & Optional Side-by-Side Captures

    @MainActor
    func testRenderContainmentPerfAndOptionalCaptures() throws {
        let auroraNavy = CompanionCosmicV2Backdrop.from(rgb: CompanionCosmicV2RGB(r: 0x0b, g: 0x1a, b: 0x24))
        let pal = CompanionCosmicV2Palette.fromColor("cyan", highContrast: false, backdrop: auroraNavy)
        let sprites = try XCTUnwrap(CompanionCosmicV2Sprites(palette: pal))
        let phoneScene = try XCTUnwrap(CompanionCosmicV2Scene(width: 393, height: 220))
        let desktopScene = try XCTUnwrap(CompanionCosmicV2Scene(width: 1160, height: 400))

        var clock = CompanionCosmicV2Clock(state: .speak, reducedMotion: false)
        let speak = makeInput(.speak, level: 0.9)
        for i in 0...60 { clock.step(nowMs: Double(i) * 1000.0 / 30.0, input: speak) }
        phoneScene.evaluate(clock: clock)

        // Verify transparent background (no black void, corners alpha == 0)
        let transparentImg = try XCTUnwrap(CompanionCosmicV2Renderer.renderImage(
            width: 393, height: 220, scale: 1.0, backdrop: auroraNavy, fillBackdrop: false,
            scene: phoneScene, clock: clock, sprites: sprites, initials: "NV"
        ))
        XCTAssertEqual(pixelAlpha(transparentImg, x: 0, y: 0), 0, "Cosmic V2 must draw transparently with zero black void")

        let phoneRS = CompanionCosmicV2RenderState(input: speak, backdrop: auroraNavy)
        let phoneDisc = phoneRS.avatarDisc(for: phoneScene.layout, palette: pal, initials: "NV")
        let desktopDisc = phoneRS.avatarDisc(for: desktopScene.layout, palette: pal, initials: "NV")

        let phoneCG = measureDrawMs(scene: phoneScene, sprites: sprites, disc: phoneDisc, input: speak, frames: 45, useSwiftUICanvas: false)
        let phoneCanvas = measureDrawMs(scene: phoneScene, sprites: sprites, disc: phoneDisc, input: speak, frames: 45, useSwiftUICanvas: true)
        let desktopCanvas = measureDrawMs(scene: desktopScene, sprites: sprites, disc: desktopDisc, input: speak, frames: 30, useSwiftUICanvas: true)

        let perfSummary = [
            "phone_\(phoneScene.dust.count)_cg median=\(String(format: "%.2f", phoneCG.median))ms p95=\(String(format: "%.2f", phoneCG.p95))ms evalMedian=\(String(format: "%.2f", phoneCG.evalMedian))ms",
            "phone_\(phoneScene.dust.count)_canvas median=\(String(format: "%.2f", phoneCanvas.median))ms p95=\(String(format: "%.2f", phoneCanvas.p95))ms",
            "desktop_2800_canvas median=\(String(format: "%.2f", desktopCanvas.median))ms p95=\(String(format: "%.2f", desktopCanvas.p95))ms"
        ].joined(separator: "\n")
        print("COSMIC_V2_PERF\n\(perfSummary)")

        if let outDir = ProcessInfo.processInfo.environment["GO_1044_CAPTURE_DIR"], !outDir.isEmpty {
            let dirURL = URL(fileURLWithPath: outDir)
            try generateCaptures(to: dirURL)
            try perfSummary.write(to: dirURL.appendingPathComponent("perf.txt"), atomically: true, encoding: .utf8)
        }
    }

    // MARK: - Helpers

    private func pixelAlpha(_ image: CGImage, x: Int, y: Int) -> UInt8 {
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return 255
        }
        ctx.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return pixel[3]
    }

    @MainActor
    private func measureDrawMs(
        scene: CompanionCosmicV2Scene,
        sprites: CompanionCosmicV2Sprites,
        disc: CompanionCosmicV2AvatarDisc?,
        input: CompanionVoiceIndicatorInput,
        frames: Int,
        useSwiftUICanvas: Bool
    ) -> (median: Double, p95: Double, evalMedian: Double) {
        var clock = CompanionCosmicV2Clock(state: input.state, reducedMotion: input.reducedMotion)
        var drawSamples: [Double] = []
        var evalSamples: [Double] = []
        let w = scene.layout.width
        let h = scene.layout.height
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let cg = CGContext(data: nil, width: Int(w * 2), height: Int(h * 2), bitsPerComponent: 8, bytesPerRow: 0,
                           space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        cg.translateBy(x: 0, y: CGFloat(h * 2))
        cg.scaleBy(x: 2, y: -2)

        for i in 0..<frames {
            clock.step(nowMs: Double(i) * 1000.0 / 30.0, input: input)
            let t0 = CFAbsoluteTimeGetCurrent()
            scene.evaluate(clock: clock)
            let t1 = CFAbsoluteTimeGetCurrent()
            if useSwiftUICanvas {
                let c = clock
                let canvas = Canvas(rendersAsynchronously: false) { ctx, _ in
                    CompanionCosmicV2Renderer.draw(in: &ctx, scene: scene, clock: c, sprites: sprites, avatarDisc: disc, initials: "NV")
                }
                .frame(width: w, height: h)
                let renderer = ImageRenderer(content: canvas)
                renderer.scale = 2.0
                _ = renderer.cgImage
            } else {
                cg.clear(CGRect(x: 0, y: 0, width: w, height: h))
                CompanionCosmicV2Renderer.drawCG(in: cg, scene: scene, clock: clock, sprites: sprites, avatarImage: nil, initials: "NV")
            }
            let t2 = CFAbsoluteTimeGetCurrent()
            if i >= 3 {
                evalSamples.append((t1 - t0) * 1000.0)
                drawSamples.append((t2 - t0) * 1000.0)
            }
        }
        drawSamples.sort()
        evalSamples.sort()
        let med = drawSamples[drawSamples.count / 2]
        let p95 = drawSamples[min(drawSamples.count - 1, Int(Double(drawSamples.count) * 0.95))]
        let evalMed = evalSamples[evalSamples.count / 2]
        return (med, p95, evalMed)
    }

    @MainActor
    private func generateCaptures(to dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let auroraNavy = CompanionCosmicV2Backdrop.from(rgb: CompanionCosmicV2RGB(r: 0x0b, g: 0x1a, b: 0x24))
        let elevatedDark = CompanionCosmicV2Backdrop.from(rgb: CompanionCosmicV2RGB(r: 0x1c, g: 0x1c, b: 0x1e))
        let auroraTeal = CompanionCosmicV2Backdrop.from(rgb: CompanionCosmicV2RGB(r: 0x0c, g: 0x35, b: 0x30))
        let lightLatte = CompanionCosmicV2Backdrop.from(rgb: CompanionCosmicV2RGB(r: 0xef, g: 0xf1, b: 0xf5))

        struct Shot {
            let name: String
            let width: Double
            let height: Double
            let state: CompanionVoiceIndicatorState
            let level: Double
            let muted: Bool
            let approval: Bool
            let reducedMotion: Bool
            let backdrop: CompanionCosmicV2Backdrop
            let color: String
            let seconds: Double
        }

        let shots: [Shot] = [
            Shot(name: "ios-idle", width: 393, height: 220, state: .idle, level: 0.0, muted: false, approval: false, reducedMotion: false, backdrop: auroraNavy, color: "cyan", seconds: 2.0),
            Shot(name: "ios-thinking", width: 393, height: 220, state: .think, level: 0.0, muted: false, approval: false, reducedMotion: false, backdrop: auroraNavy, color: "cyan", seconds: 2.5),
            Shot(name: "ios-listening", width: 393, height: 220, state: .listen, level: 0.25, muted: false, approval: false, reducedMotion: false, backdrop: auroraNavy, color: "cyan", seconds: 2.5),
            Shot(name: "ios-speaking", width: 393, height: 220, state: .speak, level: 0.9, muted: false, approval: false, reducedMotion: false, backdrop: auroraNavy, color: "cyan", seconds: 3.0),
            Shot(name: "ios-attention", width: 393, height: 220, state: .listen, level: 0.2, muted: false, approval: true, reducedMotion: false, backdrop: auroraNavy, color: "cyan", seconds: 2.5),
            Shot(name: "ios-muted", width: 393, height: 220, state: .listen, level: 0.5, muted: true, approval: false, reducedMotion: false, backdrop: auroraNavy, color: "cyan", seconds: 2.5),
            Shot(name: "ios-reduced-motion", width: 393, height: 220, state: .speak, level: 0.9, muted: false, approval: false, reducedMotion: true, backdrop: auroraNavy, color: "cyan", seconds: 3.0),
            Shot(name: "ios-elevated-dark-sheet", width: 393, height: 220, state: .speak, level: 0.85, muted: true, approval: false, reducedMotion: false, backdrop: elevatedDark, color: "cyan", seconds: 3.0),
            Shot(name: "ios-light-backdrop", width: 393, height: 220, state: .speak, level: 0.85, muted: false, approval: false, reducedMotion: false, backdrop: lightLatte, color: "cyan", seconds: 3.0),
            Shot(name: "ios-aurora-teal", width: 393, height: 220, state: .speak, level: 0.85, muted: false, approval: false, reducedMotion: false, backdrop: auroraTeal, color: "cyan", seconds: 3.0),
            Shot(name: "ios-landscape-speaking", width: 680, height: 148, state: .speak, level: 0.9, muted: false, approval: false, reducedMotion: false, backdrop: auroraNavy, color: "cyan", seconds: 3.0),
            Shot(name: "ios-desktop-scale-speaking", width: 1160, height: 400, state: .speak, level: 0.9, muted: false, approval: false, reducedMotion: false, backdrop: auroraNavy, color: "cyan", seconds: 3.0),
            Shot(name: "ios-desktop-scale-reduced", width: 1160, height: 400, state: .speak, level: 0.9, muted: false, approval: false, reducedMotion: true, backdrop: auroraNavy, color: "cyan", seconds: 3.0)
        ]

        for shot in shots {
            let scene = try XCTUnwrap(CompanionCosmicV2Scene(width: shot.width, height: shot.height))
            let pal = CompanionCosmicV2Palette.fromColor(shot.color, highContrast: false, backdrop: shot.backdrop)
            let sprites = try XCTUnwrap(CompanionCosmicV2Sprites(palette: pal))
            var clock = CompanionCosmicV2Clock(state: shot.state, reducedMotion: shot.reducedMotion)
            let inp = makeInput(shot.state, level: shot.level, muted: shot.muted, reducedMotion: shot.reducedMotion, approval: shot.approval, fallback: shot.color)
            let steps = Int(shot.seconds * 30.0)
            for i in 0...steps {
                clock.step(nowMs: Double(i) * 1000.0 / 30.0, input: inp)
            }
            scene.evaluate(clock: clock)

            let rs = CompanionCosmicV2RenderState(input: inp, backdrop: shot.backdrop)
            let disc = rs.avatarDisc(for: scene.layout, palette: pal, initials: "NV")
            let bg = Color(.sRGB, red: shot.backdrop.rgb.red, green: shot.backdrop.rgb.green, blue: shot.backdrop.rgb.blue, opacity: 1.0)
            let c = clock
            let layout = scene.layout
            let view = ZStack(alignment: .topLeading) {
                bg
                Canvas(rendersAsynchronously: false) { ctx, _ in
                    CompanionCosmicV2Renderer.draw(in: &ctx, scene: scene, clock: c, sprites: sprites, avatarDisc: disc, initials: "NV")
                }
                if shot.muted {
                    let center = layout.mutedBadgeCenter
                    let diameter = CGFloat(layout.mutedBadgeSize)
                    CompanionCosmicV2MutedBadge(diameter: diameter, dark: shot.backdrop.mode == .dark)
                        .position(x: CGFloat(center.x), y: CGFloat(center.y))
                }
            }
            .frame(width: shot.width, height: shot.height)

            let renderer = ImageRenderer(content: view)
            renderer.scale = 2.0
            let cgImage = try XCTUnwrap(renderer.cgImage)
            try writePNG(cgImage, to: dir.appendingPathComponent("\(shot.name).png"))
        }
    }

    private func writePNG(_ image: CGImage, to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            XCTFail("Failed to create PNG destination at \(url.path)")
            return
        }
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest), "Failed to finalize PNG at \(url.path)")
    }
}
