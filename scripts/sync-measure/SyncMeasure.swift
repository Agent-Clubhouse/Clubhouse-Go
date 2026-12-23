
// MARK: - SYNC MEASUREMENT HOOK (scratch worktrees only; never merged)
#if DEBUG
import Darwin

nonisolated final class SyncMeasureLog: @unchecked Sendable {
    static let shared = SyncMeasureLog()
    static let dir = ProcessInfo.processInfo.environment["SYNC_MEASURE_DIR"]
    static var on: Bool { dir != nil }
    private let queue = DispatchQueue(label: "sync-measure", qos: .userInitiated)
    private let handle: FileHandle?
    private init() {
        guard let dir = Self.dir else { handle = nil; return }
        let path = dir + "/app.jsonl"
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        handle = FileHandle(forWritingAtPath: path)
        _ = try? handle?.seekToEnd()
    }
    func write(_ kind: String, _ fields: [String: Any]) {
        guard let handle else { return }
        var row = fields; row["k"] = kind; row["pid"] = Int(getpid())
        if row["t"] == nil { row["t"] = Date().timeIntervalSince1970 }
        guard var data = try? JSONSerialization.data(withJSONObject: row) else { return }
        data.append(0x0A)
        let line = data
        queue.async { try? handle.write(contentsOf: line) }
    }
    static func install() {
        guard on else { return }
        var info = kinfo_proc(); var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        sysctl(&mib, 4, &info, &size, nil, 0)
        let tv = info.kp_proc.p_un.__p_starttime
        shared.write("process", ["start": Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000])
        AnnexTelemetry.shared.setEnabled(true)
        AnnexTelemetry.shared.observeRecords { r in
            shared.write("span", ["op": r.operation.rawValue, "start": r.startedAt.timeIntervalSince1970, "ms": r.durationMs,
                                  "fail": r.failure.rawValue, "ev": r.events, "m": r.measurements, "id": r.id, "parent": r.parentID ?? ""])
        }
    }
}

@MainActor enum SyncMeasure {
    private static var running = false
    static func attach(_ runtime: CompanionRuntime) {
        guard SyncMeasureLog.on, !running, let dir = SyncMeasureLog.dir else { return }
        running = true
        let command = dir + "/cmd.json"
        Task { @MainActor in
            var hosts: [String: String] = [:]
            var chat = ""
            var last = Date().timeIntervalSince1970
            var ticks = 0
            while !Task.isCancelled {
                let now = Date().timeIntervalSince1970
                if now - last > 0.5 { SyncMeasureLog.shared.write("stall", ["from": last, "to": now]) }
                last = now
                for host in runtime.store.hosts {
                    let c = switch host.connection {
                    case .offline: "offline"
                    case .connecting: "connecting"
                    case .reconnecting: "reconnecting"
                    case .synchronizing: "synchronizing"
                    case .connected: "connected"
                    case .failed: "failed"
                    }
                    let agents = host.projects.reduce(0) { $0 + $1.agents.count }
                    let state = "\(c)|\(host.hasLoadedCatalog)|\(agents)"
                    if hosts[host.id] != state {
                        hosts[host.id] = state
                        SyncMeasureLog.shared.write("host", ["host": host.id, "conn": c, "catalog": host.hasLoadedCatalog, "agents": agents])
                    }
                }
                if let target = runtime.store.selection {
                    let c = runtime.store.conversation(for: target)
                    let ready = c.isLoaded && !c.isLoading && !c.requiresResync
                    let state = "\(target.agentID)|\(ready)|\(c.isLoading)|\(c.requiresResync)|\(c.lastSequence ?? -1)|\(runtime.store.canSend(target))"
                    if chat != state {
                        chat = state
                        SyncMeasureLog.shared.write("chat", ["agent": target.agentID, "ready": ready, "loading": c.isLoading, "stale": c.requiresResync,
                            "seq": Int(c.lastSequence ?? -1), "items": c.items.count, "canSend": runtime.store.canSend(target), "error": c.error != nil])
                    }
                }
                ticks += 1
                if ticks % 6 == 0, let data = FileManager.default.contents(atPath: command) {
                    try? FileManager.default.removeItem(atPath: command)
                    if let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { await run(value, runtime) }
                }
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
    }
    private static func run(_ c: [String: Any], _ runtime: CompanionRuntime) async {
        let id = c["id"] as? String ?? ""
        do {
            switch c["op"] as? String {
            case "pair":
                let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: UInt16(c["port"] as! Int)),
                                                verifiedHostID: c["hostID"] as! String,
                                                verifiedCertificatePin: AnnexCertificatePin(sha256: c["certificatePin"] as! String))
                try await runtime.pair(host: host, pin: c["pin"] as! String, name: c["name"] as? String ?? "Measure", remember: true)
            case "routes":
                try await runtime.registry.learnRoutes(hostID: c["hostID"] as! String, [AnnexEndpoint(host: "127.0.0.1", port: UInt16(c["port"] as! Int))])
            case "select":
                let agent = c["agent"] as? String
                runtime.store.selection = nil
                for host in runtime.store.hosts { for project in host.projects {
                    if let match = project.agents.first(where: { $0.id.agentID == agent }) { runtime.store.selection = match.id; await runtime.store.loadOnOpen(match.id) }
                } }
            case "path":
                SYNC_MEASURE_PATH
            default: break
            }
            SyncMeasureLog.shared.write("cmd", ["id": id, "ok": true])
        } catch { SyncMeasureLog.shared.write("cmd", ["id": id, "ok": false, "error": String(describing: error)]) }
    }
}
#endif
