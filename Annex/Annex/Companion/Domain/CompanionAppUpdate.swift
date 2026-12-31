import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

nonisolated enum CompanionAppUpdateText {
    static func deadline(_ value: String) -> Date? {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value))
            ?? (try? Date.ISO8601FormatStyle().parse(value))
    }

    static let restart = "Restart now interrupts the listed agents and stops any still busy; stopped agents don't resume. Restart when idle waits up to 30 minutes and never interrupts. Conversations resume, interrupted turns don't."
    static let platform = "On Windows, ready doesn't mean downloaded: it downloads during install and may get a newer release than shown. On Linux, you may need to answer an install or confirmation prompt on the computer."
    static let pairing = "Remembered computers reconnect after restart. Session-only pairings may need pairing again. A disconnect doesn't confirm the update installed."
    static func indicator(_ update: AnnexAppUpdate, desktop: String) -> String {
        let status = switch update.state {
        case .ready: "Restart to update on \(desktop)"
        case .available: "Update available on \(desktop)"
        case .downloading: "Update downloading on \(desktop)"
        case .unsupported: "Updates unavailable on \(desktop)"
        case .none: "No update known on \(desktop)"
        }
        if let available = update.availableVersion {
            return "\(status): \(available) (running \(update.currentVersion))"
        }
        return "\(status) (running \(update.currentVersion))"
    }
    static func status(_ update: AnnexAppUpdate) -> String {
        switch update.state {
        case .ready: "Update ready: \(update.availableVersion ?? update.currentVersion)"
        case .available: "Update available: \(update.availableVersion ?? update.currentVersion)"
        case .downloading: "Downloading \(update.availableVersion ?? update.currentVersion): \(update.downloadProgress.formatted(.number.precision(.fractionLength(0...1))))%"
        case .none: "No update known (running \(update.currentVersion))"
        case .unsupported: "Updates unavailable"
        }
    }
    static func requestState(_ request: AnnexAppUpdate.Request) -> String {
        switch request.state {
        case .pendingApproval: "Choose how to restart below."
        case .waitingForIdle: "Waiting for every agent to be idle. Nothing will be interrupted."
        case .restarting: "Restarting. Cancellation is no longer available."
        case .failed: request.error ?? "The update failed. Nothing will be retried automatically."
        case .cancelled: "Update request cancelled."
        }
    }

}

nonisolated struct CompanionAppUpdateCheckRunning: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

extension CompanionHost {
    var hasAppUpdateAffordance: Bool {
        guard canControl, let state = appUpdate?.state else { return false }
        return state == .available || state == .downloading || state == .ready
    }

    var appUpdateApproval: CompanionGrantRequest? {
        guard canControl, let request = appUpdate?.request, request.state == .pendingApproval else { return nil }
        return grantRequests.first {
            $0.id == request.requestId && $0.controlEpoch == controlEpoch && $0.isAppUpdate
                && $0.update?.version == request.version
        }
    }
    /// Desktop owns human/app update requests (`__app__`) independently of Dispatcher state (#4042).
    var canRequestAppUpdate: Bool {
        canControl && appUpdate?.canRequest == true
    }
}
