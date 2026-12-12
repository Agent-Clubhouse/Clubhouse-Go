import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// A running Dispatcher helper's oldest waiting permission request (`agentState.dispatcherHelpers` v1). Helpers have no
/// chat, session or history, so they are never listed as agents: this request shows in Needs you only, and is answered
/// with `POST /agents/:agentId/permission-response`.
struct CompanionDispatcherHelperPermission: Identifiable, Sendable, Equatable {
    var hostID: String
    var agentID: String
    /// The desktop's `agentLabel`, shown as is. Helpers are told apart by the request's title and tool.
    var label: String
    var approval: CompanionApproval

    var id: String { slot }
    /// Unique across desktops; starts with the host id, so a removed desktop's notices and in-flight answers clear.
    var slot: String { "\(hostID):helper-permission:\(agentID):\(approval.id)" }
    var requestID: String { approval.id }
    var agentTarget: CompanionTarget { .init(hostID: hostID, projectID: CompanionDispatcher.defaultProjectID, agentID: agentID) }
    /// A cut request is deny-only here (#512): helpers have no full-review route, so it can't be reviewed before allowing.
    var canAllow: Bool { !approval.isIncomplete }
    var allowLabel: String { approval.options.first { $0.kind == .allowOnce }?.label ?? "Allow" }
    var denyLabel: String { approval.options.first { $0.kind == .rejectOnce }?.label ?? "Deny" }
    /// Who Needs you names on the card. Never added to a host's agents.
    var agent: CompanionAgent { .init(id: agentTarget, name: label, subtitle: "", status: .approval) }

    static let denyOnlyReason = "This request was cut short. Deny it here, or review and allow it on the computer."
    static let updateDesktop = "Update Clubhouse on your computer to answer Dispatcher helper requests from your device."

    /// The helper rows of an `agentState` read that are waiting on a permission. Other rows are ordinary agents, which
    /// the catalog lists. Only read when the desktop advertises `agentState.dispatcherHelpers`.
    static func list(from state: AnnexJSON, hostID: String) -> [Self] {
        state["agents"].arrayValue.compactMap { row -> Self? in
            guard row["controllerHelper"] == .bool(true), let agentID = row["agentId"]?.string, !agentID.isEmpty,
                  let event = row["pendingPermissionEvent"], event["type"]?.string == "permission_request",
                  var approval = CompanionChatProjector.approval(from: event) else { return nil }
            // The desktop cuts large tool input and says so here; the cut request reads as incomplete.
            if event["data"]?["rawInput"]?["toolInputTruncated"] != nil { approval.sourceTruncated = true }
            let label = row["agentLabel"]?.string.flatMap { $0.isEmpty ? nil : $0 } ?? "Dispatcher helper"
            return .init(hostID: hostID, agentID: agentID, label: label, approval: approval)
        }
    }
}
