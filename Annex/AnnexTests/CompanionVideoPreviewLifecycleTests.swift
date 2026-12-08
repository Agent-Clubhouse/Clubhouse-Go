import XCTest
import SwiftUI
import AVKit
@testable import ClubhouseGo

/// #1032. The route the user's MP4 took is UNKNOWN; V1 (preview sheet AVPlayer + VideoPlayer) is the
/// only native player. Uses a synthetic steady H.264 control (frame index + 6°/frame sinusoid), never
/// user media. The test itself starts playback to measure it; the app's own consent is unchanged.
/// A simulator isn't a device.
@MainActor final class CompanionVideoPreviewLifecycleTests: XCTestCase {
    private var teardown: [() -> Void] = []
    override func tearDown() { teardown.reversed().forEach { $0() }; teardown = []; super.tearDown() }

    @Observable final class Churn { var tick = 0; var shown = true; var id = "video" }

    private struct Host: View {
        let churn: Churn
        let store: CompanionStore
        let target: CompanionTarget
        var body: some View {
            // Mirrors CompanionContentPreviews: every store change re-runs the sheet closure with new closures.
            let tick = churn.tick
            if churn.shown {
                CompanionContentView(reference: .image(churn.id), store: store, target: target, archiveRoots: nil,
                                     loaded: { _ in _ = tick }, close: {})
                    .background(Color.black.opacity(Double(tick % 2) * 0.001))
            }
        }
    }

    private struct Sample { var player: ObjectIdentifier?; var controller: ObjectIdentifier?; var layer: ObjectIdentifier?; var index: Int?; var phase: Double?; var time: Double }

    private func steadyClip() async throws -> Data {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("go-media-steady-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        try await CompanionMediaSyntheticFixtures.steadyH264(frames: 120, to: file)
        let decoded = try await CompanionMediaSyntheticFixtures.decodedVideoFrames(file)
        XCTAssertEqual(decoded.map(\.index), Array(0..<120), "Control: AVAssetReader decodes every frame in order")
        XCTAssertLessThanOrEqual(CompanionMediaSyntheticFixtures.maximumPhaseStep(decoded.map(\.phaseDegrees)), 9, "Control: the source is steady (6°/frame)")
        return try Data(contentsOf: file)
    }

    func testV1PlayerIdentityAndFrameContinuityAcrossChurnAndCover() async throws {
        let clip = try await steadyClip()
        let service = CompanionMediaRouteService()
        service.contents["video"] = CompanionContent(kind: "video", name: "steady.mp4", mimeType: "video/mp4", size: clip.count, bytes: clip)
        let (store, target) = try await CompanionMediaRouteHarness.store(service)
        let churn = Churn()
        let (window, controller, close) = try CompanionMediaRouteHarness.host(Host(churn: churn, store: store, target: target))
        teardown.append(close)

        func controllers() -> [AVPlayerViewController] { CompanionMediaRouteHarness.playerViewControllers(from: controller) }
        func layers() -> [AVPlayerLayer] { CompanionMediaRouteHarness.playerLayers(in: window.layer) }
        func currentPlayer() -> AVPlayer? { controllers().first?.player ?? layers().first?.player }
        let appeared = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(15)) { currentPlayer()?.currentItem != nil }
        var log = ["controllers=\(controllers().count) layers=\(layers().count) reads=\(service.contentReads)"]
        defer { CompanionMediaRouteHarness.attach(log.joined(separator: "\n"), name: "#1032 V1 lifecycle probe", to: self) }
        let original = try XCTUnwrap(appeared ? currentPlayer() : nil, "V1: no player appeared")
        XCTAssertEqual(original.rate, 0, "V1: playback starts only on the user's tap")
        let originalController = controllers().first.map { ObjectIdentifier($0) }
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        original.currentItem?.add(output)
        original.play() // The test presses Play; consent in the app is unchanged.

        var samples: [Sample] = []
        func sample(_ phase: String) {
            let player = currentPlayer()
            var index: Int?, degrees: Double?
            if let item = player?.currentItem, item.outputs.contains(where: { $0 === output }) {
                let time = output.itemTime(forHostTime: CACurrentMediaTime())
                if output.hasNewPixelBuffer(forItemTime: time), let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) {
                    let measured = CompanionMediaSyntheticFixtures.measure(buffer); index = measured.index; degrees = measured.phaseDegrees
                }
            }
            samples.append(.init(player: player.map { ObjectIdentifier($0) }, controller: controllers().first.map { ObjectIdentifier($0) },
                                 layer: layers().first.map { ObjectIdentifier($0) }, index: index, phase: degrees,
                                 time: player?.currentTime().seconds ?? -1))
        }

        // Phase A: steady playback, 1.0 s.
        for _ in 0..<60 { sample("A"); try await Task.sleep(for: .milliseconds(16)) }
        // Phase B: 200 unrelated parent re-renders over ~1.6 s.
        for _ in 0..<200 { churn.tick += 1; sample("B"); try await Task.sleep(for: .milliseconds(8)) }
        let beforeCover = samples
        let steadyIndexes = beforeCover.compactMap(\.index)
        let regressions = zip(steadyIndexes, steadyIndexes.dropFirst()).filter { $1 < $0 }.count
        let identityChanges = zip(beforeCover, beforeCover.dropFirst()).filter { $0.player != $1.player || $0.controller != $1.controller }.count
        let missing = beforeCover.filter { $0.player == nil }.count
        log.append("A+B samples=\(beforeCover.count) framesRead=\(steadyIndexes.count) indexes=\(steadyIndexes.map(String.init).joined(separator: ","))")
        log.append("A+B identityChanges=\(identityChanges) playerMissingSamples=\(missing) indexRegressions=\(regressions) rate=\(original.rate)")
        XCTAssertGreaterThan(steadyIndexes.count, 10, "V1: frames were observed while playing")
        XCTAssertEqual(identityChanges, 0, "V1: player/controller identity is stable across 200 unrelated re-renders")
        XCTAssertEqual(missing, 0, "V1: the player never disappears during re-renders")
        XCTAssertEqual(regressions, 0, "V1: displayed frame index never goes backwards (no restart)")
        // Frame-to-frame continuity: phase advance matches the index advance (6° per source frame).
        let pairs = zip(beforeCover, beforeCover.dropFirst()).compactMap { a, b -> Double? in
            guard let ai = a.index, let bi = b.index, let ap = a.phase, let bp = b.phase, (1...5).contains(bi - ai) else { return nil }
            let step = abs(bp - ap).truncatingRemainder(dividingBy: 360)
            return abs(min(step, 360 - step) - Double(bi - ai) * CompanionMediaSyntheticFixtures.videoPhaseStepDegrees)
        }
        log.append("A+B phaseResidualMax=\(pairs.max() ?? -1) pairs=\(pairs.count)")
        XCTAssertLessThanOrEqual(pairs.max() ?? 0, 12, "V1: displayed frames match the steady source")

        // Phase C: something covers the preview full screen (stand-in for VideoPlayer's own full screen,
        // a system sheet, etc.). H-M1 predicts onDisappear tears playback down and rebuilds a new player.
        let timeBefore = original.currentTime().seconds
        let cover = UIViewController(); cover.modalPresentationStyle = .fullScreen
        controller.present(cover, animated: false)
        try await Task.sleep(for: .milliseconds(700))
        let duringCover = (item: original.currentItem != nil, player: currentPlayer().map { ObjectIdentifier($0) })
        cover.dismiss(animated: false)
        _ = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) { currentPlayer()?.currentItem != nil }
        try await Task.sleep(for: .milliseconds(500))
        let after = currentPlayer()
        let rebuilt = after.map { $0 !== original } ?? true
        log.append("C cover: timeBefore=\(timeBefore) originalItemDuringCover=\(duringCover.item) originalItemAfter=\(original.currentItem != nil)")
        log.append("C cover: playerAfter=\(after.map { String(describing: ObjectIdentifier($0)) } ?? "nil") rebuilt=\(rebuilt) controllerSame=\(controllers().first.map { ObjectIdentifier($0) } == originalController) timeAfter=\(after?.currentTime().seconds ?? -1) rateAfter=\(after?.rate ?? -1) reads=\(service.contentReads)")
        XCTAssertFalse(rebuilt, "V1 H-M1: a cover must not tear down and rebuild the player (it restarts at 0, paused)")
        XCTAssertNotNil(original.currentItem, "V1 H-M1: the original player keeps its item across a cover")
        XCTAssertEqual(service.contentReads, 1, "V1 H-M1: a cover must not re-fetch the media")
        XCTAssertGreaterThan(original.currentTime().seconds, timeBefore, "V1 H-M1: playback continues through a cover")
    }

    private func previewFiles() -> Set<String> {
        Set(((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? []).filter { $0.hasPrefix("clubhouse-preview-") })
    }

    /// Dismissal (the page is destroyed) still releases the player and deletes its protected temp file.
    func testV1DismissalReleasesPlayerAndTemporaryFile() async throws {
        let clip = try await steadyClip()
        let service = CompanionMediaRouteService()
        service.contents["video"] = CompanionContent(kind: "video", name: "steady.mp4", mimeType: "video/mp4", size: clip.count, bytes: clip)
        let (store, target) = try await CompanionMediaRouteHarness.store(service)
        let before = previewFiles()
        let churn = Churn()
        let (window, controller, close) = try CompanionMediaRouteHarness.host(Host(churn: churn, store: store, target: target))
        teardown.append(close)
        func currentPlayer() -> AVPlayer? {
            CompanionMediaRouteHarness.playerViewControllers(from: controller).first?.player ?? CompanionMediaRouteHarness.playerLayers(in: window.layer).first?.player
        }
        let appeared = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(15)) { currentPlayer()?.currentItem != nil }
        let player = try XCTUnwrap(appeared ? currentPlayer() : nil)
        let created = previewFiles().subtracting(before)
        XCTAssertEqual(created.count, 1, "One protected temporary file while previewing")
        player.play()
        churn.shown = false // As a sheet dismissal does: the page leaves the hierarchy and is destroyed.
        let released = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) { player.currentItem == nil }
        XCTAssertTrue(released, "Dismissal clears the player")
        XCTAssertEqual(player.rate, 0, "Dismissal stops playback")
        XCTAssertTrue(previewFiles().isDisjoint(with: created), "Dismissal deletes the temporary file")
    }

    /// A different source gets its own player and file; the old one is released and never shown for it.
    func testV1SourceChangeNeverShowsTheOldPlayerAndCleansUp() async throws {
        let clip = try await steadyClip()
        let service = CompanionMediaRouteService()
        service.contents["video"] = CompanionContent(kind: "video", name: "a.mp4", mimeType: "video/mp4", size: clip.count, bytes: clip)
        service.contents["other"] = CompanionContent(kind: "video", name: "b.mp4", mimeType: "video/mp4", size: clip.count, bytes: clip)
        let (store, target) = try await CompanionMediaRouteHarness.store(service)
        let before = previewFiles()
        let churn = Churn()
        let (window, controller, close) = try CompanionMediaRouteHarness.host(Host(churn: churn, store: store, target: target))
        teardown.append(close)
        func currentPlayer() -> AVPlayer? {
            CompanionMediaRouteHarness.playerViewControllers(from: controller).first?.player ?? CompanionMediaRouteHarness.playerLayers(in: window.layer).first?.player
        }
        _ = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(15)) { currentPlayer()?.currentItem != nil }
        let first = try XCTUnwrap(currentPlayer())
        let firstFiles = previewFiles().subtracting(before)
        churn.id = "other"
        let switched = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(15)) {
            currentPlayer().map { $0 !== first && $0.currentItem != nil } ?? false
        }
        XCTAssertTrue(switched, "The new source gets its own player")
        XCTAssertFalse(CompanionMediaRouteHarness.playerViewControllers(from: controller).contains { $0.player === first },
                       "The old player is not shown for the new source")
        XCTAssertNil(first.currentItem, "The old player is released")
        XCTAssertTrue(previewFiles().isDisjoint(with: firstFiles), "The old temporary file is deleted")
        XCTAssertEqual(service.contentReads, 2, "One read per source")
        XCTAssertEqual(currentPlayer()?.rate, 0, "The new source also waits for the user's tap")
    }

    /// An unplayable file ends in an error with no player and no temporary file left behind.
    func testV1UnplayableMediaLeavesNoPlayerOrTemporaryFile() async throws {
        let service = CompanionMediaRouteService()
        let junk = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        service.contents["video"] = CompanionContent(kind: "video", name: "broken.mp4", mimeType: "video/mp4", size: junk.count, bytes: junk)
        let (store, target) = try await CompanionMediaRouteHarness.store(service)
        let before = previewFiles()
        let (window, controller, close) = try CompanionMediaRouteHarness.host(Host(churn: Churn(), store: store, target: target))
        teardown.append(close)
        _ = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(10)) { service.contentReads == 1 }
        // Compare only files this test created: another test's page may finish its own cleanup meanwhile.
        // Observed in hosted runs: the file is gone within 2 s of the read; 3 s bounds the AVFoundation verdict.
        let started = ContinuousClock.now
        var seen: Set<String> = []
        let cleaned = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(3)) {
            let created = self.previewFiles().subtracting(before)
            seen.formUnion(created)
            return created.isEmpty && service.contentReads == 1
        }
        CompanionMediaRouteHarness.attach("unplayable cleanup within \(started.duration(to: .now)); cleaned=\(cleaned); filesSeen=\(seen.count); leftover=\(previewFiles().subtracting(before))",
                                          name: "#1032 unplayable cleanup timing", to: self)
        XCTAssertTrue(CompanionMediaRouteHarness.playerViewControllers(from: controller).isEmpty && CompanionMediaRouteHarness.playerLayers(in: window.layer).isEmpty,
                      "No player for unplayable media")
        XCTAssertTrue(cleaned, "The temporary file is deleted on error within 3 s")
    }
}
