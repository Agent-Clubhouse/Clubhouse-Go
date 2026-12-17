import Foundation
import Testing
import ClubhouseTransport
@testable import CompanionDomain

/// Unit tests for domain helpers supporting the settled-history child hosting controller (Refs #1313).
@Suite struct CompanionSettledHostDomainTests {
    @Test func senderResolverScopedIgnoresUnreferencedBystandersAndHelpers() {
        let hostID = "host-alpha"
        let worker1 = CompanionAgent(
            id: CompanionTarget(hostID: hostID, projectID: "p1", agentID: "worker-1"),
            name: "Worker One",
            subtitle: "",
            status: .idle
        )
        let helperA = CompanionAgent(
            id: CompanionTarget(hostID: hostID, projectID: "__dispatcher__", agentID: "helper-0-1"),
            name: "Helper A",
            subtitle: "",
            status: .working
        )
        let hostWithoutHelper = CompanionHost(
            id: hostID,
            name: "Desktop Alpha",
            endpoint: "https://alpha.local",
            connection: .connected,
            projects: [.init(id: "p1", name: "Proj", agents: [worker1], path: "/p1")]
        )
        let hostWithHelper = CompanionHost(
            id: hostID,
            name: "Desktop Alpha",
            endpoint: "https://alpha.local",
            connection: .connected,
            projects: [.init(id: "p1", name: "Proj", agents: [worker1, helperA], path: "/p1")]
        )

        let resolverWithout = CompanionSenderResolver(host: hostWithoutHelper, hosts: [hostWithoutHelper])
        let resolverWith = CompanionSenderResolver(host: hostWithHelper, hosts: [hostWithHelper])
        #expect(resolverWithout != resolverWith, "Full resolver changes when a bystander helper appears")

        // When settled rows reference no senders, both project to an identical empty resolver.
        #expect(resolverWithout.scoped(agentIDs: [], names: []) == resolverWith.scoped(agentIDs: [], names: []))

        // When settled rows reference only worker-1, helper-0-1 appearing/disappearing does not change it.
        let scopedWithout = resolverWithout.scoped(agentIDs: ["worker-1"], names: ["Worker One"])
        let scopedWith = resolverWith.scoped(agentIDs: ["worker-1"], names: ["Worker One"])
        #expect(scopedWithout == scopedWith)
        #expect(scopedWith.resolve(.init(agentID: "worker-1", name: "Worker One"))?.name == "Worker One")

        // When worker-1 itself is renamed, the scoped resolver DOES change and reflects the new name.
        var renamedWorker = worker1
        renamedWorker.name = "Worker One Renamed"
        let hostRenamed = CompanionHost(
            id: hostID,
            name: "Desktop Alpha",
            endpoint: "https://alpha.local",
            connection: .connected,
            projects: [.init(id: "p1", name: "Proj", agents: [renamedWorker], path: "/p1")]
        )
        let resolverRenamed = CompanionSenderResolver(host: hostRenamed, hosts: [hostRenamed])
        let scopedRenamed = resolverRenamed.scoped(agentIDs: ["worker-1"], names: ["Worker One"])
        #expect(scopedRenamed != scopedWithout)
        #expect(scopedRenamed.resolve(.init(agentID: "worker-1", name: "Worker One"))?.name == "Worker One Renamed")
    }

    @Test func senderResolverScopedPreservesRemoteMachineSenders() {
        let hostAID = "00:11:22:33:44:55:66:77:88:99:aa:bb:cc:dd:ee:ff"
        let hostBID = "aa:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99"
        let hostA = CompanionHost(id: hostAID, name: "Alpha", endpoint: "https://alpha.local", connection: .connected, projects: [])
        let remoteAgent = CompanionAgent(
            id: CompanionTarget(hostID: hostBID, projectID: "p2", agentID: "remote-1"),
            name: "Remote Worker",
            subtitle: "",
            status: .idle
        )
        let hostB = CompanionHost(
            id: hostBID,
            name: "Beta",
            endpoint: "https://beta.local",
            connection: .connected,
            projects: [.init(id: "p2", name: "P2", agents: [remoteAgent], path: "/p2")]
        )
        let full = CompanionSenderResolver(host: hostA, hosts: [hostA, hostB])
        let address = "remote-1@\(hostBID)"
        let scoped = full.scoped(agentIDs: [address], names: [])
        let resolved = scoped.resolve(.init(agentID: address, name: "Remote Worker"))
        #expect(resolved?.name == "Remote Worker on Beta")
    }

    @Test @MainActor func transcriptExpansionBumpsLayoutVersionOnlyOnActualToggle() {
        let expansion = CompanionTranscriptExpansion()
        #expect(expansion.layoutVersion == 0)
        let part = expansion.state(key: "tool:t1")
        #expect(expansion.layoutVersion == 0)

        part.open = true
        #expect(expansion.layoutVersion == 1)

        // Assigning the same value must not spuriously bump layoutVersion.
        part.open = true
        #expect(expansion.layoutVersion == 1)

        part.open = false
        #expect(expansion.layoutVersion == 2)
    }
}
