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
        await waitForCondition(timeout: 10, "window scene connected") {
            UIApplication.shared.connectedScenes.contains { $0 is UIWindowScene }
        }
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

    nonisolated enum V2Validation: Equatable {
        case passed(samples: Int, indexes: Int)
        case playRejected(String)
        case failed(String)
    }

    static func validateV2Measurement(_ measured: String?, minimumSamples: Int = 60) -> V2Validation {
        guard let measured else { return .failed("V2: callAsyncJavaScript returned nil") }
        if measured.hasPrefix("play-rejected:") { return .playRejected(measured) }
        guard measured.hasPrefix("playing|") else {
            return .failed("V2: playback did not run with requestVideoFrameCallback: \(measured)")
        }
        let segments = measured.split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false)
        guard segments.count == 4 else { return .failed("V2: malformed measurement payload: \(measured)") }
        let stopReason = String(segments[1])
        if stopReason.hasPrefix("timeout:") || stopReason.hasPrefix("error:") {
            return .failed("V2: playback stopped abnormally (\(stopReason))")
        }
        let parts = segments[3].isEmpty ? [] : segments[3].split(separator: ",")
        var times: [Double] = []
        var indexes: [Int] = []
        var unreadableCanvas = false
        for part in parts {
            let fields = part.split(separator: ":")
            guard fields.count == 3, let time = Double(fields[0]), let index = Int(fields[2]) else {
                return .failed("V2: malformed frame sample '\(part)' (stop=\(stopReason))")
            }
            times.append(time)
            if index >= 0 { indexes.append(index) } else { unreadableCanvas = true }
        }
        guard times.count >= minimumSamples else {
            return .failed("V2: expected at least \(minimumSamples) frame callbacks, got \(times.count) (stop=\(stopReason))")
        }
        if !unreadableCanvas && indexes.count < minimumSamples {
            return .failed("V2: expected at least \(minimumSamples) decoded frame indices, got \(indexes.count) (stop=\(stopReason))")
        }
        let timeRegressions = zip(times, times.dropFirst()).filter { $1 < $0 }.count
        if timeRegressions > 0 {
            return .failed("V2: presented media time went backwards \(timeRegressions) time(s)")
        }
        let indexRegressions = zip(indexes, indexes.dropFirst()).filter { $1 < $0 }.count
        if indexRegressions > 0 {
            return .failed("V2: presented frame index went backwards \(indexRegressions) time(s)")
        }
        return .passed(samples: times.count, indexes: indexes.count)
    }

    func testV2MeasurementRejectsVacuousAndTruncatedResults() {
        let validSamples = (0..<60).map { i in String(format: "%.3f:%d:%d", Double(i * 4) / 30.0, i + 1, i * 4) }.joined(separator: ",")
        XCTAssertEqual(Self.validateV2Measurement("playing|reached-60|60/0|\(validSamples)"), .passed(samples: 60, indexes: 60))
        XCTAssertEqual(Self.validateV2Measurement("play-rejected:NotAllowedError"), .playRejected("play-rejected:NotAllowedError"))

        let shortSamples = (0..<59).map { i in String(format: "%.3f:%d:%d", Double(i) / 30.0, i + 1, i) }.joined(separator: ",")
        let backwardsTime = (0..<60).map { i in String(format: "%.3f:%d:%d", Double(i == 50 ? 10 : i) / 30.0, i + 1, i) }.joined(separator: ",")
        let backwardsIndex = (0..<60).map { i in String(format: "%.3f:%d:%d", Double(i) / 30.0, i + 1, i == 50 ? 10 : i) }.joined(separator: ",")
        for bad in [
            nil,
            "no-rvfc",
            "playing|ended|0/0|",
            "playing|ended|59/10|\(shortSamples)",
            "playing|timeout:samples=12:ended=false:paused=false:t=1.200|12/0|\(shortSamples)",
            "playing|error:3|0/0|",
            "playing|reached-60|60/0|\(backwardsTime)",
            "playing|reached-60|60/0|\(backwardsIndex)",
        ] {
            if case .failed = Self.validateV2Measurement(bad) { continue }
            XCTFail("Expected V2 validator to reject \(String(describing: bad))")
        }
    }

    func testV2HTMLPreviewVideoContinuity() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("go-media-html-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        // 250 frames at 20 fps (12.5 s at 1.0x playback) gives enough headroom to collect >= 60 presented callbacks
        // even under heavy simulator frame drops (~6 fps -> ~75 callbacks); `videoBits == 8` encodes indices 0..<256
        // without wraparound, and 150 kbps keeps the data URI well below `CompanionHTMLPreviewPolicy.maximumSourceBytes` (512 KB).
        try await CompanionMediaSyntheticFixtures.steadyH264(frames: 250, bitRate: 150_000, fps: 20, to: file)
        let clip = try Data(contentsOf: file)
        let html = "<!doctype html><body style=\"margin:0\"><video id=\"v\" playsinline muted preload=\"auto\" style=\"width:320px;height:192px\" src=\"data:video/mp4;base64,\(clip.base64EncodedString())\"></video></body>"
        XCTAssertLessThanOrEqual(html.utf8.count, CompanionHTMLPreviewPolicy.maximumSourceBytes, "V2 fixture HTML must fit inside the preview size policy")
        let view = try await start(html)
        let autoplay = try await view.evaluateJavaScript("(() => { const v = document.getElementById('v'); return [v.paused, v.currentTime, v.readyState].join(',') })()") as? String
        let bits = CompanionMediaSyntheticFixtures.videoBits
        let blockWidth = CompanionMediaSyntheticFixtures.videoWidth / bits
        // Measures continuity by the frame-callback mediaTime and by reading each presented frame's index
        // bits through a canvas (falls back to timing only if the canvas is unreadable).
        let script = """
        const v = document.getElementById('v');
        let result = 'unstarted';
        try { await v.play(); result = 'playing'; } catch (e) { return 'play-rejected:' + e.name; }
        if (!v.requestVideoFrameCallback) { return 'no-rvfc'; }
        const c = document.createElement('canvas'); c.width = 160; c.height = 96; const g = c.getContext('2d', {willReadFrequently: true});
        const samples = [];
        let stopReason = 'unknown';
        await new Promise(done => {
          let settled = false;
          let timerId = null;
          const finish = (reason) => {
            if (settled) return;
            settled = true;
            stopReason = reason;
            if (timerId !== null) clearTimeout(timerId);
            v.removeEventListener('ended', onEnded);
            v.removeEventListener('error', onError);
            done();
          };
          const onEnded = () => finish('ended');
          const onError = () => finish('error:' + (v.error ? v.error.code : 'unknown'));
          v.addEventListener('ended', onEnded, { once: true });
          v.addEventListener('error', onError, { once: true });
          timerId = setTimeout(() => finish('timeout:samples=' + samples.length + ':ended=' + v.ended + ':paused=' + v.paused + ':t=' + v.currentTime.toFixed(3)), 25000);
          const step = (now, meta) => {
            if (settled) return;
            let index = -1;
            try { g.drawImage(v, 0, 0, 160, 96); const d = g.getImageData(0, 24, 160, 1).data; index = 0;
              for (let b = 0; b < \(bits); b++) { const x = b * \(blockWidth) + \(blockWidth / 2); index = (index << 1) | (d[x * 4] > 126 ? 1 : 0); } } catch (e) { index = -2; }
            samples.push([meta.mediaTime.toFixed(3), meta.presentedFrames, index].join(':'));
            if (samples.length >= 60) { finish('reached-60'); return; }
            if (v.ended) { finish('ended'); return; }
            v.requestVideoFrameCallback(step);
          };
          if (v.ended) { finish('ended'); return; }
          v.requestVideoFrameCallback(step);
        });
        const q = v.getVideoPlaybackQuality ? v.getVideoPlaybackQuality() : null;
        return result + '|' + stopReason + '|' + (q ? q.totalVideoFrames + '/' + q.droppedVideoFrames : 'noq') + '|' + samples.join(',');
        """
        let measured = try await view.callAsyncJavaScript(script, contentWorld: .page) as? String
        CompanionMediaRouteHarness.attach("V2 beforePlay(paused,time,readyState)=\(autoplay ?? "nil")\nV2 \(measured ?? "nil")", name: "#1032 V2 HTML video", to: self)
        XCTAssertTrue(autoplay?.hasPrefix("true") == true, "V2: no autoplay before a user action")
        switch Self.validateV2Measurement(measured) {
        case .passed:
            break
        case .playRejected(let detail):
            // A hosted test can't make a real user gesture; report rather than assert continuity.
            XCTExpectFailure("V2: WebKit refused programmatic play under user-action policy: \(detail)") { XCTFail(detail) }
        case .failed(let reason):
            XCTFail(reason)
        }
    }
}
