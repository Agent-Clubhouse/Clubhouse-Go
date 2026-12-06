import Foundation

/// Read-only reports about other computers, never a source of pairing or command authority.
struct CompanionDispatcherPresence: Decodable, Equatable, Sendable {
    struct Remote: Decodable, Equatable, Sendable, Identifiable {
        struct Link: Decodable, Equatable, Sendable {
            var state: String
            var reason: String?

            /// An active link needs no second state label. Unknown values are not evidence of a block.
            var blocksReachability: Bool {
                switch state {
                case "paused", "unavailable": true
                default: false
                }
            }
            var text: String? { blocksReachability ? CompanionMachineStatePresentation.unreachableFromPhone : nil }
        }

        var machineId: String
        var machineName: String
        var address: String?
        var dispatcherName: String?
        var label: String
        var state: String
        var lastSeen: String?
        var link: Link
        var id: String { machineId }

        var chatLabel: String {
            let text = label.trimmingCharacters(in: .whitespacesAndNewlines)
            // Beta.4 presence published the controller name without the chosen chat name.
            if text.isEmpty || text == "\(CompanionDispatcher.controllerName) on \(machineName)" {
                return "\(CompanionDispatcher.chatDisplayName(dispatcherName, fromPresence: true)) on \(machineName)"
            }
            return text
        }

        var machineState: CompanionMachineState { .init(presenceState: state) }
        /// Compatibility for RootView's two existing nonoptional Label sites. They will adopt presentation.symbol.
        var symbol: String { machineState.symbol ?? "circle" }
    }

    var remotes: [Remote]
}
