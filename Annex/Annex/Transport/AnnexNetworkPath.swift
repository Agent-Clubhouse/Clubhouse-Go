import Foundation

/// The phone's current network path, reduced to what a connection needs. Never carries addresses or network names
/// beyond the interface names in `interfaceSignature`, which is compared and never logged.
nonisolated public struct AnnexNetworkPathSnapshot: Sendable, Equatable {
    /// False only when the system says no attempt could succeed.
    public let isSatisfied: Bool
    /// Low Data Mode.
    public let isConstrained: Bool
    /// Cellular or a personal hotspot.
    public let isExpensive: Bool
    /// Differs when traffic would take another interface (Wi-Fi to cellular, a VPN coming up).
    public let interfaceSignature: String
    public init(isSatisfied: Bool, isConstrained: Bool = false, isExpensive: Bool = false, interfaceSignature: String = "") {
        self.isSatisfied = isSatisfied; self.isConstrained = isConstrained
        self.isExpensive = isExpensive; self.interfaceSignature = interfaceSignature
    }
}

/// The system's path updates, behind a protocol so their consumer is testable. One monitor serves every computer.
@MainActor public protocol AnnexNetworkPathMonitoring: AnyObject {
    /// The first path after `start`, then each change.
    var onChange: (@MainActor (AnnexNetworkPathSnapshot) -> Void)? { get set }
    func start()
    func stop()
}
