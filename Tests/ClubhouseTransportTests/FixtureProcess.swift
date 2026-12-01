#if os(macOS)
import Darwin
import Foundation
import Testing
import ClubhouseTransport

final class FixtureProcess: Sendable {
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

    /// Whether the fixture exits within `timeout` of this call. The wait runs on a Dispatch thread, so an async test suspends
    /// instead of blocking a cooperative-pool thread; the deadline is taken before dispatching, so a late block start can't extend it.
    func exited(within timeout: DispatchTimeInterval) async -> Bool {
        let termination = termination, deadline = DispatchTime.now() + timeout
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: termination.wait(timeout: deadline) == .success) }
        }
    }

    /// SIGTERM, then SIGKILL `gracePeriod` after this call, then up to `killTimeout` more for the exit. Both deadlines are fixed
    /// here, and the rest of the sequence runs on its own thread, not a cooperative-pool or global-queue one. So when SIGKILL is
    /// sent depends neither on a busy pool resuming this task nor on Dispatch starting a block, and the wait holds no pool thread.
    func stop(gracePeriod: DispatchTimeInterval = .seconds(2), killTimeout: DispatchTimeInterval = .seconds(2)) async {
        defer { closeOutput() }
        let graceDeadline = DispatchTime.now() + gracePeriod
        let killDeadline = graceDeadline + killTimeout
        let process = process, termination = termination
        if process.isRunning { process.terminate() }
        let outcome = await withCheckedContinuation { (continuation: CheckedContinuation<StopOutcome, Never>) in
            Thread.detachNewThread {
                if termination.wait(timeout: graceDeadline) == .success { return continuation.resume(returning: .init()) }
                var outcome = StopOutcome()
                if process.isRunning, Darwin.kill(process.processIdentifier, SIGKILL) != 0, errno != ESRCH { outcome.killErrno = errno }
                outcome.reaped = termination.wait(timeout: killDeadline) == .success
                continuation.resume(returning: outcome)
            }
        }
        // Issues are recorded here, in the test's task, not on the stopping thread.
        if let killErrno = outcome.killErrno {
            Issue.record("Could not kill fixture process \(process.processIdentifier): errno \(killErrno)")
        }
        if !outcome.reaped {
            Issue.record("Fixture process \(process.processIdentifier) did not report termination before the deadline")
        }
    }
    private struct StopOutcome: Sendable {
        var killErrno: Int32?
        var reaped = true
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
