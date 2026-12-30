import Foundation
import ClubhouseTransport

/// Shared loader for Desktop-mirrored Gherkin specs and JSON fixtures in repo-root `specs/`.
/// Resolves paths via `#filePath` on the full macOS SwiftPM lane (`ClubhouseTransportTests` and
/// `CompanionDomainTests`) with zero `Package.swift` resource churn. Linux portable CI runs its
/// separate allowlist (`scripts/ci/linux/scope.json`) and does not copy `specs/`.
public enum BehaviorSpecFixtures {
    public static let sourceCommit = "feb854667145a50719967bf480204c711662ee94"
    /// Desktop PR #6807, which added the artifact comments spec and the phone routes it describes.
    public static let artifactCommentsSourceCommit = "cb9062b783b354fc4800284be5fd67203c5402a2"
    /// Desktop PR #6828, which added the grant digest spec.
    public static let grantDigestSourceCommit = "d2a03989123e6bff9c62473e1cb6f4f08e531190"

    public struct DomainEntry: Sendable, Equatable {
        public let domain: String
        public let name: String
        public let wave: Int
        public let features: [String]
        public let fixture: String
        /// The Desktop commit these files were copied from.
        public let sourceCommit: String

        public init(domain: String, name: String, wave: Int, features: [String], fixture: String,
                    sourceCommit: String = BehaviorSpecFixtures.sourceCommit) {
            self.domain = domain
            self.name = name
            self.wave = wave
            self.features = features
            self.fixture = fixture
            self.sourceCommit = sourceCommit
        }
    }

    public static let domainManifest: [DomainEntry] = [
        .init(
            domain: "05",
            name: "helper-presets-and-auto-rules",
            wave: 1,
            features: ["helper-presets-and-requests.feature", "helper-auto-rules.feature"],
            fixture: "helper-presets-and-auto-rules.json"
        ),
        .init(
            domain: "06",
            name: "smart-routing-and-quota-pacing",
            wave: 1,
            features: ["smart-routing-selection.feature", "quota-pacing-and-reserves.feature"],
            fixture: "smart-routing-and-quota-pacing.json"
        ),
        .init(
            domain: "07",
            name: "chat-streaming-and-recovery",
            wave: 2,
            features: ["chat-streaming-and-queuing.feature", "chat-reconnect-recovery.feature"],
            fixture: "chat-streaming-and-recovery.json"
        ),
        .init(
            domain: "08",
            name: "chat-attachments-and-limits",
            wave: 1,
            features: ["chat-attachments-desktop.feature", "chat-attachments-paired-uploads.feature"],
            fixture: "chat-attachments-and-limits.json"
        ),
        .init(
            domain: "09",
            name: "files-galleries-and-html-previews",
            wave: 2,
            features: [
                "file-and-gallery-previews.feature",
                "html-preview-sandbox-and-source.feature",
                "artifact-preview-isolation.feature"
            ],
            fixture: "files-galleries-and-html-previews.json"
        ),
        .init(
            domain: "09",
            name: "artifact-comments-and-ordering",
            wave: 2,
            features: ["artifact-comments-and-ordering.feature"],
            fixture: "artifact-comments-and-ordering.json",
            sourceCommit: artifactCommentsSourceCommit
        ),
        .init(
            domain: "10",
            name: "approvals-and-permission-gating",
            wave: 1,
            features: ["approvals-and-policy-checks.feature", "cross-device-approval-reconciliation.feature"],
            fixture: "approvals-and-permission-gating.json"
        ),
        .init(
            domain: "10",
            name: "grant-approval-digest-parity",
            wave: 1,
            features: ["grant-approval-digest-parity.feature"],
            fixture: "grant-approval-digest-parity.json",
            sourceCommit: grantDigestSourceCommit
        ),
        .init(
            domain: "15",
            name: "annex-pairing-and-sync",
            wave: 1,
            features: ["annex-pairing-and-trust.feature", "annex-sync-and-reconnect.feature"],
            fixture: "annex-pairing-and-sync.json"
        ),
        .init(
            domain: "16",
            name: "paired-remote-control",
            wave: 1,
            features: ["paired-remote-commands.feature", "paired-command-receipts-and-reconciliation.feature"],
            fixture: "paired-remote-control.json"
        ),
        .init(
            domain: "17",
            name: "go-navigation-and-conversations",
            wave: 2,
            features: ["go-navigation-and-drafts.feature", "go-needs-you-triage.feature"],
            fixture: "go-navigation-and-conversations.json"
        ),
        .init(
            domain: "18",
            name: "go-share-extension-and-outbox",
            wave: 2,
            features: ["go-share-extension-intake.feature", "go-share-offline-outbox.feature"],
            fixture: "go-share-extension-and-outbox.json"
        ),
        .init(
            domain: "19",
            name: "voice-calls",
            wave: 2,
            features: ["voice-call-availability-and-consent.feature", "voice-call-session-and-after-call.feature"],
            fixture: "voice-calls.json"
        ),
        .init(
            domain: "20",
            name: "group-projects-and-federation",
            wave: 1,
            features: [
                "group-project-board-and-authority.feature",
                "group-project-membership-and-identity.feature",
                "federated-dispatchers.feature"
            ],
            fixture: "group-projects-and-federation.json"
        ),
        .init(
            domain: "22",
            name: "updates-diagnostics-and-telemetry",
            wave: 2,
            features: [
                "app-updates-and-approvals.feature",
                "usage-attribution-and-diagnostics.feature",
                "telemetry-opt-in-and-export.feature"
            ],
            fixture: "updates-diagnostics-and-telemetry.json"
        )
    ]

    public static let repoRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // Support
        .deletingLastPathComponent() // ClubhouseTransportTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // repo root

    public static let specsDirectory: URL = repoRoot.appendingPathComponent("specs", isDirectory: true)
    public static let fixturesDirectory: URL = specsDirectory.appendingPathComponent("fixtures", isDirectory: true)

    public static func json(_ name: String) throws -> AnnexJSON {
        try AnnexContractFixtureCache.shared.json(at: fixturesDirectory.appendingPathComponent(name))
    }

    public static func data(_ name: String) throws -> Data {
        try Data(contentsOf: fixturesDirectory.appendingPathComponent(name))
    }

    public static func featureText(_ name: String) throws -> String {
        try String(contentsOf: specsDirectory.appendingPathComponent(name), encoding: .utf8)
    }

    public static func array(_ value: AnnexJSON?) -> [AnnexJSON]? {
        if case .array(let values)? = value { values } else { nil }
    }

    public static func stringArray(_ value: AnnexJSON?) -> [String]? {
        array(value)?.compactMap(\.string)
    }

    public static func bool(_ value: AnnexJSON?) -> Bool? {
        if case .bool(let flag)? = value { flag } else { nil }
    }
}
