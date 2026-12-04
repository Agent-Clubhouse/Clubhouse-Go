import Foundation
import Network

/// Test-only native TCP/UDP observations. A quiet HTTP trap is not evidence of quiet DNS.
/// Everything binds to loopback, serves synthetic bytes, and closes within the test lifetime.
nonisolated final class CompanionHTMLNetworkTrap: @unchecked Sendable {
    struct Snapshot { let paths: [String]; let tcpConnections: Int; let datagrams: Int }
    private let responseDelay: TimeInterval
    private let tcp: NWListener
    private let udp: NWListener
    private let queue = DispatchQueue(label: "companion-html-test-trap")
    private let lock = NSLock()
    private var readyCount = 0
    private var failure: Error?
    private var paths: [String] = []
    private var datagrams = 0
    private var tcpConnections = 0
    private var connections: [UUID: NWConnection] = [:]
    private var closed = false
    var http: String { "http://127.0.0.1:\(tcp.port!.rawValue)" }
    var socket: String { "ws://127.0.0.1:\(tcp.port!.rawValue)" }
    var stun: String { "stun:127.0.0.1:\(udp.port!.rawValue)" }
    var udpPort: NWEndpoint.Port { udp.port! }
    var snapshot: Snapshot { lock.withLock { .init(paths: paths, tcpConnections: tcpConnections, datagrams: datagrams) } }

    init(responseDelay: TimeInterval = 0) throws {
        precondition((0...2).contains(responseDelay))
        self.responseDelay = responseDelay
        let stream = NWParameters.tcp
        stream.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        tcp = try NWListener(using: stream)
        let packet = NWParameters.udp
        packet.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        udp = try NWListener(using: packet)
    }
    func start() async throws {
        for listener in [tcp, udp] {
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                self.lock.withLock {
                    if case .ready = state { self.readyCount += 1 }
                    if case .failed(let error) = state { self.failure = error }
                }
            }
        }
        tcp.newConnectionHandler = { [weak self] in self?.accept($0, datagram: false) }
        udp.newConnectionHandler = { [weak self] in self?.accept($0, datagram: true) }
        tcp.start(queue: queue); udp.start(queue: queue)
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            let state = lock.withLock { (readyCount, failure) }
            if let error = state.1 { throw error }
            if state.0 == 2 { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        close(); throw URLError(.timedOut)
    }
    func close() {
        tcp.cancel(); udp.cancel()
        let values = lock.withLock { closed = true; let values = Array(connections.values); connections.removeAll(); return values }
        values.forEach { $0.cancel() }
    }
    deinit { close() }
    private func finish(_ id: UUID) { lock.withLock { connections.removeValue(forKey: id) }?.cancel() }
    private func accept(_ connection: NWConnection, datagram: Bool) {
        let id = UUID()
        let admitted = lock.withLock {
            guard !closed else { return false }
            if !datagram { tcpConnections += 1 }
            guard connections.count < 32 else { return false }
            connections[id] = connection; return true
        }
        guard admitted else { connection.cancel(); return }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 3) { [weak self] in self?.finish(id) }
        if datagram {
            connection.receiveMessage { [weak self] bytes, _, _, _ in
                guard let self else { return }
                if bytes?.isEmpty == false { self.lock.withLock { self.datagrams += 1 } }
                self.finish(id)
            }
        } else { receive(connection, id: id, pending: Data()) }
    }
    private func receive(_ connection: NWConnection, id: UUID, pending: Data) {
        guard pending.count < 4096 else { finish(id); return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096 - pending.count) { [weak self] bytes, _, complete, error in
            guard let self, error == nil else { self?.finish(id); return }
            let data = pending + (bytes ?? Data())
            guard let request = String(data: data, encoding: .utf8), request.contains("\r\n\r\n") else {
                if complete { self.finish(id) } else { self.receive(connection, id: id, pending: data) }; return
            }
            let path = request.components(separatedBy: "\r\n")[0].split(separator: " ").dropFirst().first.map(String.init) ?? "?"
            self.lock.withLock { self.paths.append(path) }
            // An attempted WebSocket handshake counts even though this trap refuses the upgrade.
            let image = path.contains("image")
            let body = image ? Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=")! : Data("synthetic".utf8)
            let header = "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: *\r\nCache-Control: no-store\r\nContent-Type: \(image ? "image/png" : "text/plain")\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            let response = Data(header.utf8) + body
            if self.responseDelay == 0 {
                connection.send(content: response, completion: .contentProcessed { [weak self] _ in self?.finish(id) })
            } else {
                // Test-only calibration keeps sockets observable across the host counter sampling interval.
                self.queue.asyncAfter(deadline: .now() + self.responseDelay) { [weak self] in
                    guard let self, self.lock.withLock({ self.connections[id] != nil }) else { return }
                    connection.send(content: response, completion: .contentProcessed { [weak self] _ in self?.finish(id) })
                }
            }
        }
    }
}
