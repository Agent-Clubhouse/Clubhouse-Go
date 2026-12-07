#if PRIVATE_HTML_DIAGNOSIS
import UIKit
import WebKit
import OSLog

@MainActor enum CompanionHTMLTouchTrace {
    static let logger = Logger(subsystem: "local.html-diagnosis", category: "layout")
    static var tracked = Set<ObjectIdentifier>()
    static var observations: [NSKeyValueObservation] = []
    static var lastOffsetLog = Date.distantPast
    static func record(_ event: String, _ web: WKWebView, changed: Bool = false) {
        guard tracked.contains(ObjectIdentifier(web)) else { return }
        let s = web.scrollView
        if event == "offset", Date().timeIntervalSince(lastOffsetLog) < 0.1 { return }
        if event == "offset" { lastOffsetLog = Date() }
        let name = ProcessInfo.processInfo.environment["GO_HTML_DIAG_CASE"] ?? "unlabelled"
        let line = "TOUCH_LAYOUT t=\(Date().timeIntervalSince1970) case=\(name) event=\(event) view=\(ObjectIdentifier(web).hashValue) bounds=\(web.bounds.width),\(web.bounds.height) content=\(s.contentSize.width),\(s.contentSize.height) offset=\(s.contentOffset.x),\(s.contentOffset.y) zoom=\(s.zoomScale) dragging=\(s.isDragging) decelerating=\(s.isDecelerating) loading=\(web.isLoading) changed=\(changed)"
        logger.notice("\(line, privacy: .public)")
    }
    static func install(_ web: WKWebView) {
        tracked.insert(ObjectIdentifier(web))
        record("make", web)
        observations.append(web.observe(\.bounds, options: [.new]) { [weak web] _, _ in
            MainActor.assumeIsolated { if let web { record("bounds", web) } }
        })
        observations.append(web.scrollView.observe(\.contentSize, options: [.new]) { [weak web] _, _ in
            MainActor.assumeIsolated { if let web { record("contentSize", web) } }
        })
        observations.append(web.scrollView.observe(\.contentOffset, options: [.new]) { [weak web] _, _ in
            MainActor.assumeIsolated { if let web { record("offset", web) } }
        })
    }
}
#endif
