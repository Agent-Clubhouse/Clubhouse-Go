import SwiftUI
import SafariServices
import Network
import CryptoKit

/// Explicit full-view fallback. A loopback-only, UUID-scoped snapshot lets Safari read local HTML;
/// SFSafariViewController is outside the preview sandbox and has no app bridge.
struct CompanionHTMLFullViewButton: View {
    let source: String
    let partial: Bool
    @State private var session: CompanionHTMLFullViewSession?
    @State private var preparing = false
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Full view leaves the preview sandbox and may load remote content. It opens only this \(partial ? "partial " : "")snapshot.").font(.caption).foregroundStyle(.secondary)
            Button("Open in browser / full view", systemImage: "safari") {
                preparing = true
                Task {
                    defer { preparing = false }
                    do { session = try await CompanionHTMLFullViewSession.create(source) }
                    catch { self.error = "The browser snapshot couldn't be opened. Source remains available." }
                }
            }.disabled(preparing).accessibilityIdentifier("companion-html-full-view")
            if let error { Text(error).font(.caption).foregroundStyle(.secondary) }
        }
        .sheet(item: $session, onDismiss: { session?.close(); session = nil }) { session in
            CompanionHTMLSafari(url: session.url) {
                session.close(); self.session = nil
            }
        }
    }
}

private struct CompanionHTMLSafari: UIViewControllerRepresentable {
    let url: URL
    let done: @MainActor () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(done: done) }
    func makeUIViewController(context: Context) -> SFSafariViewController {
        let view = SFSafariViewController(url: url)
        view.delegate = context.coordinator; return view
    }
    func updateUIViewController(_ view: SFSafariViewController, context: Context) {}
    final class Coordinator: NSObject, SFSafariViewControllerDelegate {
        nonisolated deinit {}
        let done: @MainActor () -> Void
        init(done: @escaping @MainActor () -> Void) { self.done = done }
        func safariViewControllerDidFinish(_ controller: SFSafariViewController) { done() }
    }
}

@MainActor private final class CompanionHTMLFullViewSession: Identifiable {
    nonisolated deinit { listener.cancel(); copy.removeIfUnchanged() }
    let id = UUID()
    let url: URL
    let listener: NWListener
    let copy: CompanionHTMLTemporaryCopy
    private init(url: URL, listener: NWListener, copy: CompanionHTMLTemporaryCopy) { self.url = url; self.listener = listener; self.copy = copy }
    func close() { listener.cancel(); copy.removeIfUnchanged() }
    static func create(_ source: String) async throws -> CompanionHTMLFullViewSession {
        guard source.utf8.count <= CompanionHTMLPreviewPolicy.maximumSourceBytes else { throw CompanionStructuredPreviewError.limit }
        let data = Data(source.utf8)
        let copy = try CompanionHTMLTemporaryCopy.create(source)
        let identifier = UUID().uuidString
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        do {
            let port = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<NWEndpoint.Port, any Error>) in
                var resumed = false
                listener.stateUpdateHandler = { state in
                    guard !resumed else { return }
                    switch state {
                    case .ready: if let port = listener.port { resumed = true; continuation.resume(returning: port) }
                    case .failed(let error): resumed = true; continuation.resume(throwing: error)
                    case .cancelled: resumed = true; continuation.resume(throwing: URLError(.cancelled))
                    default: break
                    }
                }
                listener.newConnectionHandler = { connection in
                    connection.start(queue: .main)
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { bytes, _, _, _ in
                        let request = bytes.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                        let allowed = request.hasPrefix("GET /\(identifier) HTTP/1.")
                        let body = allowed ? data : Data()
                        let headers = "HTTP/1.1 \(allowed ? "200 OK" : "404 Not Found")\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
                        connection.send(content: Data(headers.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
                    }
                }
                listener.start(queue: .main)
            }
            return .init(url: URL(string: "http://127.0.0.1:\(port.rawValue)/\(identifier)")!, listener: listener, copy: copy)
        } catch { listener.cancel(); copy.removeIfUnchanged(); throw error }
    }
}
