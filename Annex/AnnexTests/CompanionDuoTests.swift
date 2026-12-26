import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Testing
@testable import ClubhouseGo

@MainActor @Suite struct CompanionDuoTests {
    private let agent = CompanionTarget(hostID: "mac", projectID: "go", agentID: "river")

    @Test func foldingRestoresTheWholePathOfEveryTab() {
        let project = CompanionProjectTarget(hostID: "mac", projectID: "go")
        var navigation = CompanionNavigation()
        for tab in [CompanionTab.home, .needsYou, .search] {
            navigation.select(tab)
            navigation.setPath([.project(project), .agent(agent)], for: tab, hosts: [])
            #expect(navigation.stackPath(tab, split: true) == [.project(project)])
            #expect(navigation.visibleAgent == agent)
            #expect(navigation.stackPath(tab, split: false) == [.project(project), .agent(agent)])
        }
    }

    @Test func inspectorOnlyOpensAlongsideItsOwnConversation() {
        var navigation = CompanionNavigation()
        var duo = CompanionDuoPresentation()
        let shell = CompanionDuoPresentation.Inspector.terminal(agent)
        duo.split = true
        #expect(duo.present(shell, in: navigation) == false)
        navigation.open(agent, hosts: [])
        duo.split = false
        #expect(duo.present(shell, in: navigation) == false)
        duo.split = true
        let other = CompanionTarget(hostID: "other", projectID: "go", agentID: "river")
        #expect(duo.present(.terminal(other), in: navigation) == false)
        let request = CompanionRootContentPreviewRequest(reference: .file("README.md"), target: agent,
                                                         archiveLinkRules: nil, loaded: { _ in })
        #expect(duo.present(.file(request), in: navigation) == true)
        #expect(duo.preview?.id == request.id)
        #expect(duo.present(shell, in: navigation) == true)
        #expect(duo.present(.file(request), in: navigation) == false)
        duo.split = false
        #expect(duo.inspector?.target == agent)
        #expect(duo.preview == nil)
    }

    @Test func actualRuntimeCanUseBothCompactAndHingeGeometry() throws {
        let bounds = CGRect(x: 0, y: 0, width: 820, height: 710)
        let crease = CGRect(x: 380, y: 0, width: 26, height: 710)
        let layout = CompanionDuoLayout(safeBounds: bounds, regularWidth: true, divisions: [crease])
        let chat = try #require(layout.detail)
        #expect(chat.minX == crease.maxX)
        #expect(layout.primary.maxX == crease.minX)
        #expect(CompanionDuoLayout(safeBounds: bounds, regularWidth: false).detail == nil)
    }
}
