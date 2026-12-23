import ClubhouseTransport
import Foundation
import Network

/// `NWPathMonitor` as `AnnexNetworkPathSnapshot`s: the first path, then each change that matters to a connection.
@MainActor final class CompanionSystemNetworkPath: AnnexNetworkPathMonitoring {
    // ARC-only teardown; stored fields and captures are reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}
    var onChange: (@MainActor (AnnexNetworkPathSnapshot) -> Void)?
    private var monitor: NWPathMonitor?
    private var run: UUID?
    private var latest: AnnexNetworkPathSnapshot?

    func start() {
        guard monitor == nil else { return }
        let run = UUID()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            // `requiresConnection` can still come up when something tries it (a VPN on demand), so only
            // `unsatisfied` counts as offline. Interface names and flags only; never addresses.
            let next = AnnexNetworkPathSnapshot(
                isSatisfied: path.status != .unsatisfied, isConstrained: path.isConstrained, isExpensive: path.isExpensive,
                interfaceSignature: path.availableInterfaces.map { "\($0.type)-\($0.name)" }.joined(separator: ","))
            // Delivered on the main queue, so updates arrive in order.
            MainActor.assumeIsolated { self?.update(next, run: run) }
        }
        self.run = run
        self.monitor = monitor
        monitor.start(queue: .main)
    }

    func stop() { monitor?.cancel(); monitor = nil; run = nil; latest = nil }

    /// A handler already queued when its monitor stopped belongs to no run.
    private func update(_ next: AnnexNetworkPathSnapshot, run: UUID) {
        guard run == self.run, next != latest else { return }
        latest = next
        onChange?(next)
    }
}
