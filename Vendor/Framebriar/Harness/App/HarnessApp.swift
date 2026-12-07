import CryptoKit
import Framebriar
@testable import FramebriarUI
import ImageIO
import notify
import ObjectiveC
import SwiftUI
import UIKit

/// Test fixture only. In-memory stores and a fake transport: it opens no socket and has no real invitation.
/// Launch arguments: --callback (route through `onFeedbackShake`), --offline, --not-enrolled, --no-capture,
/// --passthrough-window (a non-key overlay like a host's PassthroughWindow), --model-off (the model's
/// default report diagnostics mode), --override-on (the first composer passes `.on`), --reenroll-after-open,
/// --tall-image (the composer gets a very tall screenshot instead of the capture), --square-image N (a small N-pixel square instead), --fail-first-save (the first
/// report save throws and writes nothing), --slow-first-save (the first report save takes 6 seconds), --loading-image (the
/// composer opens as if a picked image is still loading), --unavailable-secure (the composer is told a secure field stopped capture).
/// The `open-editor` button presents the editor with no composer, as a host's own composer would.
@MainActor @Observable final class Counters {
    static let shared = Counters()
    var chain = 0
    var perform = 0
    var captures = 0
    var notEnrolled = 0
    var probe = 0
    /// The last capture a shake delivered, and the image bytes the service last received, to compare exactly.
    var captureSHA = "none"
    var deliveredSHA = "none"
    var captureBlack = 0
    var deliveredBlack = 0
    var deliveredInks = ""
    var reportsPosted = 0
    var reportsWithMedia = 0
    var attachmentProbe = "0 none"
    var attachmentProbes = 0
}

func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
/// How many pixels are exactly black, which is how a redaction shows in the delivered bytes.
func blackPixels(_ png: Data) -> Int {
    guard let source = CGImageSourceCreateWithData(png as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return -1 }
    let width = image.width, height = image.height
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    bytes.withUnsafeMutableBytes { raw in
        CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?
            .draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return stride(from: 0, to: bytes.count, by: 4).reduce(0) { $0 + (bytes[$1] == 0 && bytes[$1 + 1] == 0 && bytes[$1 + 2] == 0 ? 1 : 0) }
}
/// Which ink colors are exactly present in the delivered bytes, in the order red, yellow, blue, white.
func inksPresent(_ png: Data) -> String {
    guard let source = CGImageSourceCreateWithData(png as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return "" }
    let width = image.width, height = image.height
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    bytes.withUnsafeMutableBytes { raw in
        CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?
            .draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    var found = Set<ScreenshotInk>()
    for i in stride(from: 0, to: bytes.count, by: 4) {
        for ink in ScreenshotInk.allCases where ink.rgb == (bytes[i], bytes[i + 1], bytes[i + 2]) { found.insert(ink) }
    }
    return ScreenshotInk.allCases.filter(found.contains).map { "\($0)" }.joined(separator: " ")
}

final class MemoryEnrollment: EnrollmentStore, @unchecked Sendable {
    private let lock = NSLock(); private var record = EnrollmentRecord()
    func load(scope: String) throws -> EnrollmentRecord { lock.withLock { record } }
    func save(_ record: EnrollmentRecord, scope: String) throws { lock.withLock { self.record = record } }
}
final class MemoryQueue: FeedbackStore, @unchecked Sendable {
    private let lock = NSLock(); private var items: [QueuedFeedback] = []; private var failNext = false; private var slowNext = false
    func failNextSave() { lock.withLock { failNext = true } }
    func slowNextSave() { lock.withLock { slowNext = true } }
    func load(scope: String) throws -> [QueuedFeedback] { lock.withLock { items } }
    func save(_ items: [QueuedFeedback], scope: String) throws {
        if lock.withLock({ let slow = slowNext; slowNext = false; return slow }) { Thread.sleep(forTimeInterval: 6) }
        try lock.withLock {
            if failNext { failNext = false; throw FramebriarError.storage }
            self.items = items
        }
    }
}
final class FakeTransport: HTTPTransport, @unchecked Sendable {
    let offline: Bool
    init(offline: Bool) { self.offline = offline }
    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let reply: [String: Any]
        if request.url!.path.hasSuffix("/v1/access/redeem") {
            let f = ISO8601DateFormatter()
            reply = ["v": 1, "scopeVersion": 2, "gameId": "harness", "token": String(repeating: "b", count: 43), "refreshToken": String(repeating: "r", count: 43),
                     "expiresAt": f.string(from: Date() + 3600), "refreshExpiresAt": f.string(from: Date() + 86400)]
        } else {
            if offline { throw FramebriarError.network }
            if request.url!.path.hasSuffix("/media") {
                let png = request.httpBody ?? Data(), digest = sha(png), black = blackPixels(png), inks = inksPresent(png)
                await MainActor.run { Counters.shared.deliveredSHA = digest; Counters.shared.deliveredBlack = black; Counters.shared.deliveredInks = inks }
                reply = ["id": request.url!.deletingLastPathComponent().lastPathComponent, "status": "ready", "gameId": "harness"]
            } else {
                let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
                let pending = body?["media"] is [String: Any]
                await MainActor.run { Counters.shared.reportsPosted += 1; if pending { Counters.shared.reportsWithMedia += 1 } }
                reply = ["id": body?["id"] ?? "", "status": pending ? "pending" : "ready", "gameId": "harness", "ticket": String(repeating: "t", count: 43)]
            }
        }
        return HTTPResponse(status: 200, body: try JSONSerialization.data(withJSONObject: reply))
    }
}

@MainActor func makeHarnessModel(offline: Bool, enrolled: Bool, reportDiagnostics: FeedbackReportDiagnostics = .on) async throws -> FeedbackModel {
    let config = try Configuration(gameID: "harness", endpoint: URL(string: "https://harness.invalid/api")!)
    let queue = MemoryQueue()
    let client = try Client(configuration: config, transport: FakeTransport(offline: offline), enrollmentStore: MemoryEnrollment(), feedbackStore: queue)
    await client.resume()
    if enrolled { try await client.connect(invitation: String(repeating: "i", count: 43)) }
    if ProcessInfo.processInfo.arguments.contains("--fail-first-save") { queue.failNextSave() }
    if ProcessInfo.processInfo.arguments.contains("--slow-first-save") { queue.slowNextSave() }
    let model = FeedbackModel(client: client, diagnosticsProvider: {
        FeedbackDiagnostics(windowStart: Date() - 60, windowEnd: Date(), entries: [
            .init(at: Date() - 2, level: .warn, ns: "transport", event: "connect.failed", attrs: ["failure": "timeout", "attempt": 1]),
            .init(at: Date() - 1, level: .error, ns: "transport", event: "socket.closed", attrs: ["closeCode": 1006])
        ])
    }, reportDiagnostics: reportDiagnostics)
    await model.update()
    return model
}

/// Counts `motionEnded` where the chain reaches UIApplication, past every window, so a test can tell
/// "the event was delivered and the chain continued" from "the composer opened".
enum ChainProbe {
    static let installed: Void = {
        let selector = #selector(UIResponder.motionEnded(_:with:))
        let method = class_getInstanceMethod(UIApplication.self, selector)!
        typealias Fn = @convention(c) (AnyObject, Selector, UIEvent.EventSubtype, UIEvent?) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        let block: @convention(block) (AnyObject, UIEvent.EventSubtype, UIEvent?) -> Void = { object, motion, event in
            MainActor.assumeIsolated { Counters.shared.chain += 1 }
            original(object, selector, motion, event)
        }
        let implementation = imp_implementationWithBlock(block)
        if !class_addMethod(UIApplication.self, selector, implementation, method_getTypeEncoding(method)) { method_setImplementation(method, implementation) }
    }()
}

/// What VoiceOver and Switch Control call, which XCUITest can't: it only taps coordinates. A UI test posts one of these
/// notifications, and the app finds the element in its own accessibility tree. XCUITest's queries keep the tree built.
enum AccessibilityProbe {
    static let installed: Void = {
        var token: Int32 = 0
        notify_register_dispatch("dev.framebriar.harness.activate-attachment", &token, .main) { _ in
            MainActor.assumeIsolated { _ = attachment()?.accessibilityActivate() }
        }
        // What the row really exposes, for a test to read: a guard in the action would hide one that shouldn't exist.
        notify_register_dispatch("dev.framebriar.harness.inspect-attachment", &token, .main) { _ in
            MainActor.assumeIsolated {
                Counters.shared.attachmentProbes += 1
                let found = attachment()
                let state = found.map { "found \($0.accessibilityTraits.contains(.button) ? "button" : "plain") actions:\(($0.accessibilityCustomActions ?? []).map(\.name).joined(separator: ","))" } ?? "missing"
                Counters.shared.attachmentProbe = "\(Counters.shared.attachmentProbes) \(state)"
            }
        }
        notify_register_dispatch("dev.framebriar.harness.named-action-attachment", &token, .main) { _ in
            MainActor.assumeIsolated {
                guard let action = attachment()?.accessibilityCustomActions?.first(where: { $0.name == "Zoom and mark up" }) else { return }
                _ = action.actionHandler?(action)
            }
        }
    }()
    @MainActor private static func attachment() -> NSObject? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).lazy.compactMap { find(in: $0) }.first
    }
    @MainActor private static func find(in root: NSObject) -> NSObject? {
        if root.accessibilityLabel == "Attached screenshot" { return root }
        for child in root.accessibilityElements ?? [] {
            if let child = child as? NSObject, let found = find(in: child) { return found }
        }
        for subview in (root as? UIView)?.subviews ?? [] {
            if let found = find(in: subview) { return found }
        }
        return nil
    }
}

/// A non-key overlay window, overriding the same things as Clubhouse Go's PassthroughWindow.
final class PassthroughWindow: UIWindow {
    override var canBecomeKey: Bool { false }
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }
}

/// A host responder with its own `motionEnded`, which must still run.
final class ResponderProbe: UIView {
    override var canBecomeFirstResponder: Bool { true }
    override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        Counters.shared.probe += 1
        super.motionEnded(motion, with: event)
    }
}
struct ResponderProbeView: UIViewRepresentable {
    let claim: Bool
    func makeUIView(context: Context) -> ResponderProbe { ResponderProbe() }
    func updateUIView(_ view: ResponderProbe, context: Context) {
        if claim, !view.isFirstResponder { view.becomeFirstResponder() } else if !claim, view.isFirstResponder { view.resignFirstResponder() }
    }
}

struct CounterStrip: View {
    @State private var counters = Counters.shared
    var body: some View {
        VStack(alignment: .leading) {
            Text("\(counters.chain)").accessibilityIdentifier("count-chain")
            Text("\(counters.perform)").accessibilityIdentifier("count-perform")
            Text("\(counters.captures)").accessibilityIdentifier("count-capture")
            Text("\(counters.notEnrolled)").accessibilityIdentifier("count-not-enrolled")
            Text("\(counters.probe)").accessibilityIdentifier("count-probe")
            Text(counters.captureSHA).accessibilityIdentifier("capture-sha")
            Text(counters.deliveredSHA).accessibilityIdentifier("delivered-sha")
            Text(verbatim: "\(counters.captureBlack)").accessibilityIdentifier("capture-black")
            Text(verbatim: "\(counters.deliveredBlack)").accessibilityIdentifier("delivered-black")
            Text(verbatim: counters.deliveredInks).accessibilityIdentifier("delivered-inks")
            Text(verbatim: "\(counters.reportsPosted)").accessibilityIdentifier("reports-posted")
            Text(verbatim: "\(counters.reportsWithMedia)").accessibilityIdentifier("reports-with-media")
            Text(verbatim: counters.attachmentProbe).accessibilityIdentifier("attachment-probe")
        }.font(.caption2)
    }
}

struct SheetContent: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @FocusState private var focused: Bool
    var body: some View {
        NavigationStack {
            Form {
                CounterStrip()
                TextField("Sheet field", text: $text).focused($focused).accessibilityIdentifier("sheet-field")
                Button("Resign sheet field") { focused = false }.accessibilityIdentifier("sheet-resign")
                Button("Close sheet") { dismiss() }.accessibilityIdentifier("close-sheet")
            }.navigationTitle("Host sheet")
        }
    }
}

struct RootView: View {
    let model: FeedbackModel
    let callback: Bool
    let capture: Bool
    @State private var plain = ""
    @State private var secure = ""
    @State private var showSheet = false
    @State private var showEditor = false
    @State private var claim = false
    @State private var presenter = HostPresenter()
    @FocusState private var focus: Field?
    enum Field { case plain, secure }

    var body: some View {
        let base = Form {
            CounterStrip()
            TextField("Plain field", text: $plain).focused($focus, equals: .plain).accessibilityIdentifier("field-plain")
            SecureField("Secure field", text: $secure).focused($focus, equals: .secure).accessibilityIdentifier("field-secure")
            Button("Resign") { focus = nil }.accessibilityIdentifier("resign")
            Button("Open sheet") { showSheet = true }.accessibilityIdentifier("open-sheet")
            Button("Toggle responder") { claim.toggle() }.accessibilityIdentifier("toggle-responder")
            Button("Open editor") { showEditor = true }.accessibilityIdentifier("open-editor")
            if UIDevice.current.userInterfaceIdiom == .pad {
                Button("New scene") { UIApplication.shared.requestSceneSessionActivation(nil, userActivity: nil, options: nil) }.accessibilityIdentifier("new-scene")
            }
            ResponderProbeView(claim: claim).frame(width: 1, height: 1)
            Text("\(UIApplication.shared.connectedScenes.count)").accessibilityIdentifier("scene-count")
            Text(model.isComposerOpen ? "open" : "closed").accessibilityIdentifier("composer-state")
        }
        .sheet(isPresented: $showSheet) { SheetContent() }
        .fullScreenCover(isPresented: $showEditor) {
            if let png = tallImage() {
                FeedbackScreenshotEditor(png: png, onDone: { _ in showEditor = false }, onCancel: { showEditor = false })
                    .modifier(FixtureHostStyle())
                    .preferredColorScheme(ProcessInfo.processInfo.arguments.contains("--editor-dark") ? .dark : ProcessInfo.processInfo.arguments.contains("--editor-light") ? .light : nil)
                    .onAppear {
                        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
                            for window in scene.windows {
                                window.traitOverrides.accessibilityContrast = ProcessInfo.processInfo.arguments.contains("--editor-high-contrast") ? .high : .normal
                            }
                        }
                    }
            }
        }
        return Group {
            if ProcessInfo.processInfo.arguments.contains("--no-sdk") {
                base // control: no SDK shake code at all, to compare the system's own behavior
            } else if callback {
                base.onFeedbackShake(model: model, enabled: true, captureScreen: capture, onNotEnrolled: { Counters.shared.notEnrolled += 1 }) { event in
                    Counters.shared.perform += 1
                    if let png = event.screenshotPNG {
                        Counters.shared.captures += 1
                        Counters.shared.captureSHA = sha(png); Counters.shared.captureBlack = blackPixels(png)
                    }
                    presenter.present(model: model, event: event)
                }
            } else {
                base.shakeToOpenFeedback(model: model, enabled: true, captureScreen: capture)
            }
        }
    }
}

/// What a host can set around the SDK's screens. `--editor-black-tint` is the hostile case. `--host-theme` is a
/// themed app, which sets its own tint and text color (as Clubhouse Go does); the colors here are made up.
struct FixtureHostStyle: ViewModifier {
    func body(content: Content) -> some View {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--host-theme") {
            content.tint(Color.purple).foregroundStyle(Color.orange)
        } else {
            content.tint(arguments.contains("--editor-black-tint") ? Color.black : nil)
        }
    }
}

/// A long scrolling capture, in light gray.
@MainActor func tallImage() -> Data? {
    guard let context = CGContext(data: nil, width: 1170, height: 8000, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
    context.setFillColor(CGColor(srgbRed: 0.9, green: 0.9, blue: 0.9, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 1170, height: 8000))
    return context.makeImage().flatMap { ShakeScreenshot.encodePNG($0) }
}

/// A small square with a checker pattern, to test zoom on an image smaller than the screen. Side from `--square-image N`.
@MainActor func squareImage(side: Int) -> Data? {
    guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
    context.setFillColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 0.9, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: side, height: side))
    context.setFillColor(CGColor(srgbRed: 0.95, green: 0.8, blue: 0.2, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: side / 2, height: side / 2))
    return context.makeImage().flatMap { ShakeScreenshot.encodePNG($0) }
}
func squareImageSide() -> Int? {
    let arguments = ProcessInfo.processInfo.arguments
    return arguments.firstIndex(of: "--square-image").flatMap { arguments.indices.contains($0 + 1) ? Int(arguments[$0 + 1]) : nil }
}

/// The way a host routes a shake to its own presenter: from `event.window`, reusing `event.screenshotPNG`.
@MainActor final class HostPresenter {
    private var overrideOn = ProcessInfo.processInfo.arguments.contains("--override-on")
    func present(model: FeedbackModel, event: FeedbackShakeEvent) {
        let reportDiagnostics: FeedbackReportDiagnostics? = overrideOn ? .on : nil
        overrideOn = false
        var top = event.window.rootViewController
        while let next = top?.presentedViewController { top = next }
        let view = FeedbackView(model: model, initialScreenshotPNG: ProcessInfo.processInfo.arguments.contains("--tall-image") ? tallImage() : squareImageSide().flatMap(squareImage) ?? event.screenshotPNG, onClose: { [weak top] in top?.dismiss(animated: true) }, reportDiagnostics: reportDiagnostics,
                                screenshotUnavailable: ProcessInfo.processInfo.arguments.contains("--unavailable-secure") ? .secureField : event.screenshotUnavailable)
        let host = UIHostingController(rootView: NavigationStack {
            if ProcessInfo.processInfo.arguments.contains("--loading-image") { view.preparingImage() } else { view }
        }.modifier(FixtureHostStyle()))
        if ProcessInfo.processInfo.arguments.contains("--editor-dark") { host.overrideUserInterfaceStyle = .dark }
        if ProcessInfo.processInfo.arguments.contains("--editor-light") { host.overrideUserInterfaceStyle = .light }
        top?.present(host, animated: true)
        if ProcessInfo.processInfo.arguments.contains("--reenroll-after-open") {
            Task {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                try? await model.client.connect(invitation: String(repeating: "j", count: 43))
            }
        }
    }
}

@main struct HarnessApp: App {
    @State private var model: FeedbackModel?
    @State private var overlay: PassthroughWindow?
    private let arguments = ProcessInfo.processInfo.arguments
    var body: some Scene {
        WindowGroup {
            Group {
                if let model {
                    RootView(model: model, callback: arguments.contains("--callback"), capture: !arguments.contains("--no-capture"))
                } else { ProgressView() }
            }
            .task {
                _ = ChainProbe.installed
                _ = AccessibilityProbe.installed
                if model == nil {
                    model = try? await makeHarnessModel(offline: arguments.contains("--offline"), enrolled: !arguments.contains("--not-enrolled"),
                                                     reportDiagnostics: arguments.contains("--model-off") ? .off : .on)
                }
                if arguments.contains("--passthrough-window"), overlay == nil,
                   let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
                    let window = PassthroughWindow(windowScene: scene)
                    window.windowLevel = .alert; window.isHidden = false; window.rootViewController = UIViewController()
                    window.rootViewController?.view.isUserInteractionEnabled = false
                    overlay = window
                }
            }
        }
    }
}
