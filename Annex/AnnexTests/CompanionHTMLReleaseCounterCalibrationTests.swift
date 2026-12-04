#if !DEBUG
import XCTest
import UIKit
import WebKit
@testable import ClubhouseGo

/// Deliberate TEST-TARGET-ONLY loopback traffic calibrates native OS observation on WebKit's broker process.
/// Never loads an author/hostile fixture without isolation, never contacts a real desktop or external host.
@MainActor final class CompanionHTMLReleaseCounterCalibrationTests: XCTestCase {
    func testFixedLoopbackPositiveControlForNativeWebKitCounters() async throws {
        let trap = try CompanionHTMLNetworkTrap(responseDelay: 2)
        try await trap.start(); defer { trap.close() }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = scene.coordinateSpace.bounds
        let controller = UIViewController(); window.rootViewController = controller; window.makeKeyAndVisible()
        let configuration = WKWebViewConfiguration(); configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController = WKUserContentController() // no app handlers or injected bridge
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        let view = WKWebView(frame: controller.view.bounds, configuration: configuration)
        controller.view.addSubview(view)
        defer { view.stopLoading(); view.removeFromSuperview(); window.isHidden = true; window.rootViewController = nil; previousKey?.makeKeyAndVisible() }
        let start = Date().timeIntervalSince1970
        view.loadHTMLString("""
        <meta name='viewport' content='width=device-width'><h1>Fixed native counter positive control</h1>
        <script>let count=0;const timer=setInterval(()=>{fetch('\(trap.http)/counter-control?i='+count,{cache:'no-store'}).catch(()=>{});if(++count>=24)clearInterval(timer)},250)</script>
        """, baseURL: nil)
        try await Task.sleep(for: .seconds(9))
        XCTAssertGreaterThanOrEqual(trap.snapshot.paths.filter { $0.hasPrefix("/counter-control") }.count, 3)
        let observation: [String: Any] = ["start": start, "finish": Date().timeIntervalSince1970,
            "intentionalNativeTCPConnections": trap.snapshot.tcpConnections, "intentionalHTTPRequests": trap.snapshot.paths.count,
            "role": "Fixed loopback-only positive control, deliberately separate from the production-denial fixture measurement. Host nettop must independently observe nonzero WebKit/Networking counters or that observer is inconclusive."]
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: observation, options: [.prettyPrinted, .sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "Release WebKit counter calibration window"; attachment.lifetime = .keepAlways; add(attachment)
    }
}
#endif
