import SwiftUI
import SafariServices
import Network
import CryptoKit

/// Explicit full-view fallback. A loopback-only, UUID-scoped snapshot lets Safari read local HTML;
/// SFSafariViewController is outside the preview sandbox and has no app bridge.
struct CompanionHTMLFullViewButton: View {
    let source: String
    let partial: Bool
    var willOpen: @MainActor () -> Void = {}
    @State private var session: CompanionHTMLFullViewSession?
    @State private var preparing = false
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Full view leaves the preview sandbox and may load remote content. It opens only this \(partial ? "partial " : "")snapshot.").font(.caption).foregroundStyle(.secondary)
            Button("Open in browser (leaves the sandbox)", systemImage: "safari") {
                willOpen()
                preparing = true
                Task {
                    defer { preparing = false }
                    do { session = try await CompanionHTMLFullViewSession.create(source) }
                    catch { self.error = "The browser snapshot couldn't be opened. Source remains available." }
                }
            }.disabled(preparing).accessibilityIdentifier("companion-html-full-view")
            if let error { Text(error).font(.caption).foregroundStyle(.secondary) }
        }
        .background {
            if let session {
                CompanionHTMLSafari(url: session.url, done: {
                    session.close(); self.session = nil
                }, failed: {
                    session.close(); self.session = nil
                    error = "The browser couldn't be opened. Source remains available."
                })
                .frame(width: 0, height: 0).accessibilityHidden(true)
            }
        }
    }
}

/// UIKit owns the browser modal directly. Embedding Safari inside another SwiftUI sheet lets
/// Safari's automatic Done dismissal and the item-binding dismissal also remove the file sheet.
private struct CompanionHTMLSafari: UIViewControllerRepresentable {
    let url: URL
    let done: @MainActor () -> Void
    let failed: @MainActor () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(done: done, failed: failed) }
    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }
    func updateUIViewController(_ anchor: UIViewController, context: Context) {
        context.coordinator.present(url, from: anchor)
    }
    static func dismantleUIViewController(_ anchor: UIViewController, coordinator: Coordinator) { coordinator.close() }
    @MainActor final class Coordinator: NSObject, SFSafariViewControllerDelegate, UIAdaptivePresentationControllerDelegate {
        let done: @MainActor () -> Void
        let failed: @MainActor () -> Void
        private weak var safari: SFSafariViewController?
        private var presentation: Task<Void, Never>?
        private var finished = false
        init(done: @escaping @MainActor () -> Void, failed: @escaping @MainActor () -> Void) {
            self.done = done; self.failed = failed
        }
        func present(_ url: URL, from anchor: UIViewController) {
            guard !finished, safari == nil, presentation == nil else { return }
            presentation = Task { [weak self, weak anchor] in
                // The invisible anchor must first join its own window; never choose another scene's presenter.
                for _ in 0..<40 {
                    guard !Task.isCancelled, let self, !self.finished, let anchor else { return }
                    if let root = anchor.viewIfLoaded?.window?.rootViewController {
                        var presenter = root
                        while let next = presenter.presentedViewController, !next.isBeingDismissed { presenter = next }
                        if presenter.presentedViewController == nil, !presenter.isBeingDismissed, !presenter.isBeingPresented {
                            let browser = SFSafariViewController(url: url)
                            browser.modalPresentationStyle = .pageSheet
                            browser.delegate = self
                            self.safari = browser
                            browser.presentationController?.delegate = self
                            presenter.present(browser, animated: true) { [weak self, weak browser] in
                                browser?.presentationController?.delegate = self
                            }
                            self.presentation = nil
                            return
                        }
                    }
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return } // poll: UIKit doesn't report a presenter becoming free
                }
                guard let self, !self.finished else { return }
                self.finished = true; self.presentation = nil; self.failed()
            }
        }
        func safariViewControllerDidFinish(_ controller: SFSafariViewController) { finish() }
        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) { finish() }
        private func finish() { guard !finished else { return }; finished = true; done() }
        func close() {
            let abandoned = !finished
            finished = true; presentation?.cancel(); presentation = nil
            safari?.delegate = nil; safari?.presentationController?.delegate = nil
            // Native Done and interactive dismissal already dismiss Safari. Their finish() path
            // only cleans the session; never send another dismiss when dismantling that anchor.
            if abandoned, let safari, safari.presentingViewController != nil, !safari.isBeingDismissed {
                safari.dismiss(animated: false)
            }
            safari = nil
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
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { connections.finish(token) } // GCD: Network callback, no actor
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
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak listener] in // GCD: inside a continuation, no actor
                    if ready.finish(.failure(URLError(.timedOut))) { listener?.cancel() }
                }
            }
            let session = CompanionHTMLFullViewSession(url: URL(string: "http://127.0.0.1:\(port.rawValue)/\(identifier)")!, listener: listener, copy: copy, connections: connections)
            DispatchQueue.main.asyncAfter(deadline: .now() + 600) { [weak session] in session?.close() } // GCD: awake time only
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
