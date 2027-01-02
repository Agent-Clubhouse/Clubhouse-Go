import Foundation
import ClubhouseTransport

/// An agent or the Dispatcher presenting an artifact in its desktop sidebar: the phone offers
/// "<name> would like to show you something" above that agent's composer (Clubhouse Go #1606).
nonisolated struct CompanionArtifactPresentation: Sendable, Equatable, Identifiable {
    let hostID: String
    let entry: AnnexAgentArtifact.Presentation
    var id: String { entry.presentationId }
    /// The agent whose conversation shows the bar.
    var presenter: CompanionTarget { .init(hostID: hostID, projectID: entry.projectId, agentID: entry.agentId) }
    /// The agent that published the artifact. The Dispatcher can present another agent's: it opens in the owner's scope.
    var owner: CompanionTarget { .init(hostID: hostID, projectID: entry.ownerProjectId, agentID: entry.ownerAgentId) }
    /// On one line, as the name is: an untrusted title can't grow the bar.
    var title: String { CompanionAgentArtifactSnapshot.title(Self.oneLine(entry.title)) }

    /// The bar's one line. The name is the catalog's, on one line; a blank or id-like one reads as "An agent".
    static func prompt(name: String?) -> String { "\(displayName(name)) would like to show you something" }

    static func displayName(_ raw: String?) -> String {
        let name = oneLine(raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || UUID(uuidString: name) != nil ? "An agent" : name
    }

    /// Line breaks and control characters become spaces.
    static func oneLine(_ raw: String) -> String {
        raw.components(separatedBy: .newlines.union(.controlCharacters)).joined(separator: " ")
    }
}

/// Adopted by services that can tell a desktop a presentation was dismissed or opened. Each computer still has to offer
/// `agentArtifacts.presentation`: without it there is no bar and nothing is sent.
@MainActor protocol CompanionArtifactPresentationService: AnyObject {
    /// Clears the presentation locally before anything is sent, so it never comes back from an older snapshot.
    func dismissArtifactPresentation(_ presentation: CompanionArtifactPresentation, clientCommandID: String) async throws
}

/// What the bar opens: the owner's listing, the artifact in it and the version presented (nil for the latest).
struct CompanionPresentedArtifact: Sendable {
    let scope: CompanionAgentArtifactScope
    let items: [AnnexAgentArtifact.Summary]
    let initial: AnnexAgentArtifact.Summary
    let version: Int?
}

@MainActor extension CompanionStore {
    /// The presentation to offer in this agent's conversation, while its computer is connected and can be controlled.
    func artifactPresentation(for target: CompanionTarget) -> CompanionArtifactPresentation? {
        agentState(for: target).artifactPresentation
    }

    /// "<name> would like to show you something", named as the catalog names the presenting agent.
    func artifactPresentationPrompt(_ presentation: CompanionArtifactPresentation) -> String {
        let agent = agent(for: presentation.presenter)
        return CompanionArtifactPresentation.prompt(name: agent.map { $0.isDispatcher
            ? CompanionArtifactMentionDirectory.dispatcherName($0.displayName) : $0.displayName })
    }

    /// Clears the bar at once and tells the desktop. Used for both Dismiss and Open, so it clears on every phone.
    /// Only the call that clears it sends anything: a second Open or Dismiss of the same presentation is a no-op.
    func dismissArtifactPresentation(_ presentation: CompanionArtifactPresentation) async {
        guard let index = hosts.firstIndex(where: { $0.id == presentation.hostID }),
              hosts[index].artifactPresentations.contains(where: { $0.id == presentation.id }) else { return }
        hosts[index].artifactPresentations.removeAll { $0.id == presentation.id }
        // Already cleared here. A desktop that doesn't answer keeps it only on its own screen.
        try? await serviceFeature(CompanionArtifactPresentationService.self)?
            .dismissArtifactPresentation(presentation, clientCommandID: UUID().uuidString)
    }

    /// Reads the owner's artifacts: a listing in the presenter's scope would refuse another agent's rows.
    func presentedArtifact(_ presentation: CompanionArtifactPresentation) async throws -> CompanionPresentedArtifact {
        guard let scope = agentArtifactScope(for: presentation.owner) else { throw AnnexTransportError.unsupportedCapability("agentArtifacts") }
        let items = try await agentArtifacts(scope)
        guard let initial = items.first(where: { $0.artifactId == presentation.entry.artifactId }) else {
            throw CompanionServiceError.unavailable("This artifact is no longer available.")
        }
        let version = presentation.entry.version.flatMap { initial.versions.contains($0) ? $0 : nil }
        return .init(scope: scope, items: items, initial: initial, version: version)
    }
}
