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

    func testV2HTMLPreviewVideoContinuity() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("go-media-html-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        try await CompanionMediaSyntheticFixtures.steadyH264(frames: 120, bitRate: 250_000, to: file)
        let clip = try Data(contentsOf: file)
        let view = try await start("<!doctype html><body style=\"margin:0\"><video id=\"v\" playsinline muted preload=\"auto\" style=\"width:320px;height:192px\" src=\"data:video/mp4;base64,\(clip.base64EncodedString())\"></video></body>")
        let autoplay = try await view.evaluateJavaScript("(() => { const v = document.getElementById('v'); return [v.paused, v.currentTime, v.readyState].join(',') })()") as? String
        // Measures continuity by the frame-callback mediaTime and by reading each presented frame's index
        // bits through a canvas (falls back to timing only if the canvas is unreadable).
        let script = """
        const v = document.getElementById('v');
        let result = 'unstarted';
        try { await v.play(); result = 'playing'; } catch (e) { return 'play-rejected:' + e.name; }
        const c = document.createElement('canvas'); c.width = 160; c.height = 96; const g = c.getContext('2d', {willReadFrequently: true});
        const samples = [];
        await new Promise(done => {
          const step = (now, meta) => {
            let index = -1;
            try { g.drawImage(v, 0, 0, 160, 96); const d = g.getImageData(0, 24, 160, 1).data; index = 0;
              for (let b = 0; b < 7; b++) { const x = b * 22 + 11; index = (index << 1) | (d[x * 4] > 126 ? 1 : 0); } } catch (e) { index = -2; }
            samples.push([meta.mediaTime.toFixed(3), meta.presentedFrames, index].join(':'));
            if (samples.length < 60 && !v.ended) v.requestVideoFrameCallback(step); else done();
          };
          if (v.requestVideoFrameCallback) v.requestVideoFrameCallback(step); else { samples.push('no-rvfc'); done(); }
        });
        const q = v.getVideoPlaybackQuality ? v.getVideoPlaybackQuality() : null;
        return result + '|' + (q ? q.totalVideoFrames + '/' + q.droppedVideoFrames : 'noq') + '|' + samples.join(',');
        """
        let measured = try await view.callAsyncJavaScript(script, contentWorld: .page) as? String ?? "nil"
        CompanionMediaRouteHarness.attach("V2 beforePlay(paused,time,readyState)=\(autoplay ?? "nil")\nV2 \(measured)", name: "#1032 V2 HTML video", to: self)
        XCTAssertTrue(autoplay?.hasPrefix("true") == true, "V2: no autoplay before a user action")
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
