import Foundation
import Testing
import Darwin
@testable import ClubhouseTransport

@Suite("Diagnostics process-death recovery", .serialized)
struct DiagnosticsStorageProcessTests {
    private var executable: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/debug/diagnostics-storage-probe")
    }
    private func start(_ arguments: [String]) throws -> (Process, Pipe) {
        #expect(FileManager.default.isExecutableFile(atPath: executable.path), "Build the fixture executable through the package gate")
        let process = Process(), output = Pipe()
        process.executableURL = executable; process.arguments = arguments
        process.standardInput = FileHandle.nullDevice; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run(); return (process, output)
    }
    private func fixedLine(_ pipe: Pipe) throws -> String {
        let descriptor = pipe.fileHandleForReading.fileDescriptor
        var state = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&state, 1, 10_000) > 0 else { throw AnnexDiagnosticsFailure.unavailable }
        let bytes = try pipe.fileHandleForReading.read(upToCount: 32) ?? Data()
        return String(decoding: bytes, as: UTF8.self)
    }
    private func stop(_ process: Process) {
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
    }
    @Test(arguments: 0..<5)
    func killedProcessCannotRestorePreClearDataOrSalt(_ phase: Int) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (prepare, prepared) = try start(["prepare", root.path])
        defer { stop(prepare) }
        #expect(try fixedLine(prepared) == "PREPARED\n"); prepare.waitUntilExit()
        #expect(prepare.terminationStatus == 0)
        let saltURL = root.appendingPathComponent("base/salt")
        let oldSalt = try Data(contentsOf: saltURL)
        let (interrupted, checkpoint) = try start(["interrupt", root.path, String(phase)])
        defer { stop(interrupted) }
        #expect(try fixedLine(checkpoint) == "READY\n")
        // Kill the exact stopped fixture process. No application, simulator,
        // device, host process or named agent is restarted by this test.
        stop(interrupted)
        #expect(interrupted.terminationReason == .uncaughtSignal)
        if phase == 0 { #expect(try Data(contentsOf: saltURL) == oldSalt) }
        #expect(throws: AnnexDiagnosticsFailure.cancelled) {
            try AnnexDiagnosticsBaseStorage.snapshot(directory: root.appendingPathComponent("base"))
        }
        let (recovered, recovery) = try start(["recover", root.path])
        defer { stop(recovered) }
        #expect(try fixedLine(recovery) == "RECOVERED\n"); recovered.waitUntilExit()
        #expect(recovered.terminationStatus == 0)
        #expect(try Data(contentsOf: saltURL) != oldSalt)
        #expect(try AnnexDiagnosticsBaseStorage.snapshot(directory: root.appendingPathComponent("base")).records.isEmpty)
        for index in 0..<AnnexDetailedPerformanceLog.segments {
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("deep/timeline-\(index).bin").path))
        }
    }
}
