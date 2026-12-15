import Foundation
import ClubhouseTransport

enum CompanionTab: String, CaseIterable, Sendable {
    case home, dispatcher, needsYou, search
    /// Migrate saved Agents preferences without keeping a retired navigation case.
    static func restored(_ raw: String?) -> Self {
        raw == "agents" ? .search : raw.flatMap(Self.init(rawValue:)) ?? .home
    }
}

/// Only desktop-reported on state is cached. No transcript or command permissions live in preferences.
struct CompanionDispatcherDesktop: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var name: String
    var displayName: String
    var target: CompanionTarget?
    var icon: CompanionIconReference?
    var color: String?
    var emoji: String?

    var accessibilityLabel: String { "\(displayName) on \(name)" }

    init?(host: CompanionHost) {
        guard let dispatcher = host.dispatcher, dispatcher.isVisible else { return nil }
        id = host.id
        name = host.name
        displayName = host.dispatcherDisplayName
        target = dispatcher.liveAgent?.id
        icon = host.dispatcherAgent?.icon
        color = host.dispatcherAgent?.color
        emoji = host.dispatcherAgent?.emoji
    }

    var clearingAppearance: Self {
        var next = self
        next.icon = nil; next.color = nil; next.emoji = nil
        return next
    }

    private enum CodingKeys: String, CodingKey { case id, name, displayName, target, icon, color, emoji }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        // Older preferences cached only the machine name.
        displayName = CompanionDispatcher.chatDisplayName(try container.decodeIfPresent(String.self, forKey: .displayName))
        target = try container.decodeIfPresent(CompanionTarget.self, forKey: .target)
        let savedIcon = try container.decodeIfPresent(CompanionIconReference.self, forKey: .icon)
        icon = savedIcon.flatMap { $0.host == id && CompanionIconMetadata.validVersion($0.version) ? $0 : nil }
        color = try container.decodeIfPresent(String.self, forKey: .color)
        emoji = try container.decodeIfPresent(String.self, forKey: .emoji)
    }
}

/// Each launch restores the last tab, not its navigation stack. Foregrounding keeps the current session.
/// A saved Dispatch tab with no cached desktop report can resolve once, until any user interaction.
struct CompanionNavigation: Equatable {
    private(set) var tab: CompanionTab = .home
    private(set) var baseTab: CompanionTab = .home
    var paths: [CompanionTab: [CompanionRoute]] = [:]
    private(set) var dispatcherDesktops: [CompanionDispatcherDesktop]
    private(set) var dispatcherHostID: String?
    var dispatcherReplies = CompanionDispatcherReplies()
    private var awaitingFirstReport: Bool
    private var observedHostIDs: Set<String> = []
    private var pendingDispatcherLink: CompanionTarget?

    init(lastTab: CompanionTab = .home, cached: [CompanionDispatcherDesktop]? = nil, lastHostID: String? = nil, lastDispatcherHostID: String? = nil) {
        dispatcherDesktops = cached ?? []
        let preferred = lastDispatcherHostID ?? lastHostID
        dispatcherHostID = cached?.first { $0.id == preferred }?.id ?? cached?.first?.id ?? preferred
        awaitingFirstReport = lastTab == .dispatcher && cached == nil
        if tabs.contains(lastTab) { tab = lastTab; baseTab = lastTab }
        else if lastTab == .dispatcher && hasDispatcher { tab = .dispatcher }
    }

    var tabs: [CompanionTab] { [.home, .needsYou, .search] }
    var hasDispatcher: Bool { !dispatcherDesktops.isEmpty }
    var isDispatcherPresented: Bool { tab == .dispatcher }
    mutating func closeDispatcher() {
        guard isDispatcherPresented else { return }
        interact()
        tab = baseTab
    }
    var dispatcherTarget: CompanionTarget? { dispatcherDesktops.first { $0.id == dispatcherHostID }?.target }
    /// Resolve from the visible desktop's current catalog, rather than a cached desktop label or another chat.
    func dispatcherTitle(hosts: [CompanionHost]) -> String {
        hosts.first { $0.id == dispatcherHostID }?.dispatcherDisplayName
            ?? dispatcherDesktops.first { $0.id == dispatcherHostID }?.displayName ?? CompanionDispatcher.name
    }
    func dispatcherTitle(metadata: CompanionHostMetadata?) -> String {
        metadata?.dispatcherDisplayName
            ?? dispatcherDesktops.first { $0.id == dispatcherHostID }?.displayName ?? CompanionDispatcher.name
    }
    var visibleAgent: CompanionTarget? { paths[tab]?.last?.agent ?? (tab == .dispatcher && (paths[tab] ?? []).isEmpty ? dispatcherTarget : nil) }
    mutating func interact() { awaitingFirstReport = false; pendingDispatcherLink = nil }

    mutating func select(_ tab: CompanionTab) {
        interact()
        pendingDispatcherLink = nil
        if tab == .dispatcher {
            if hasDispatcher { self.tab = .dispatcher }
        } else if tabs.contains(tab) {
            self.tab = tab
            baseTab = tab
        }
    }

    /// A tab-control intent belongs to the source tab. Restoration, deep links and repeated
    /// selection of the active tab are not tab switches. Keep programmatic select(_:) silent.
    mutating func selectFromTabBar(_ requested: CompanionTab) -> AnnexUIAction? {
        let source = tab
        let available = tabs.contains(requested) || (requested == .dispatcher && hasDispatcher)
        select(requested)
        guard available, source != tab else { return nil }
        let screen: AnnexUIAction.Screen = switch source {
        case .home: .home
        case .dispatcher: .dispatcher
        case .needsYou: .needsYou
        case .search: .search
        }
        let control: AnnexUIAction.Control = switch tab {
        case .home: .homeTab
        case .dispatcher: .dispatcherTab
        case .needsYou: .needsYouTab
        case .search: .searchTab
        }
        return .init(screen: screen, control: control)
    }

    mutating func chooseDispatcher(hostID: String) {
        guard dispatcherDesktops.contains(where: { $0.id == hostID }) else { return }
        interact()
        dispatcherHostID = hostID
        paths[.dispatcher] = []
    }

    /// Call only with known pairing authority, never an unknown initial catalog.
    /// Saved UI state cannot restore a session-only or forgotten pairing on the next launch.
    mutating func retainPairedDesktops(_ ids: Set<String>) {
        let selectedWasRemoved = dispatcherHostID.map { !ids.contains($0) } ?? false
        dispatcherDesktops.removeAll { !ids.contains($0.id) }
        if selectedWasRemoved {
            dispatcherHostID = dispatcherDesktops.first?.id
            if tab == .dispatcher { tab = baseTab }
        }
        for key in paths.keys { paths[key]?.removeAll { !ids.contains($0.hostID) } }
    }

    mutating func clearAppearance(on hostIDs: Set<String>) {
        dispatcherDesktops = dispatcherDesktops.map { hostIDs.contains($0.id) ? $0.clearingAppearance : $0 }
    }

    mutating func update(hosts: [CompanionHost]) {
        let previousDispatcherHostID = dispatcherHostID
        let ids = Set(hosts.map(\.id))
        let removed = observedHostIDs.subtracting(ids)
        dispatcherDesktops.removeAll { removed.contains($0.id) }
        observedHostIDs = ids
        for host in hosts {
            // A host with no capabilities yet is unknown, not off. Reconnects keep its last report.
            guard host.dispatcher != nil || host.connection.canOperate else { continue }
            let previous = dispatcherDesktops.first { $0.id == host.id }
            dispatcherDesktops.removeAll { $0.id == host.id }
            if var desktop = CompanionDispatcherDesktop(host: host) {
                // During a reconnect the flags can arrive before the agent catalog.
                if desktop.target == nil { desktop.target = previous?.target }
                dispatcherDesktops.append(desktop)
            }
        }
        dispatcherDesktops.sort {
            let order = $0.displayName.localizedStandardCompare($1.displayName)
            return (order == .orderedSame ? $0.name.localizedStandardCompare($1.name) : order) == .orderedAscending
        }
        // An unknown catalog before the first report cannot invalidate a saved choice.
        // A real report (including removal of all previously observed hosts) still can.
        let canResolve = !removed.isEmpty || hosts.contains { $0.dispatcher != nil || $0.connection.canOperate }
        if !dispatcherDesktops.contains(where: { $0.id == dispatcherHostID }),
           canResolve || !dispatcherDesktops.isEmpty {
            dispatcherHostID = dispatcherDesktops.first?.id
        }
        if awaitingFirstReport, hosts.contains(where: { $0.dispatcher != nil || $0.connection.canOperate }) {
            awaitingFirstReport = false
            if !dispatcherDesktops.isEmpty { tab = .dispatcher }
        }
        // Selection changes in the same value update as visibility, before SwiftUI removes the Tab.
        if tab == .dispatcher, previousDispatcherHostID != nil, !dispatcherDesktops.contains(where: { $0.id == previousDispatcherHostID }) { tab = baseTab }
        if let target = pendingDispatcherLink, hosts.contains(where: { $0.id == target.hostID && $0.dispatcher != nil }) {
            pendingDispatcherLink = nil
            // A notification arriving before the catalog overrides last-tab restoration.
            if dispatcherDesktops.contains(where: { $0.id == target.hostID }) { open(target, hosts: hosts) }
        }
        for key in paths.keys {
            paths[key] = paths[key]?.filter { route in
                !removed.contains(route.hostID)
                    && !(isDispatcher(route.agent, hosts: hosts) && dispatcherDesktops.contains { $0.id == route.hostID })
            }
        }
    }

    mutating func open(_ target: CompanionTarget, hosts: [CompanionHost], projects: [CompanionProjectEntry] = []) {
        interact()
        pendingDispatcherLink = nil
        if isDispatcher(target, hosts: hosts), dispatcherDesktops.contains(where: { $0.id == target.hostID }) {
            for key in paths.keys { paths[key] = paths[key]?.filter { !isDispatcher($0.agent, hosts: hosts) } }
            dispatcherHostID = target.hostID
            paths[.dispatcher] = []
            tab = .dispatcher
        } else {
            // An agent started or woken from its project's page goes on top of it, so Back returns there.
            if case .project(let page)? = paths[tab]?.last, Self.page(page, lists: target, projects: projects) {
                paths[tab]?.append(.agent(target))
            } else {
                paths[tab] = [.agent(target)]
            }
            if isDispatcher(target, hosts: hosts), !hosts.contains(where: { $0.id == target.hostID && $0.dispatcher != nil }) {
                pendingDispatcherLink = target
            }
        }
    }

    /// Whether the project page for `page` shows `target`: its own project, or a linked copy of it.
    private static func page(_ page: CompanionProjectTarget, lists target: CompanionTarget, projects: [CompanionProjectEntry]) -> Bool {
        let own = CompanionProjectTarget(hostID: target.hostID, projectID: target.projectID)
        return page == own || projects.contains { entry in
            let members = entry.members.map(\.id) + entry.linkedMembers.map(\.id)
            return members.contains(page) && members.contains(own)
        }
    }

    mutating func setPath(_ path: [CompanionRoute], for which: CompanionTab, hosts: [CompanionHost]) {
        interact()
        paths[which] = path
        if let target = path.last?.agent, isDispatcher(target, hosts: hosts),
           dispatcherDesktops.contains(where: { $0.id == target.hostID }) { open(target, hosts: hosts) }
    }

    private func isDispatcher(_ target: CompanionTarget?, hosts: [CompanionHost]) -> Bool {
        guard let target else { return false }
        return target.projectID == CompanionDispatcher.defaultProjectID || hosts.contains { $0.isDispatcher(target) } || dispatcherDesktops.contains { $0.target == target }
    }
}

/// What a tab's stack holds: agents' chats, and project pages.
enum CompanionRoute: Hashable {
    case agent(CompanionTarget)
    case project(CompanionProjectTarget)
    var agent: CompanionTarget? { if case .agent(let target) = self { target } else { nil } }
    var isProject: Bool { if case .project = self { true } else { false } }
    var hostID: String {
        switch self { case .agent(let target): target.hostID; case .project(let project): project.hostID }
    }
}

extension CompanionStore {
    /// A project page shows a failed project change itself, so leaving one clears it rather than replaying it as a
    /// Home alert. A failure that arrives under any other page stays, and Home shows it on return.
    func homeStackChanged(from previous: [CompanionRoute], to next: [CompanionRoute]) {
        if previous.contains(where: \.isProject) && !next.contains(where: \.isProject) { dismissNotice(.projectState) }
    }

    /// The same connected-agent, helper-request and grant-request rule as Needs you, restricted to Dispatchers.
    var dispatcherNeedsYouCount: Int {
        hosts.filter(\.connection.canOperate).reduce(0) { count, host in
            let target = host.dispatcher?.liveAgent?.id
            return count + (host.dispatcher?.liveAgent?.status.needsYou == true ? 1 : 0)
                + helperRequests(on: host).filter { $0.agentTarget == target }.count
                + grantRequests(on: host).filter { $0.agentTarget == target }.count
        }
    }
}
