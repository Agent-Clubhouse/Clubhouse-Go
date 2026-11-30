#if os(macOS)
import Darwin
import Foundation
import Testing
import ClubhouseTransport

/// Its state is a Process, a Pipe and a DispatchGroup, each safe to use from any thread.
final class FixtureProcess: @unchecked Sendable {
    let process = Process()
    let output = Pipe()
    private let termination = DispatchGroup()

    init(executableURL: URL = URL(fileURLWithPath: "/usr/bin/env"), arguments: [String]) throws {
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // Register before launch: waitUntilExit can miss a wake-up on an async test's run loop.
        termination.enter()
        let termination = termination
        process.terminationHandler = { _ in termination.leave() }
        do {
            try process.run()
        } catch {
            closeOutput()
            throw error
        }
    }

    /// The fixture's next output line, without its newline. Malformed past `limit` bytes.
    func readLine(limit: Int = 4096) async throws -> Data {
        try await offCooperativePool { handle in
            var line = Data()
            while let byte = try handle.read(upToCount: 1), !byte.isEmpty, byte != Data([10]) {
                line.append(byte)
                guard line.count < limit else { throw AnnexTransportError.malformedResponse }
            }
            return line
        }
    }

    /// `FileHandle.read(upToCount:)` on the fixture's output, off the cooperative pool.
    func read(upToCount count: Int) async throws -> Data? {
        try await offCooperativePool { try $0.read(upToCount: count) }
    }

    /// Runs a blocking pipe read on a Dispatch thread, never on a Swift concurrency thread. A fixture can take
    /// seconds to start (node, then an openssl key), and swift test runs every test in parallel on a cooperative
    /// pool only as wide as the runner's cores. Reads that blocked those threads stalled every other test,
    /// including ones that measure their own deadlines on the live clock.
    private func offCooperativePool<T: Sendable>(_ read: @escaping @Sendable (FileHandle) throws -> T) async throws -> T {
        let handle = output.fileHandleForReading
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(with: Result { try read(handle) }) }
        }
    }

    /// `waitForExit` on a Dispatch thread, so an async test suspends instead of blocking a cooperative-pool thread.
    func exited(within timeout: DispatchTimeInterval) async -> Bool {
        let termination = termination
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: termination.wait(timeout: .now() + timeout) == .success) }
        }
    }

    /// SIGTERM, then SIGKILL after `gracePeriod`. Both waits for the exit run on a Dispatch thread (`exited(within:)`), so the
    /// test suspends instead of holding a cooperative-pool thread while the fixture shuts down.
    func stop(gracePeriod: DispatchTimeInterval = .seconds(2), killTimeout: DispatchTimeInterval = .seconds(2)) async {
        defer { closeOutput() }
        if process.isRunning { process.terminate() }
        if await exited(within: gracePeriod) { return }
        if process.isRunning, Darwin.kill(process.processIdentifier, SIGKILL) != 0, errno != ESRCH {
            Issue.record("Could not kill fixture process \(process.processIdentifier): errno \(errno)")
        }
        if !(await exited(within: killTimeout)) {
            Issue.record("Fixture process \(process.processIdentifier) did not report termination before the deadline")
        }
    }

    /// Runs `body`, then awaits `stop()` on every exit path, thrown or not. A synchronous `defer` cannot await.
    func stopping<T>(after body: () async throws -> T) async throws -> T {
        let result: T
        do { result = try await body() } catch {
            await stop()
            throw error
        }
        await stop()
        return result
    }

    private func closeOutput() {
        do { try output.fileHandleForReading.close() }
        catch { Issue.record(error) }
        do { try output.fileHandleForWriting.close() }
        catch { Issue.record(error) }
    }
}
#endif
