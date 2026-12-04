#if !DEBUG
import XCTest
import UIKit
import WebKit
@testable import ClubhouseGo

/// The host observes native socket counters during this isolated, positive-control-free measurement window.
/// This test never treats page markers as network proof and does not claim visibility into delegated DNS.
@MainActor final class CompanionHTMLReleaseEgressTests: XCTestCase {
    func testReleaseFixtureWindowForNativeProcessEgressObservation() async throws {
        XCTAssertTrue(CompanionHTMLPreviewPolicy.enabled)
        XCTAssertFalse(CompanionHTMLPreviewPolicy.remoteContentEnabled)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController(); window.rootViewController = controller
        window.frame = scene.coordinateSpace.bounds; window.makeKeyAndVisible()
        var reason: String?
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { reason = $0 })
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator)
        view.frame = controller.view.bounds; view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        controller.view.addSubview(view)
        defer { coordinator.retire(); view.removeFromSuperview(); window.isHidden = true; window.rootViewController = nil; previousKey?.makeKeyAndVisible() }
        coordinator.update(source: "<p>Native measurement warmup</p>", remote: false)
        try await waitForDocument(coordinator, differentFrom: nil)
        try await Task.sleep(for: .seconds(3)) // Let the external observer discover the actual owned WebKit processes.
        let names = ["a-cdn-chart", "b-web-font-image", "c-inline-report", "d-agent-dashboard", "escape-origin", "meta-refresh", "base-href", "nested-srcdoc", "data-navigation", "blob-navigation", "form-action", "dns-prefetch", "webrtc", "window-open-top"]
        var observations: [[String: Any]] = []
        let started = Date().timeIntervalSince1970
        for remote in [false, true] {
            for name in names {
                let source = try XCTUnwrap(CompanionHTMLTestFixtures.sources[name + ".html"])
                let previousURL = coordinator.document.url
                let fixtureStart = Date().timeIntervalSince1970
                coordinator.update(source: source, remote: remote)
                try await waitForDocument(coordinator, differentFrom: previousURL)
                try await Task.sleep(for: .seconds(2))
                XCTAssertNil(reason, name); XCTAssertFalse(coordinator.retired, name)
                XCTAssertEqual(view.url, coordinator.document.url, name)
                let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in
                    view.configuration.websiteDataStore.httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
                }
                XCTAssertTrue(cookies.isEmpty, name)
                let storage: [WKWebsiteDataRecord] = await withCheckedContinuation { continuation in
                    view.configuration.websiteDataStore.fetchDataRecords(ofTypes: [WKWebsiteDataTypeCookies, WKWebsiteDataTypeLocalStorage, WKWebsiteDataTypeSessionStorage, WKWebsiteDataTypeIndexedDBDatabases]) {
                        continuation.resume(returning: $0)
                    }
                }
                XCTAssertTrue(storage.isEmpty, "The opaque guest created native cookie/storage records: \(name)")
                observations.append(["fixture": name, "requestedRemote": remote, "effectiveRemote": false, "nativeStorageRecordCount": storage.count,
                                     "start": fixtureStart, "finish": Date().timeIntervalSince1970])
            }
        }
        let record: [String: Any] = ["start": started, "finish": Date().timeIntervalSince1970,
            "configuration": "Release", "fixtureWindows": observations,
            "limitations": "OS socket counters and controlled native traps must be assessed separately. No page marker proves network denial. Delegated DNS and between-sample sockets may be outside counter observation."]
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "Release native process measurement windows"; attachment.lifetime = .keepAlways; add(attachment)
    }
    private func waitForDocument(_ coordinator: CompanionHTMLSandbox.Coordinator, differentFrom previous: URL?) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while ContinuousClock.now < deadline {
            if coordinator.document.served && coordinator.document.url != previous { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTFail("The Release fixture did not reach the native document handler")
        throw URLError(.timedOut)
    }
}
#endif
