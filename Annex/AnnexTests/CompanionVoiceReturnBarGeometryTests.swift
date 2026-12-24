import XCTest
import SwiftUI
import UIKit
@testable import ClubhouseGo

/// Mounted geometry for the minimized-call capsule (#1041). The real root, navigation stacks,
/// Dispatcher presentation, composer and pinned approval tray are hosted; no app window is driven.
/// Frames are each view's unclipped window frame, so content drawn past a clipped or scrolled
/// footer still counts as an overlap.
@MainActor final class CompanionVoiceReturnBarGeometryTests: XCTestCase {
    enum Chat: String { case dispatcher, pushed }
    struct Configuration: CustomStringConvertible {
        let chat: Chat
        let landscape: Bool
        let size: DynamicTypeSize
        var forcesStacked = false
        var description: String {
            let text = size == .large ? "default text" : size == .accessibility3 ? "AX XL" : size == .accessibility5 ? "AX XXXL" : "\(size)"
            return "\(chat.rawValue) \(landscape ? "landscape" : "portrait") \(text)\(forcesStacked ? " c5686b68-stacked" : "")"
        }
    }
    struct Measurement {
        let configuration: Configuration
        let window: CGRect
        let pill: CGRect
        let returnTarget: CGRect
        let endTarget: CGRect
        let controls: [(String, CGRect)]
        var overlaps: [String] { controls.filter { $0.1.intersects(pill) }.map { "\($0.0)=\($0.1)" } }
        var summary: String {
            "\(configuration) window=\(window.size) pill=\(pill) return=\(returnTarget.size) end=\(endTarget.size) "
                + controls.map { "\($0.0)=\($0.1)" }.joined(separator: " ")
        }
    }

    final class Frames {
        nonisolated deinit {}
        var values: [String: CGRect] = [:]
        var seen: Set<String> = []
    }
    @Observable final class Flags {
        nonisolated deinit {}
        var minimized = true
        var target: CompanionTarget?
        var size: DynamicTypeSize = .large
        var forcesStacked = false
    }
    private struct RootFixture: View {
        let voice: CompanionVoiceController
        let store: CompanionStore
        let preferences: CompanionPreferences
        let frames: Frames
        @Bindable var flags: Flags
        @State private var availability = CompanionVoiceMockScenario.makeAvailability()
        var body: some View {
            CompanionRootView(store: store, preferences: preferences, onPair: {}, onSettings: {})
                .modifier(CompanionVoiceHost(voice: voice, store: store, enabled: true,
                                             target: $flags.target, minimized: $flags.minimized,
                                             availability: availability))
                .environment(\.companionLayoutProbe, CompanionLayoutProbe { frames.values[$0] = $1; frames.seen.insert($0) })
                .environment(\.companionVoiceReturnForcesStackedPlacement, flags.forcesStacked)
                .dynamicTypeSize(flags.size)
        }
    }

    private struct DispatcherFixture: View {
        let voice: CompanionVoiceController
        let store: CompanionStore
        let agent: CompanionAgent
        let frames: Frames
        @Bindable var flags: Flags
        @State private var availability = CompanionVoiceMockScenario.makeAvailability()
        var body: some View {
            NavigationStack {
                CompanionConversationView(store: store, agent: agent, isVisible: true, hasExternalLeadingControls: true)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("Close Dispatcher", systemImage: "xmark") {}.labelStyle(.iconOnly).frame(width: 44, height: 44)
                        }
                    }
            }
            .modifier(CompanionVoiceHost(voice: voice, store: store, enabled: true,
                                         target: $flags.target, minimized: $flags.minimized,
                                             availability: availability))
            .environment(\.companionLayoutProbe, CompanionLayoutProbe { frames.values[$0] = $1; frames.seen.insert($0) })
            .environment(\.companionVoiceReturnForcesStackedPlacement, flags.forcesStacked)
            .dynamicTypeSize(flags.size)
        }
    }

    private func descendants<T: UIView>(_ view: UIView, _ type: T.Type) -> [T] {
        (view as? T).map { [$0] } ?? view.subviews.flatMap { descendants($0, type) }
    }
    private func shown(_ view: UIView) -> Bool {
        var current: UIView? = view
        while let each = current {
            if each.isHidden || each.alpha < 0.05 { return false }
            current = each.superview
        }
        return view.window != nil
    }
    private func approvals(_ prefix: String) -> [CompanionTimelineItem] {
        (1...2).map { index in
            .approval(.init(id: "\(prefix)-\(index)", toolName: "Bash", summary: "Run xcodebuild for the \(prefix) check \(index)",
                            title: "Run xcodebuild \(index)",
                            options: [.init(id: "allow-\(index)", label: "Allow once", kind: .allowOnce),
                                      .init(id: "deny-\(index)", label: "Deny", kind: .rejectOnce)]))
        }
    }
    private func rotate(_ scene: UIWindowScene, landscape: Bool) async -> Bool {
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: landscape ? .landscapeRight : .portrait))
        return await CompanionMediaRouteHarness.waitUntil {
            let bounds = scene.coordinateSpace.bounds
            return landscape ? bounds.width > bounds.height : bounds.height > bounds.width
        }
    }
    /// Waits until every probed frame stops changing for a short window, so animations have settled.
    private func settle(_ frames: Frames, requiring ids: [String]) async -> Bool {
        var last: [String: CGRect] = [:]
        var stableSince = ContinuousClock.now
        return await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(15)) {
            guard ids.allSatisfy({ frames.values[$0].map { !$0.isEmpty } ?? false }) else { return false }
            if frames.values != last { last = frames.values; stableSince = .now; return false }
            return ContinuousClock.now - stableSince > .milliseconds(600)
        }
    }

    func measure(_ configuration: Configuration) async throws -> Measurement {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let flags = Flags(), frames = Frames()
        // Lay out at the other text size first: switching size afterwards makes every mounted view
        // report a fresh frame, so nothing from the navigation transition is measured.
        flags.size = configuration.size == .large ? .accessibility3 : .large
        flags.forcesStacked = configuration.forcesStacked
        let voice = CompanionVoiceController(broker: CompanionMockVoiceBroker(), makePeer: { CompanionMockVoicePeer() },
                                             audio: CompanionMockVoiceAudio(), pathMonitor: CompanionMockVoicePath(),
                                             disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion))
        await voice.start(hostID: "preview-studio", hostName: "Studio", targetName: "Navi")
        let store = CompanionStore(service: CompanionPreviewService(showsDispatcher: true))
        store.start()
        let suite = "return-bar-geometry-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let preferences = CompanionPreferences(defaults: defaults)
        let target = configuration.chat == .dispatcher ? CompanionPreviewService.dispatcherTarget : CompanionPreviewService.target
        let started = await CompanionMediaRouteHarness.waitUntil { store.hosts.contains { $0.id == target.hostID } }
        XCTAssertTrue(started, "\(configuration): preview hosts")
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now, dispatcher: true)))
        var navigation: Binding<CompanionNavigation>?
        let previousProbe = CompanionHomeBuildProbe.navigation
        CompanionHomeBuildProbe.navigation = { navigation = $0 }
        let rotated = await rotate(scene, landscape: configuration.landscape)
        XCTAssertTrue(rotated, "\(configuration): scene orientation")
        let fixture: AnyView
        if configuration.chat == .dispatcher {
            // The presented Dispatcher's own conversation (Close, mic, approvals, bottom bar, no tab bar).
            // Its overlay presentation does not lay out in a hosted test window, and Home strips
            // Dispatcher routes, so the same view is hosted in its own navigation stack.
            let agent = try XCTUnwrap(store.agent(for: target))
            fixture = AnyView(DispatcherFixture(voice: voice, store: store, agent: agent, frames: frames, flags: flags))
        } else {
            fixture = AnyView(RootFixture(voice: voice, store: store, preferences: preferences, frames: frames, flags: flags))
        }
        let (window, _, close) = try CompanionMediaRouteHarness.host(fixture, size: scene.coordinateSpace.bounds.size)
        defer {
            CompanionHomeBuildProbe.navigation = previousProbe
            close(); voice.shutdown(); store.shutdown(); defaults.removePersistentDomain(forName: suite)
        }
        if configuration.chat == .pushed {
            let ready = await CompanionMediaRouteHarness.waitUntil { navigation != nil }
            XCTAssertTrue(ready, "\(configuration): root navigation")
            var state = try XCTUnwrap(navigation).wrappedValue
            state.open(target, hosts: store.hosts)
            navigation?.wrappedValue = state
        }
        let scope = target.agentID
        let opened = await CompanionMediaRouteHarness.waitUntil { frames.values["\(scope)/companion-composer-region"] != nil }
        XCTAssertTrue(opened, "\(configuration): chat composer mounted, seen \(frames.seen.sorted())")
        await store.load(target)
        store.apply(.timeline(target, items: approvals(scope), sequence: 1_000_000, reset: false, sessionID: "return-bar-geometry"))
        let pending = await CompanionMediaRouteHarness.waitUntil { frames.values["\(scope)/companion-pinned-decision"] != nil }
        XCTAssertTrue(pending, "\(configuration): pending approvals pinned above the composer")
        try await Task.sleep(for: .milliseconds(800))
        frames.values = [:]
        flags.size = configuration.size
        let ids = ["voice-return-pill", "voice-return", "voice-return-end", "companion-composer-region", "companion-pinned-decision"].map { "\(scope)/\($0)" }
        let settled = await settle(frames, requiring: ids)
        XCTAssertTrue(settled, "\(configuration): frames settled, have \(frames.values.keys.sorted())")
        window.layoutIfNeeded()

        var controls: [(String, CGRect)] = []
        for id in ["companion-composer-region", "companion-pinned-decision", "voice-mic"] {
            if let frame = frames.values["\(scope)/\(id)"] { controls.append((id, frame)) }
        }
        if configuration.chat == .dispatcher {
            XCTAssertNotNil(frames.values["\(scope)/voice-mic"], "\(configuration): Dispatcher composer shows the mic")
        }
        for bar in descendants(window, UINavigationBar.self) where shown(bar) {
            controls.append(("navigation bar", bar.convert(bar.bounds, to: window)))
            for button in descendants(bar, UIControl.self) where shown(button) {
                controls.append(("navigation control \(type(of: button))", button.convert(button.bounds, to: window)))
            }
        }
        XCTAssertTrue(controls.contains { $0.0 == "navigation bar" }, "\(configuration): navigation bar measured")
        for bar in descendants(window, UITabBar.self) where shown(bar) {
            controls.append(("tab bar", bar.convert(bar.bounds, to: window)))
        }
        return Measurement(configuration: configuration, window: window.bounds,
                           pill: try XCTUnwrap(frames.values["\(scope)/voice-return-pill"]),
                           returnTarget: try XCTUnwrap(frames.values["\(scope)/voice-return"]),
                           endTarget: try XCTUnwrap(frames.values["\(scope)/voice-return-end"]),
                           controls: controls)
    }

    private func assertClear(_ measurement: Measurement) {
        let configuration = measurement.configuration
        XCTAssertTrue(measurement.overlaps.isEmpty, "\(configuration): pill \(measurement.pill) covers \(measurement.overlaps)")
        XCTAssertTrue(measurement.window.contains(measurement.pill), "\(configuration): pill stays on screen")
        for (name, target) in [("Return", measurement.returnTarget), ("End", measurement.endTarget)] {
            XCTAssertGreaterThanOrEqual(target.width, 44, "\(configuration): \(name) width")
            XCTAssertGreaterThanOrEqual(target.height, 44, "\(configuration): \(name) height")
            XCTAssertTrue(measurement.pill.insetBy(dx: -0.5, dy: -0.5).contains(target), "\(configuration): \(name) inside the capsule")
        }
        if let composer = measurement.controls.first(where: { $0.0 == "companion-composer-region" })?.1 {
            let below = measurement.pill.minY >= composer.maxY - 0.5
            let beside = measurement.pill.minX >= composer.maxX - 0.5
            XCTAssertTrue(below || beside, "\(configuration): pill is below or trailing the composer, pill=\(measurement.pill) composer=\(composer)")
            if configuration.landscape { XCTAssertTrue(beside, "\(configuration): true landscape keeps the capsule beside the composer") }
        }
        print("RETURN_BAR_GEOMETRY \(measurement.summary)")
        CompanionMediaRouteHarness.attach(measurement.summary, name: "Return capsule geometry \(configuration)", to: self)
    }

    private func run(_ chat: Chat, landscape: Bool, _ size: DynamicTypeSize) async throws {
        if landscape {
            try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone,
                              "Compact-height landscape geometry requires iPhone; iPad landscape keeps regular vertical size class and ignores scene orientation requests")
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        defer { scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) }
        assertClear(try await measure(.init(chat: chat, landscape: landscape, size: size)))
    }

    func testDispatcherPortraitDefault() async throws { try await run(.dispatcher, landscape: false, .large) }
    func testDispatcherPortraitAccessibilityXL() async throws { try await run(.dispatcher, landscape: false, .accessibility3) }
    func testDispatcherLandscapeDefault() async throws { try await run(.dispatcher, landscape: true, .large) }
    func testDispatcherLandscapeAccessibilityXL() async throws { try await run(.dispatcher, landscape: true, .accessibility3) }
    func testPushedPortraitDefault() async throws { try await run(.pushed, landscape: false, .large) }
    func testPushedPortraitAccessibilityXL() async throws { try await run(.pushed, landscape: false, .accessibility3) }
    func testPushedLandscapeDefault() async throws { try await run(.pushed, landscape: true, .large) }
    func testPushedLandscapeAccessibilityXL() async throws { try await run(.pushed, landscape: true, .accessibility3) }
    func testPushedPortraitLargestText() async throws { try await run(.pushed, landscape: false, .accessibility5) }
    func testPushedLandscapeLargestText() async throws { try await run(.pushed, landscape: true, .accessibility5) }

    /// Negative control: c5686b68's placement (capsule always stacked below the footer) in the reported
    /// configuration must overlap the composer, proving these frames catch the #1041 defect.
    func testNegativeControlStackedPlacementOverlapsComposerInLandscapeAccessibilityXL() async throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone,
                          "Compact-height landscape negative control requires iPhone; iPad landscape keeps regular vertical size class and ignores scene orientation requests")
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        defer { scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) }
        let measurement = try await measure(.init(chat: .pushed, landscape: true, size: .accessibility3, forcesStacked: true))
        let composer = try XCTUnwrap(measurement.controls.first { $0.0 == "companion-composer-region" }?.1)
        print("RETURN_BAR_GEOMETRY \(measurement.summary)")
        CompanionMediaRouteHarness.attach(measurement.summary, name: "c5686b68 stacked placement negative control", to: self)
        XCTAssertTrue(measurement.pill.intersects(composer),
                      "c5686b68's stacked capsule overlaps the composer in true landscape at AX XL: pill=\(measurement.pill) composer=\(composer)")
    }

    func testPlacementStacksOnlyWhenTheFooterFitsAboveTheCapsule() {
        let size = CGSize(width: 402, height: 700)
        let fits = CompanionVoiceReturnPlacement(active: true, available: size, compactHeight: false, capsuleHeight: 64, footerExceedsStack: false)
        XCTAssertFalse(fits.beside); XCTAssertEqual(fits.reservedHeight, 64); XCTAssertNil(fits.capsuleMaximumWidth)
        let overflow = CompanionVoiceReturnPlacement(active: true, available: size, compactHeight: false, capsuleHeight: 64, footerExceedsStack: true)
        // Narrow portrait never goes beside: half of 402pt cannot hold the composer's action row (review P2).
        XCTAssertFalse(overflow.beside); XCTAssertEqual(overflow.reservedHeight, 64); XCTAssertNil(overflow.capsuleMaximumWidth)
        let wideOverflow = CompanionVoiceReturnPlacement(active: true, available: CGSize(width: 820, height: 700), compactHeight: false,
                                                         capsuleHeight: 64, footerExceedsStack: true)
        XCTAssertTrue(wideOverflow.beside); XCTAssertEqual(wideOverflow.reservedHeight, 0); XCTAssertEqual(wideOverflow.capsuleMaximumWidth, 410)
        let narrowLandscape = CompanionVoiceReturnPlacement(active: true, available: CGSize(width: 600, height: 300), compactHeight: true,
                                                            capsuleHeight: 64, footerExceedsStack: false)
        XCTAssertTrue(narrowLandscape.beside, "true landscape keeps the capsule beside regardless of width")
        let landscape = CompanionVoiceReturnPlacement(active: true, available: CGSize(width: 750, height: 300), compactHeight: true,
                                                      capsuleHeight: 105, footerExceedsStack: false)
        XCTAssertTrue(landscape.beside); XCTAssertEqual(landscape.reservedHeight, 0); XCTAssertEqual(landscape.capsuleMaximumWidth, 375)
        let idle = CompanionVoiceReturnPlacement(active: false, available: size, compactHeight: true, capsuleHeight: 64, footerExceedsStack: true)
        XCTAssertFalse(idle.beside); XCTAssertEqual(idle.reservedHeight, 0)
        let baseline = CompanionVoiceReturnPlacement(active: true, available: size, compactHeight: true, capsuleHeight: 64,
                                                     footerExceedsStack: true, forcesStacked: true)
        XCTAssertFalse(baseline.beside); XCTAssertEqual(baseline.reservedHeight, 64)
    }
}
