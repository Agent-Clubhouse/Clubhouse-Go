import SwiftUI
import SafariServices
import Network
import CryptoKit
import OSLog

/// Explicit full-view fallback. A loopback-only, UUID-scoped snapshot lets Safari read local HTML;
/// SFSafariViewController is outside the preview sandbox and has no app bridge.
struct CompanionHTMLFullViewButton: View {
    let source: String
    let partial: Bool
    var willOpen: @MainActor () -> Void = {}
    @State private var session: CompanionHTMLFullViewSession?
    @State private var preparing = false
    @State private var error: String?
    @State private var diagnosticOwner = UUID()
    var body: some View {
        let _ = CompanionHTMLPresentationDiagnosis.event("button body owner=\(diagnosticOwner) session=\(session != nil) preparing=\(preparing)")
        VStack(alignment: .leading, spacing: 4) {
            Text("Full view leaves the preview sandbox and may load remote content. It opens only this \(partial ? "partial " : "")snapshot.").font(.caption).foregroundStyle(.secondary)
            Button("Open in browser (leaves the sandbox)", systemImage: "safari") {
                CompanionHTMLPresentationDiagnosis.event("button willOpen owner=\(diagnosticOwner)")
                willOpen()
                preparing = true
                Task {
                    defer { preparing = false }
                    do { session = try await CompanionHTMLFullViewSession.create(source); CompanionHTMLPresentationDiagnosis.event("session assigned owner=\(diagnosticOwner)") }
                    catch { self.error = "The browser snapshot couldn't be opened. Source remains available." }
                }
            }.disabled(preparing).accessibilityIdentifier("companion-html-full-view")
            if let error { Text(error).font(.caption).foregroundStyle(.secondary) }
        }
        .sheet(item: $session, onDismiss: { CompanionHTMLPresentationDiagnosis.event("Safari SwiftUI onDismiss owner=\(diagnosticOwner)"); session?.close(); session = nil }) { session in
            CompanionHTMLSafari(url: session.url) {
                CompanionHTMLPresentationDiagnosis.event("Safari done closure owner=\(diagnosticOwner)")
                session.close(); self.session = nil
            }
        }
        .onAppear { CompanionHTMLPresentationDiagnosis.event("button onAppear owner=\(diagnosticOwner)") }
        .onDisappear { CompanionHTMLPresentationDiagnosis.event("button onDisappear owner=\(diagnosticOwner)") }
    }
}

private struct CompanionHTMLSafari: UIViewControllerRepresentable {
    let url: URL
    let done: @MainActor () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(done: done) }
    func makeUIViewController(context: Context) -> SFSafariViewController {
        let view = SFSafariViewController(url: url)
        view.delegate = context.coordinator; CompanionHTMLPresentationDiagnosis.event("Safari make", controller: view); return view
    }
    func updateUIViewController(_ view: SFSafariViewController, context: Context) {
        CompanionHTMLPresentationDiagnosis.event("Safari update", controller: view)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak view] in CompanionHTMLPresentationDiagnosis.event("Safari after presentation", controller: view) }
    }
    @MainActor final class Coordinator: NSObject, SFSafariViewControllerDelegate {
        let done: @MainActor () -> Void
        init(done: @escaping @MainActor () -> Void) { self.done = done }
        func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
            CompanionHTMLPresentationDiagnosis.event("Safari delegate didFinish BEFORE done", controller: controller)
            done()
            CompanionHTMLPresentationDiagnosis.event("Safari delegate didFinish AFTER done", controller: controller)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { CompanionHTMLPresentationDiagnosis.event("Safari one second after close") }
        }
    }
}

/// No directory server: only one admitted UUID path, at most four connections and 32 requests for ten minutes.
@MainActor private final class CompanionHTMLFullViewSession: Identifiable {
    nonisolated deinit { listener.stateUpdateHandler = nil; listener.newConnectionHandler = nil; listener.cancel(); connections.close(); copy.removeIfUnchanged() }
    let id = UUID()
    let url: URL
    let listener: NWListener
    let copy: CompanionHTMLTemporaryCopy
    let connections: FullViewConnections
    private init(url: URL, listener: NWListener, copy: CompanionHTMLTemporaryCopy, connections: FullViewConnections) {
        self.url = url; self.listener = listener; self.copy = copy; self.connections = connections
    }
    func close() { listener.stateUpdateHandler = nil; listener.newConnectionHandler = nil; listener.cancel(); connections.close(); copy.removeIfUnchanged() }
    static func create(_ source: String) async throws -> CompanionHTMLFullViewSession {
        guard source.utf8.count <= CompanionHTMLPreviewPolicy.maximumSourceBytes else { throw CompanionStructuredPreviewError.limit }
        let data = Data(source.utf8)
        let copy = try await Task.detached(priority: .utility) { try CompanionHTMLTemporaryCopy.create(source) }.value
        let identifier = UUID().uuidString
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let connections = FullViewConnections()
        do {
            let port = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<NWEndpoint.Port, any Error>) in
                let ready = FullViewReady(continuation)
                listener.stateUpdateHandler = { [weak listener] state in
                    switch state {
                    case .ready:
                        if let port = listener?.port { _ = ready.finish(.success(port)); listener?.stateUpdateHandler = nil }
                    case .failed(let error): _ = ready.finish(.failure(error)); listener?.stateUpdateHandler = nil
                    case .cancelled: _ = ready.finish(.failure(URLError(.cancelled))); listener?.stateUpdateHandler = nil
                    default: break
                    }
                }
                listener.newConnectionHandler = { connection in
                    guard let token = connections.admit(connection) else { connection.cancel(); return }
                    connection.start(queue: .main)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { connections.finish(token) }
                    func receive(_ pending: Data) {
                        guard pending.count < 4096 else { connections.finish(token); return }
                        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096 - pending.count) { bytes, _, complete, error in
                            let request = pending + (bytes ?? Data())
                            guard error == nil, !request.isEmpty else { connections.finish(token); return }
                            guard let raw = String(data: request, encoding: .utf8), raw.contains("\r\n\r\n") else {
                                if complete { connections.finish(token) } else { receive(request) }; return
                            }
                            let first = raw.components(separatedBy: "\r\n").first ?? ""
                            let allowed = first == "GET /\(identifier) HTTP/1.1" || first == "GET /\(identifier) HTTP/1.0"
                            let body = allowed ? data : Data()
                            let headers = "HTTP/1.1 \(allowed ? "200 OK" : "404 Not Found")\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
                            connection.send(content: Data(headers.utf8) + body, completion: .contentProcessed { _ in connections.finish(token) })
                        }
                    }
                    receive(Data())
                }
                listener.start(queue: .main)
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak listener] in
                    if ready.finish(.failure(URLError(.timedOut))) { listener?.cancel() }
                }
            }
            let session = CompanionHTMLFullViewSession(url: URL(string: "http://127.0.0.1:\(port.rawValue)/\(identifier)")!, listener: listener, copy: copy, connections: connections)
            DispatchQueue.main.asyncAfter(deadline: .now() + 600) { [weak session] in session?.close() }
            return session
        } catch { listener.stateUpdateHandler = nil; listener.newConnectionHandler = nil; listener.cancel(); connections.close(); copy.removeIfUnchanged(); throw error }
    }
}

nonisolated private final class FullViewReady: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<NWEndpoint.Port, any Error>?
    init(_ continuation: CheckedContinuation<NWEndpoint.Port, any Error>) { self.continuation = continuation }
    @discardableResult func finish(_ result: Result<NWEndpoint.Port, any Error>) -> Bool {
        let value = lock.withLock { let value = continuation; continuation = nil; return value }
        value?.resume(with: result); return value != nil
    }
}
nonisolated private final class FullViewConnections: @unchecked Sendable {
    private let lock = NSLock()
    private var active: [UUID: NWConnection] = [:]
    private var requests = 0
    private var closed = false
    func admit(_ connection: NWConnection) -> UUID? {
        lock.withLock {
            guard !closed, active.count < 4, requests < 32 else { return nil }
            requests += 1; let id = UUID(); active[id] = connection; return id
        }
    }
    func finish(_ id: UUID) { lock.withLock { active.removeValue(forKey: id) }?.cancel() }
    func close() {
        let values = lock.withLock { closed = true; let values = Array(active.values); active.removeAll(); return values }
        values.forEach { $0.cancel() }
    }
}

/// Temporary diagnosis only: native identities/lifecycles, never document bytes, paths or URLs.
@MainActor enum CompanionHTMLPresentationDiagnosis {
    private static let logger = Logger(subsystem: "com.Agent-Clubhouse.Go", category: "HTMLPresentationDiagnosis")
    private static func tag(_ controller: UIViewController?) -> String {
        guard let controller else { return "nil" }
        return String(String(describing: type(of: controller)).prefix(100)) + "@" + String(describing: ObjectIdentifier(controller))
    }
    static func event(_ message: String, controller: UIViewController? = nil) {
        var lines = [message]
        if let controller {
            let pc = controller.presentationController
            lines.append("controller=\(tag(controller)) parent=\(tag(controller.parent)) presenting=\(tag(controller.presentingViewController)) presented=\(tag(controller.presentedViewController)) disappearing=\(controller.isBeingDismissed) pc=\(String(describing: pc.map { type(of: $0) })) pcDelegate=\(String(describing: pc?.delegate.map { type(of: $0) }))")
        }
        func walk(_ view: UIViewController, _ depth: Int) {
            guard depth < 6 else { return }
            lines.append("depth=\(depth) \(tag(view)) presenting=\(tag(view.presentingViewController)) presented=\(tag(view.presentedViewController)) dismissing=\(view.isBeingDismissed)")
            if let presented = view.presentedViewController { walk(presented, depth + 1) }
            for child in view.children.prefix(4) { walk(child, depth + 1) }
        }
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            if let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController { walk(root, 0) }
        }
        let line = lines.joined(separator: " | ")
        logger.notice("HTML_PRESENTATION_DIAGNOSTIC \(line, privacy: .public)")
    }
}
