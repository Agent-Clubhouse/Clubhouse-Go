import Foundation
import ClubhouseTransport

// What the presentation bar shows and opens (Clubhouse Go #1606). Kept apart from CompanionArtifactPresentation.swift,
// which the Linux portable slice builds: these read the artifact snapshot and mention directory, whose closure is
// Darwin-only.

nonisolated extension CompanionArtifactPresentation {
    /// On one line, as the name is: an untrusted title can't grow the bar.
    var title: String { CompanionAgentArtifactSnapshot.title(Self.oneLine(entry.title)) }
}

/// What the bar opens: the owner's listing, the artifact in it and the version presented (nil for the latest).
struct CompanionPresentedArtifact: Sendable {
    let scope: CompanionAgentArtifactScope
    let items: [AnnexAgentArtifact.Summary]
    let initial: AnnexAgentArtifact.Summary
    let version: Int?
}

@MainActor extension CompanionStore {
    /// "<name> would like to show you something", named as the catalog names the presenting agent.
    func artifactPresentationPrompt(_ presentation: CompanionArtifactPresentation) -> String {
        let agent = agent(for: presentation.presenter)
        return CompanionArtifactPresentation.prompt(name: agent.map { $0.isDispatcher
            ? CompanionArtifactMentionDirectory.dispatcherName($0.displayName) : $0.displayName })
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
