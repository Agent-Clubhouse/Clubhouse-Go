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

    @Test func sidebarProjectPushAndPopKeepTheSelectedChatAndInspectorTarget() {
        let page = CompanionProjectTarget(hostID: "mac", projectID: "other")
        var navigation = CompanionNavigation()
        navigation.open(agent, hosts: [])
        let file = CompanionRootContentPreviewRequest(reference: .file("README.md"), target: agent,
                                                      archiveLinkRules: nil, loaded: { _ in })
        for inspector in [CompanionDuoPresentation.Inspector.terminal(agent), .file(file), .artifacts(agent)] {
            var duo = CompanionDuoPresentation(split: true)
            #expect(duo.present(inspector, in: navigation) == true)
            #expect(navigation.setStackPath([.project(page)], for: .home, split: true, hosts: []) == true)
            #expect(navigation.stackPath(.home, split: true) == [.project(page)])
            #expect(navigation.visibleAgent == duo.inspector?.target)
            #expect(navigation.stackPath(.home, split: false) == [.project(page), .agent(agent)])
            #expect(navigation.setStackPath([], for: .home, split: true, hosts: []) == true)
            #expect(navigation.visibleAgent == agent)
            #expect(duo.inspector?.target == agent)
            #expect(navigation.stackPath(.home, split: true).isEmpty)
        }
        // The same pop on the folded display really does leave the chat.
        #expect(navigation.setStackPath([], for: .home, split: false, hosts: []) == true)
        #expect(navigation.visibleAgent == nil)
    }

    @Test func repeatedAgentLinksNeverPushAChatOntoTheSidebar() {
        let project = CompanionProjectTarget(hostID: "mac", projectID: "go")
        let other = CompanionTarget(hostID: "mac", projectID: "go", agentID: "maple")
        var navigation = CompanionNavigation()
        for tab in [CompanionTab.home, .needsYou, .search] {
            navigation.select(tab)
            let selection: [CompanionRoute] = [.project(project), .agent(agent)]
            #expect(navigation.setStackPath(selection, for: tab, split: true, hosts: []) == true)
            #expect(navigation.setStackPath(selection, for: tab, split: true, hosts: []) == false)
            #expect(navigation.setStackPath(selection + [.agent(agent)], for: tab, split: true, hosts: []) == false)
            #expect(navigation.stackPath(tab, split: false) == selection)
            #expect(navigation.setStackPath(selection + [.agent(other)], for: tab, split: true, hosts: []) == true)
            #expect(navigation.stackPath(tab, split: true) == [.project(project)])
            #expect(navigation.stackPath(tab, split: false) == [.project(project), .agent(other)])
            #expect(navigation.visibleAgent == other)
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
        #expect(duo.presentInDetail(.artifacts(agent)) == false)
        duo.split = true
        let other = CompanionTarget(hostID: "other", projectID: "go", agentID: "river")
        #expect(duo.present(.terminal(other), in: navigation) == false)
        #expect(duo.present(.artifacts(other), in: navigation) == false)
        let request = CompanionRootContentPreviewRequest(reference: .file("README.md"), target: agent,
                                                         archiveLinkRules: nil, loaded: { _ in })
        #expect(duo.present(.file(request), in: navigation) == true)
        #expect(duo.preview?.id == request.id)
        #expect(duo.present(shell, in: navigation) == true)
        #expect(duo.present(.file(request), in: navigation) == false)
        #expect(duo.presentInDetail(.artifacts(agent)) == false)
        duo.split = false
        #expect(duo.inspector?.target == agent)
        #expect(duo.preview == nil)
    }

    @Test func actualRuntimeCanUseBothCompactAndHingeGeometry() throws {
        let bounds = CGRect(x: 0, y: 0, width: 820, height: 710)
        let crease = CGRect(x: 380, y: 0, width: 26, height: 710)
        let layout = CompanionDuoLayout(safeBounds: bounds, divisions: [crease])
        let chat = try #require(layout.detail)
        #expect(chat.minX == crease.maxX)
        #expect(layout.primary.maxX == crease.minX)
        #expect(CompanionDuoLayout(safeBounds: bounds).detail == nil)
    }
}
