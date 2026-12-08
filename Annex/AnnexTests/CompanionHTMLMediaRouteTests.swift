import XCTest
import WebKit
@testable import ClubhouseGo

/// #1031 G6 / #1032 V2: an HTML file preview (real sandbox configuration) embedding a synthetic GIF and
/// a synthetic steady H.264 clip as data: URIs. Route of the user's media is UNKNOWN; this only shows
/// what WebKit does on this path. A simulator isn't a device.
@MainActor final class CompanionHTMLMediaRouteTests: XCTestCase {
    private var coordinator: CompanionHTMLSandbox.Coordinator?
    private var loadProbe: CompanionHTMLNativeLoadProbe?
    private var closeWindow: (() -> Void)?
    override func tearDown() { coordinator?.retire(); coordinator = nil; loadProbe = nil; closeWindow?(); closeWindow = nil; super.tearDown() }

    private func start(_ source: String) async throws -> WKWebView {
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { XCTFail("Sandbox stopped: \($0)") })
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator)
        self.coordinator = coordinator
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let host = UIViewController(); host.view.backgroundColor = .white
        view.frame = host.view.bounds; host.view.addSubview(view)
        window.rootViewController = host; window.makeKeyAndVisible()
        closeWindow = { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        loadProbe = CompanionHTMLNativeLoadProbe(view: view, coordinator: coordinator)
        coordinator.update(source: source, remote: false)
        try await loadProbe?.waitForFinish()
        return view
    }

    func testG6HTMLPreviewAnimatesGIF() async throws {
        let gif = CompanionMediaSyntheticFixtures.animatedGIF()
        let view = try await start("<!doctype html><body style=\"margin:0\"><img src=\"data:image/gif;base64,\(gif.base64EncodedString())\" style=\"width:240px;height:240px;image-rendering:pixelated\"></body>")
        var colors: [Int?] = []
        for _ in 0..<26 {
            let configuration = WKSnapshotConfiguration(); configuration.rect = CGRect(x: 0, y: 0, width: 240, height: 240)
            let image = try await view.takeSnapshot(configuration: configuration)
            colors.append(image.cgImage.flatMap { CompanionMediaSyntheticFixtures.centerColorIndex($0) })
            try await Task.sleep(for: .milliseconds(60))
        }
        let summary = CompanionMediaRouteHarness.summary(colors)
        CompanionMediaRouteHarness.attach("G6 samples=\(colors.map { $0.map(String.init) ?? "-" }.joined(separator: ",")) distinct=\(summary.distinct) transitions=\(summary.transitions)",
                                          name: "#1031 G6 HTML GIF", to: self)
        XCTAssertGreaterThanOrEqual(summary.distinct, 4, "G6: WebKit animates the GIF in the HTML preview")
    }

    /// V2 fails, never hangs, if frame callbacks stop: no requestVideoFrameCallback (or play() settle) for this
    /// long ends the measurement as `stalled|{diagnostics}`. Healthy runs present the 30 fps fixture's frames
    /// ~33 ms apart and finish the whole test in 4.5–7.6 s, so 15 s without a callback is not a slow healthy run.
    static let v2StallMilliseconds = 15_000

    func testV2HTMLPreviewVideoContinuity() async throws {
        let (autoplay, measured) = try await measureV2()
        assertV2(autoplay: autoplay, measured: measured, stallMilliseconds: Self.v2StallMilliseconds)
    }

    /// Negative control for the V2 stall bound: pausing the real clip after 5 presented frames stops frame
    /// callbacks, and V2's own assertions must then fail fast with diagnostics instead of hanging. Uses a 3 s
    /// bound so the suite doesn't spend the full production bound; the code path is the one V2 runs.
    func testV2NegativeControlStalledFrameDeliveryFailsFast() async throws {
        let stallMilliseconds = 3_000
        let clock = ContinuousClock(), started = clock.now
        let (autoplay, measured) = try await measureV2(forceStallAfter: 5, stallMilliseconds: stallMilliseconds)
        let elapsed = clock.now - started
        XCTAssertTrue(measured.hasPrefix("stalled|"), "V2 control: a paused clip must end as stalled: \(measured)")
        let diagnostics = measured.split(separator: "|", maxSplits: 1).last.flatMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
        XCTAssertGreaterThanOrEqual(diagnostics["frames"] as? Int ?? -1, 5, "V2 control: real frames arrived before the forced stall")
        XCTAssertEqual(diagnostics["paused"] as? Bool, true, "V2 control: diagnostics report the paused element")
        for key in ["currentTime", "readyState", "networkState", "error", "ended", "sinceLastMs"] {
            XCTAssertTrue(diagnostics.keys.contains(key), "V2 control: diagnostics include \(key)")
        }
        XCTAssertLessThan(elapsed, .seconds(45), "V2 control: a stall fails in seconds, well inside XCTest's allowance")
        let options = XCTExpectedFailure.Options()
        options.issueMatcher = { $0.compactDescription.contains("V2: frame delivery stalled") }
        XCTExpectFailure("Stalled V2 frame delivery must fail V2's assertions, not hang or pass", options: options) {
            assertV2(autoplay: autoplay, measured: measured, stallMilliseconds: stallMilliseconds)
        }
    }

    /// Plays the V2 fixture in the HTML preview and samples ≥60 presented frames (or to `ended`). Returns the
    /// pre-play state and `playing|…`, `play-rejected:…` or `stalled|{diagnostics}`.
    private func measureV2(forceStallAfter: Int = 0, stallMilliseconds: Int = v2StallMilliseconds) async throws -> (autoplay: String?, measured: String) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("go-media-html-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        try await CompanionMediaSyntheticFixtures.steadyH264(frames: 120, bitRate: 250_000, to: file)
        let clip = try Data(contentsOf: file)
        let view = try await start("<!doctype html><body style=\"margin:0\"><video id=\"v\" playsinline muted preload=\"auto\" style=\"width:320px;height:192px\" src=\"data:video/mp4;base64,\(clip.base64EncodedString())\"></video></body>")
        let autoplay = try await view.evaluateJavaScript("(() => { const v = document.getElementById('v'); return [v.paused, v.currentTime, v.readyState].join(',') })()") as? String
        // Measures continuity by the frame-callback mediaTime and by reading each presented frame's index
        // bits through a canvas (falls back to timing only if the canvas is unreadable). A watchdog ends the
        // measurement as stalled once neither play() nor a frame callback has progressed for stallMs.
        let script = """
        const v = document.getElementById('v');
        const t0 = performance.now(); let last = t0, maxGapMs = 0, phase = 'play', stalled = null, finished = false;
        const samples = [];
        const watchdog = new Promise(resolve => {
          const tick = () => {
            if (finished) return;
            const now = performance.now();
            if (now - last < stallMs) { setTimeout(tick, 250); return; }
            stalled = 'stalled|' + JSON.stringify({ phase, stallMs, frames: samples.length, sinceLastMs: Math.round(now - last),
              elapsedMs: Math.round(now - t0), maxGapMs: Math.round(maxGapMs), currentTime: v.currentTime, readyState: v.readyState,
              networkState: v.networkState, error: v.error ? v.error.code + ':' + v.error.message : null, paused: v.paused,
              ended: v.ended, lastSample: samples.length ? samples[samples.length - 1] : null });
            resolve(stalled);
          };
          setTimeout(tick, 250);
        });
        const played = await Promise.race([v.play().then(() => 'playing', e => 'play-rejected:' + e.name), watchdog]);
        if (played !== 'playing') { finished = true; return played; }
        phase = 'frames'; last = performance.now();
        const result = played;
        const c = document.createElement('canvas'); c.width = 160; c.height = 96; const g = c.getContext('2d', {willReadFrequently: true});
        const sampled = new Promise(done => {
          const step = (now, meta) => {
            if (stalled) return;
            const at = performance.now(); maxGapMs = Math.max(maxGapMs, at - last); last = at;
            let index = -1;
            try { g.drawImage(v, 0, 0, 160, 96); const d = g.getImageData(0, 24, 160, 1).data; index = 0;
              for (let b = 0; b < 7; b++) { const x = b * 22 + 11; index = (index << 1) | (d[x * 4] > 126 ? 1 : 0); } } catch (e) { index = -2; }
            samples.push([meta.mediaTime.toFixed(3), meta.presentedFrames, index].join(':'));
            if (forceStallAfter > 0 && samples.length === forceStallAfter) v.pause();
            if (samples.length < 60 && !v.ended) v.requestVideoFrameCallback(step); else done('sampled');
          };
          if (v.requestVideoFrameCallback) v.requestVideoFrameCallback(step); else { samples.push('no-rvfc'); done('sampled'); }
        });
        const outcome = await Promise.race([sampled, watchdog]);
        finished = true;
        if (outcome !== 'sampled') return outcome;
        const q = v.getVideoPlaybackQuality ? v.getVideoPlaybackQuality() : null;
        return result + '|' + (q ? q.totalVideoFrames + '/' + q.droppedVideoFrames : 'noq') + '|maxGapMs=' + Math.round(maxGapMs) + '|' + samples.join(',');
        """
        let measured = try await view.callAsyncJavaScript(script, arguments: ["stallMs": stallMilliseconds, "forceStallAfter": forceStallAfter],
                                                          contentWorld: .page) as? String ?? "nil"
        CompanionMediaRouteHarness.attach("V2 beforePlay(paused,time,readyState)=\(autoplay ?? "nil")\nV2 \(measured)", name: "#1032 V2 HTML video", to: self)
        return (autoplay, measured)
    }

    private func assertV2(autoplay: String?, measured: String, stallMilliseconds: Int) {
        XCTAssertTrue(autoplay?.hasPrefix("true") == true, "V2: no autoplay before a user action")
        // A stall is a failure, never a pass or an expected failure: frame delivery stopped, so continuity is unproven.
        if measured.hasPrefix("stalled|") {
            XCTFail("V2: frame delivery stalled: no play() settle or requestVideoFrameCallback for \(stallMilliseconds) ms; continuity unproven. Diagnostics: \(measured.dropFirst("stalled|".count))")
            return
        }
        guard measured.hasPrefix("playing") else {
            // A hosted test can't make a real user gesture; report rather than assert continuity.
            XCTExpectFailure("V2: WebKit refused programmatic play under user-action policy: \(measured)") { XCTFail(measured) }
            return
        }
        let parts = measured.split(separator: "|").last?.split(separator: ",") ?? []
        let indexes = parts.compactMap { Int($0.split(separator: ":").last ?? "") }.filter { $0 >= 0 }
        let times = parts.compactMap { Double($0.split(separator: ":").first ?? "") }
        XCTAssertEqual(zip(times, times.dropFirst()).filter { $1 < $0 }.count, 0, "V2: presented media time never goes backwards")
        XCTAssertEqual(zip(indexes, indexes.dropFirst()).filter { $1 < $0 }.count, 0, "V2: presented frame index never goes backwards")
    }
}
