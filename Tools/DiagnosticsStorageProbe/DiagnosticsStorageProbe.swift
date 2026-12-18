import Foundation
import Darwin
@_spi(DiagnosticsTesting) import ClubhouseTransport

/// Fixture subprocess only. Never linked into the app or invoked by the normal
/// extraction script. Its output is fixed control words, never salt/data/paths.
@main private struct DiagnosticsStorageProbe {
    static func main() async {
        do {
            let args = CommandLine.arguments
            guard args.count >= 3 else { throw AnnexDiagnosticsFailure.unavailable }
            let directory = URL(fileURLWithPath: args[2], isDirectory: true)
            let base = AnnexPerformanceLog(directory: directory.appendingPathComponent("base"))
            let detailed = AnnexDetailedPerformanceLog(directory: directory.appendingPathComponent("deep"))
            switch args[1] {
            case "prepare":
                let material = try await base.identityMaterial()
                let record = AnnexPerformanceRecord(chat: .init(salt: material.salt, host: "fixture-host", agent: "fixture-agent"))
                try await base.append([record], epoch: material.epoch)
                try await detailed.append([.init(session: .random(), captureGeneration: material.captureGeneration,
                    payload: .interval(record), chat: record.chat)], epoch: 0)
                output("PREPARED\n")
            case "interrupt":
                guard args.count == 4, let phase = Int(args[3]), (0..<5).contains(phase) else { throw AnnexDiagnosticsFailure.unavailable }
                do {
                    if phase < 3 {
                        try await base.interruptClear(after: AnnexPerformanceLog.ClearCheckpoint(rawValue: phase)!)
                    } else {
                        try await base.clear(deferFinish: true)
                        try await detailed.clear()
                        if phase == 4 { try await base.interruptBeforeReady() }
                    }
                } catch AnnexDiagnosticsFailure.cancelled { /* Deliberate, precise interruption. */ }
                output("READY\n")
                raise(SIGSTOP)
                // The parent must kill this stopped fixture, not resume cleanup.
                exit(3)
            case "recover":
                guard try await base.needsClearRecovery() else { throw AnnexDiagnosticsFailure.corrupt }
                do { _ = try await base.identityMaterial(); throw AnnexDiagnosticsFailure.corrupt }
                catch AnnexDiagnosticsFailure.cancelled { /* Old salt was not adopted. */ }
                try await base.clear(recovering: true, deferFinish: true)
                try await detailed.clear()
                try await base.finishClear()
                guard try await base.localSnapshot().records.isEmpty else { throw AnnexDiagnosticsFailure.corrupt }
                _ = try await base.identityMaterial()
                output("RECOVERED\n")
            default: throw AnnexDiagnosticsFailure.unavailable
            }
        } catch {
            output("FAILED\n"); exit(1)
        }
    }
    private static func output(_ fixed: String) { try? FileHandle.standardOutput.write(contentsOf: Data(fixed.utf8)) }
}
