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
        var probe: CompanionMediaLoadProbe? = nil
        var body: some View {
            // Mirrors CompanionContentPreviews: every store change re-runs the sheet closure with new closures.
            let tick = churn.tick
            if churn.shown {
                CompanionContentView(reference: .image(churn.id), store: store, target: target, archiveRoots: nil,
                                     loaded: { _ in _ = tick }, close: {})
                    .background(Color.black.opacity(Double(tick % 2) * 0.001))
                    .environment(\.companionMediaLoadProbe, probe)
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
        let item = try XCTUnwrap(original.currentItem, "V1: original player kept its item after churn")
        let duration = try await item.asset.load(.duration).seconds
        XCTAssertTrue(duration.isFinite && duration >= 3.5, "Precondition: finite clip duration (\(duration))")
        let timeAfterChurn = original.currentTime().seconds
        let remainingAfterChurn = duration - timeAfterChurn
        if remainingAfterChurn > 0.15 {
            XCTAssertGreaterThan(original.rate, 0, "V1: player must still be playing after churn")
        }
        if remainingAfterChurn < 2.5 {
            // Slow runners can burn past the 4 s clip during Phase A+B so currentTime() is already
            // at EOF (4.0 s) before Phase C starts. Rewind the same player so the cover phase always
            // has playback headroom without weakening any cover-continuity check (#1306).
            await original.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            if original.rate == 0 { original.play() }
            let resumed = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) { original.rate > 0 }
            XCTAssertTrue(resumed, "Precondition: player must resume playing after rewind before cover")
        }
        let coverResult = try await presentCoverAndMeasure(
            original: original, duration: duration, controller: controller, currentPlayer: currentPlayer
        )
        log.append("C cover: duration=\(duration) timeAfterChurn=\(timeAfterChurn) timeBefore=\(coverResult.timeBefore) originalItemDuringCover=\(coverResult.itemDuringCover) originalItemAfter=\(original.currentItem != nil)")
        log.append("C cover: playerAfter=\(coverResult.after.map { String(describing: ObjectIdentifier($0)) } ?? "nil") rebuilt=\(coverResult.rebuilt) controllerSame=\(controllers().first.map { ObjectIdentifier($0) } == originalController) timeAfter=\(coverResult.after?.currentTime().seconds ?? -1) rateAfter=\(coverResult.after?.rate ?? -1) reads=\(service.contentReads)")
        XCTAssertFalse(coverResult.rebuilt, "V1 H-M1: a cover must not tear down and rebuild the player (it restarts at 0, paused)")
        XCTAssertNotNil(original.currentItem, "V1 H-M1: the original player keeps its item across a cover")
        XCTAssertEqual(service.contentReads, 1, "V1 H-M1: a cover must not re-fetch the media")
        XCTAssertGreaterThan(coverResult.timeAfter, coverResult.timeBefore, "V1 H-M1: playback continues through a cover")
    }

    /// Negative control for #1306: with ample playback time left before the cover, a paused player
    /// must still fail the `timeAfter > timeBefore` cover-continuity check.
    func testV1PausedPlayerFailsCoverContinuityCheck() async throws {
        let clip = try await steadyClip()
        let service = CompanionMediaRouteService()
        service.contents["video"] = CompanionContent(kind: "video", name: "steady.mp4", mimeType: "video/mp4", size: clip.count, bytes: clip)
        let (store, target) = try await CompanionMediaRouteHarness.store(service)
        let churn = Churn()
        let (window, controller, close) = try CompanionMediaRouteHarness.host(Host(churn: churn, store: store, target: target))
        teardown.append(close)

        func currentPlayer() -> AVPlayer? {
            CompanionMediaRouteHarness.playerViewControllers(from: controller).first?.player ?? CompanionMediaRouteHarness.playerLayers(in: window.layer).first?.player
        }
        let appeared = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(15)) { currentPlayer()?.currentItem != nil }
        let original = try XCTUnwrap(appeared ? currentPlayer() : nil, "V1: no player appeared")
        let item = try XCTUnwrap(original.currentItem)
        let duration = try await item.asset.load(.duration).seconds
        XCTAssertTrue(duration.isFinite && duration >= 3.5, "Precondition: finite clip duration (\(duration))")
        original.play()
        let started = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) { original.currentTime().seconds > 0 }
        XCTAssertTrue(started, "Precondition: player advanced before pause")
        original.pause()
        if duration - original.currentTime().seconds < 2.5 {
            await original.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        let paused = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) { original.rate == 0 }
        XCTAssertTrue(paused, "Precondition: player is paused before cover")

        let coverResult = try await presentCoverAndMeasure(
            original: original, duration: duration, controller: controller, currentPlayer: currentPlayer
        )
        XCTAssertFalse(coverResult.rebuilt, "Cover does not rebuild the paused player")
        XCTAssertFalse(coverResult.timeAfter > coverResult.timeBefore,
                       "Negative control: a paused player with playback time remaining must fail the timeAfter > timeBefore cover-continuity check")
        XCTAssertEqual(original.rate, 0, "Negative control: paused player remains paused after cover")
    }

    private struct CoverMeasurement {
        let timeBefore: Double
        let timeAfter: Double
        let itemDuringCover: Bool
        let after: AVPlayer?
        let rebuilt: Bool
    }

    private func presentCoverAndMeasure(
        original: AVPlayer,
        duration: Double,
        controller: UIViewController,
        currentPlayer: () -> AVPlayer?
    ) async throws -> CoverMeasurement {
        let timeBefore = original.currentTime().seconds
        XCTAssertGreaterThanOrEqual(duration - timeBefore, 2.5,
                                    "Precondition: enough playback time must remain before presenting the cover")
        let cover = UIViewController(); cover.modalPresentationStyle = .fullScreen
        controller.present(cover, animated: false)
        try await Task.sleep(for: .milliseconds(700))
        let itemDuringCover = original.currentItem != nil
        cover.dismiss(animated: false)
        _ = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) { currentPlayer()?.currentItem != nil }
        try await Task.sleep(for: .milliseconds(500))
        let after = currentPlayer()
        let rebuilt = after.map { $0 !== original } ?? true
        return CoverMeasurement(
            timeBefore: timeBefore,
            timeAfter: original.currentTime().seconds,
            itemDuringCover: itemDuringCover,
            after: after,
            rebuilt: rebuilt
        )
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
        func removalView(in view: UIView) -> CompanionMediaRemovalView? {
            if let removal = view as? CompanionMediaRemovalView { return removal }
            return view.subviews.lazy.compactMap { removalView(in: $0) }.first
        }
        // Retain the owner through all assertions: its deinit cannot be responsible for cleanup.
        let removal = try XCTUnwrap(removalView(in: window))
        let owner = removal.playback
        XCTAssertTrue(owner.player === player)
        player.play()
        let playing = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) { player.currentTime().seconds > 0 }
        XCTAssertTrue(playing, "The same player actually advanced before dismissal")
        let timeBefore = player.currentTime().seconds
        churn.shown = false // Terminal removal, rather than presenting a cover over a mounted page.
        // Item removal, the rate change and file deletion are separate observable conditions.
        let released = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            removal.removed && player.currentItem == nil && player.rate == 0 && previewFiles().isDisjoint(with: created)
        }
        XCTAssertTrue(released, "Dismissal clears the player at view removal, while its owner is still retained")
        XCTAssertNil(owner.player, "Removal tears down playback before the owner's deferred deinit")
        XCTAssertEqual(player.rate, 0, "Dismissal stops playback")
        XCTAssertNil(player.currentItem, "The same player has no item left to advance")
        let stoppedTime = player.currentTime()
        // Cross an actual main-queue turn, then measure the same instance again after teardown.
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertEqual(player.currentTime(), stoppedTime, "The dismissed player's time no longer advances")
        XCTAssertTrue(previewFiles().isDisjoint(with: created), "Dismissal deletes the temporary file")
        CompanionMediaRouteHarness.attach("samePlayer=\(ObjectIdentifier(player)) beforeDismissal=\(timeBefore) afterTeardown=\(stoppedTime.seconds) afterQueueTurn=\(player.currentTime().seconds) removed=\(removal.removed) rate=\(player.rate) ownerRetained=true filesGone=\(previewFiles().isDisjoint(with: created))",
                                          name: "#1032 terminal dismissal", to: self)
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

    /// An unplayable file: its temporary file is created (path recorded, on disk), the load reaches its terminal
    /// error, and that exact file is gone by then, with no player. Deterministic: waits for the error outcome.
    func testV1UnplayableMediaLeavesNoPlayerOrTemporaryFile() async throws {
        let service = CompanionMediaRouteService()
        let junk = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        service.contents["video"] = CompanionContent(kind: "video", name: "broken.mp4", mimeType: "video/mp4", size: junk.count, bytes: junk)
        let (store, target) = try await CompanionMediaRouteHarness.store(service)
        let recorder = MediaLoadRecorder()
        let (window, controller, close) = try CompanionMediaRouteHarness.host(Host(churn: Churn(), store: store, target: target, probe: recorder.probe))
        teardown.append(close)
        let ended = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(10)) { !recorder.outcomes.isEmpty }
        XCTAssertTrue(ended, "The load reached a terminal outcome")
        XCTAssertEqual(recorder.created.count, 1, "(a) exactly one temporary file was created")
        let created = try XCTUnwrap(recorder.created.first)
        XCTAssertTrue(created.existed, "(a) the file was on disk when created")
        XCTAssertTrue(created.url.lastPathComponent.hasPrefix("clubhouse-preview-"), created.url.path)
        XCTAssertEqual(recorder.outcomes.count, 1, "One terminal outcome: \(recorder.outcomes)")
        guard case .failed(let failedFile, let message)? = recorder.outcomes.first else {
            return XCTFail("(b) expected the unplayable error, got \(recorder.outcomes)")
        }
        XCTAssertEqual(failedFile, created.url, "(b) the error belongs to this load's file")
        XCTAssertTrue(message.contains("can't be played"), "(b) the unplayable message: \(message)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: created.url.path), "(c) that exact file is deleted by the time the error shows")
        let elapsed = try XCTUnwrap(recorder.finishedAt).timeIntervalSince(created.at)
        XCTAssertLessThan(elapsed, 3, "(c) created → error and deletion within 3 s")
        XCTAssertTrue(CompanionMediaRouteHarness.playerViewControllers(from: controller).isEmpty && CompanionMediaRouteHarness.playerLayers(in: window.layer).isEmpty,
                      "No player for unplayable media")
        CompanionMediaRouteHarness.attach("created=\(created.url.lastPathComponent) existed=\(created.existed) outcome=\(recorder.outcomes) createdToError=\(elapsed)s existsAfter=\(FileManager.default.fileExists(atPath: created.url.path))",
                                          name: "#1032 unplayable cleanup", to: self)
    }

    /// A load held after writing its file, then superseded by a source switch, then released: the late completion
    /// never disturbs the current source's file or player (non-interference). The held file is already removed by
    /// the old page's owner teardown before release, so the isolated stale-discard deletion is NOT covered here.
    func testV1HeldStaleCompletionNeverDisturbsTheCurrentFileOrPlayer() async throws {
        let clip = try await steadyClip()
        let service = CompanionMediaRouteService()
        service.contents["video"] = CompanionContent(kind: "video", name: "a.mp4", mimeType: "video/mp4", size: clip.count, bytes: clip)
        service.contents["other"] = CompanionContent(kind: "video", name: "b.mp4", mimeType: "video/mp4", size: clip.count, bytes: clip)
        let (store, target) = try await CompanionMediaRouteHarness.store(service)
        let recorder = MediaLoadRecorder()
        recorder.holdFirst = true
        let churn = Churn()
        let (window, controller, close) = try CompanionMediaRouteHarness.host(Host(churn: churn, store: store, target: target, probe: recorder.probe))
        teardown.append(close)
        func currentPlayer() -> AVPlayer? {
            CompanionMediaRouteHarness.playerViewControllers(from: controller).first?.player ?? CompanionMediaRouteHarness.playerLayers(in: window.layer).first?.player
        }
        let held = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(10)) { recorder.holding }
        XCTAssertTrue(held, "The first load is held after writing its file")
        let stale = try XCTUnwrap(recorder.created.first)
        XCTAssertTrue(stale.existed, "The held load's file exists")
        churn.id = "other"
        let playable = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(15)) { recorder.playableFile != nil && currentPlayer()?.currentItem != nil }
        XCTAssertTrue(playable, "The new source loads while the old load is held: \(recorder.outcomes)")
        let current = try XCTUnwrap(recorder.playableFile)
        XCTAssertNotEqual(current, stale.url)
        let player = try XCTUnwrap(currentPlayer())
        let staleExistedAtRelease = FileManager.default.fileExists(atPath: stale.url.path)
        recorder.release()
        let finished = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(10)) { recorder.outcomes.contains(.stale(stale.url)) }
        XCTAssertTrue(finished, "The stale completion ran: \(recorder.outcomes)")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.url.path), "The stale load's own file is deleted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: current.path), "The current source's file is never deleted")
        XCTAssertTrue(currentPlayer() === player && player.currentItem != nil, "The current player is untouched")
        XCTAssertEqual(service.contentReads, 2)
        CompanionMediaRouteHarness.attach("stale=\(stale.url.lastPathComponent) existedAtRelease=\(staleExistedAtRelease) current=\(current.lastPathComponent) outcomes=\(recorder.outcomes)",
                                          name: "#1032 held stale completion", to: self)
    }
}

/// Records one page's media loads through the production probe; can hold the first load after its file is written.
@MainActor private final class MediaLoadRecorder {
    struct Created { let url: URL; let existed: Bool; let at: Date }
    var holdFirst = false
    private(set) var created: [Created] = []
    private(set) var outcomes: [CompanionMediaLoadProbe.Outcome] = []
    private(set) var finishedAt: Date?
    private var waiting: CheckedContinuation<Void, Never>?
    var holding: Bool { waiting != nil }
    var playableFile: URL? {
        for outcome in outcomes { if case .playable(let url) = outcome { return url } }
        return nil
    }
    var probe: CompanionMediaLoadProbe {
        CompanionMediaLoadProbe(created: { [self] url in
            created.append(Created(url: url, existed: FileManager.default.fileExists(atPath: url.path), at: .now))
            if holdFirst, created.count == 1 { await withCheckedContinuation { waiting = $0 } }
        }, finished: { [self] outcome in
            outcomes.append(outcome); finishedAt = finishedAt ?? .now
        })
    }
    func release() { waiting?.resume(); waiting = nil }
}

