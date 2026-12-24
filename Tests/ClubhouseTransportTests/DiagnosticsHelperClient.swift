import Foundation
import Darwin
@testable import ClubhouseTransport

struct DiagnosticsHelperClient {
    private struct Reply: Decodable {
        enum Status: String, Decodable { case ok, failed }
        let status: Status
        let failure: AnnexDiagnosticsFailure?
        let peakResidentBytes: UInt64?
    }

    let process: Process
    let input: Pipe
    let output: Pipe
    init(root: URL) throws {
        let executable = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/debug/clubhouse-diagnostics-export")
        process = Process(); input = Pipe(); output = Pipe()
        process.executableURL = executable
        process.arguments = ["--copy-protocol", "--staging", root.appendingPathComponent("raw").path,
            "--output", root.appendingPathComponent("review.diagnostics").path]
        process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
    }
    @discardableResult func call(_ phase: String, family: Int = -1, index: Int = -1, present: Bool = false) throws -> UInt64? {
        let command: [String: Any] = ["phase": phase, "family": family, "index": index, "present": present]
        var bytes = try JSONSerialization.data(withJSONObject: command); bytes.append(10)
        try input.fileHandleForWriting.write(contentsOf: bytes)
        let descriptor = output.fileHandleForReading.fileDescriptor
        var state = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&state, 1, 10_000) > 0 else { throw AnnexDiagnosticsFailure.unavailable }
        var line = Data()
        while let next = try output.fileHandleForReading.read(upToCount: 1), !next.isEmpty {
            if next[0] == 10 { break }
            guard line.count < 4_096 else { throw AnnexDiagnosticsFailure.oversized }
            line.append(next)
        }
        let reply = try JSONDecoder().decode(Reply.self, from: line)
        if reply.status == .failed { throw reply.failure ?? .unavailable }
        return reply.peakResidentBytes
    }
    func stop() {
        try? input.fileHandleForWriting.close()
        // The helper exits when its input closes, and in a coverage run it writes its profile on the way out. Killed halfway
        // through, it leaves a corrupt profile that fails the whole run, so only a helper that hangs is killed.
        let deadline = Date().addingTimeInterval(10)
        while process.isRunning, Date() < deadline { usleep(5_000) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit(); try? output.fileHandleForReading.close()
    }
}

/// Pipe reads must stop at newline, not wait to fill an arbitrary read length
/// while the deliberately stopped crash fixture still owns its stdout pipe.
func diagnosticsFixtureLine(_ pipe: Pipe) throws -> String {
    let descriptor = pipe.fileHandleForReading.fileDescriptor
    let deadline = DispatchTime.now().uptimeNanoseconds + 10_000_000_000
    var bytes = Data()
    while bytes.count < 32 {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < deadline else { throw AnnexDiagnosticsFailure.unavailable }
        var state = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        let milliseconds = Int32(max(1, (deadline - now) / 1_000_000))
        guard poll(&state, 1, milliseconds) > 0 else { throw AnnexDiagnosticsFailure.unavailable }
        var byte: UInt8 = 0
        guard Darwin.read(descriptor, &byte, 1) == 1 else { throw AnnexDiagnosticsFailure.corrupt }
        bytes.append(byte)
        if byte == 10 { return String(decoding: bytes, as: UTF8.self) }
    }
    throw AnnexDiagnosticsFailure.oversized
}
