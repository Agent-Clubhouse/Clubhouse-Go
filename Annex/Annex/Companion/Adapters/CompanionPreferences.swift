import Foundation
import Observation
#if canImport(UIKit)
import UIKit
#endif

/// Per-device choices: project order, pins and idle projects, the last tab and desktop, and this phone's name.
/// Only the name leaves the phone, as the alias a desktop shows for it.
@MainActor @Observable final class CompanionPreferences {
    // ARC-only teardown; reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}
    private enum Key {
        static let lastTab = "companion.lastTab"
        static let recentAgents = "companion.recentAgents"
        static let dispatcherDesktops = "companion.dispatcherDesktops"
        static let projectSort = "companion.projectSort"
        static let projectOrder = "companion.projectOrder"
        static let lastDispatcherHost = "companion.lastDispatcherHostID"
        static let lastHost = "companion.lastHostID"
        static let deviceName = "companion.deviceName"
        static let pinnedProjects = "companion.pinnedProjects"
        static let inactiveProjects = "companion.inactiveProjects"
        static let projectActivity = "companion.projectActivity"
        static let idleDays = "companion.idleDays"
        static let idleExpanded = "companion.idleExpanded"
        static let collapsedAgents = "companion.collapsedAgents"
        static let expandedFolds = "companion.expandedFolds"
    }
    @ObservationIgnored let appearanceCache: CompanionAppearanceCache
    @ObservationIgnored let lastSeenCache: CompanionLastSeenCache
    private(set) var clearedAppearanceHostIDs: Set<String> = []
    private(set) var cachedAppearances: [String: CompanionHostAppearance]
    @ObservationIgnored private var appearanceRevision: Int
    @ObservationIgnored private let defaults: UserDefaults
    /// The system's name for this phone (overridable in tests). Without the user-assigned-device-name entitlement iOS reports only "iPhone".
    let systemDeviceName: String

    var lastTab: CompanionTab {
        didSet {
            if oldValue != lastTab || defaults.string(forKey: Key.lastTab) != lastTab.rawValue {
                defaults.set(lastTab.rawValue, forKey: Key.lastTab)
            }
        }
    }
    /// Last three distinct agents opened on this device, newest first. No transcript is retained here.
    private(set) var recentAgents: [CompanionTarget] {
        didSet { defaults.set(try? JSONEncoder().encode(recentAgents), forKey: Key.recentAgents) }
    }
    func recordOpenedAgent(_ target: CompanionTarget) {
        guard recentAgents.first != target else { return }
        recentAgents = Array(([target] + recentAgents.filter { $0 != target }).prefix(3))
    }
    func retainRecentAgents(on pairedHostIDs: Set<String>) {
        let retained = recentAgents.filter { pairedHostIDs.contains($0.hostID) }
        if retained != recentAgents { recentAgents = retained }
    }
    /// Only a connected catalog confirms disposal. A reconnect's missing rows do not.
    func pruneRecentAgents(hosts: [CompanionHost]) {
        let catalogs = Dictionary(hosts.filter { $0.connection == .connected && $0.hasLoadedCatalog }.map { ($0.id, Set($0.allAgents.map(\.id))) },
                                  uniquingKeysWith: { first, _ in first })
        let retained = recentAgents.filter { target in catalogs[target.hostID].map { $0.contains(target) } ?? true }
        if retained != recentAgents { recentAgents = retained }
    }
    private var savedDispatcherDesktops: [CompanionDispatcherDesktop]?
    var dispatcherDesktops: [CompanionDispatcherDesktop]? {
        get { savedDispatcherDesktops }
        set {
            // Sanitize before mutating storage; an observed didSet must not call its own setter.
            let next = newValue?.map { clearedAppearanceHostIDs.contains($0.id) ? $0.clearingAppearance : $0 }
            guard next != savedDispatcherDesktops else { return }
            savedDispatcherDesktops = next
            defaults.set(try? JSONEncoder().encode(next), forKey: Key.dispatcherDesktops)
        }
    }
    var projectSort: CompanionProjectSort { didSet { defaults.set(projectSort.rawValue, forKey: Key.projectSort) } }
    var projectOrder: [String] { didSet { defaults.set(projectOrder, forKey: Key.projectOrder) } }
    /// The desktop you last opened an agent on. Screens that span desktops take its theme.
    var lastHostID: String? { didSet { if oldValue != lastHostID { defaults.set(lastHostID, forKey: Key.lastHost) } } }
    /// Dispatch restores independently of the most recent Home/search agent.
    var lastDispatcherHostID: String? { didSet { if oldValue != lastDispatcherHostID { defaults.set(lastDispatcherHostID, forKey: Key.lastDispatcherHost) } } }
    /// What desktops call this phone, as typed. Starts as the system name and is saved once edited.
    var deviceName: String { didSet { defaults.set(deviceName, forKey: Key.deviceName) } }
    /// Projects pinned to the top of Home, by `CompanionProjectEntry.orderKey`.
    var pinnedProjects: [String] { didSet { defaults.set(pinnedProjects, forKey: Key.pinnedProjects) } }
    /// Projects marked inactive here. They stay in the idle section until marked active.
    var inactiveProjects: [String] { didSet { defaults.set(inactiveProjects, forKey: Key.inactiveProjects) } }
    /// When a project was last marked active here, which counts as activity for the idle rule.
    var projectActivity: [String: Date] {
        didSet { defaults.set(projectActivity.mapValues(\.timeIntervalSince1970), forKey: Key.projectActivity) }
    }
    /// Days without activity before an unpinned project folds into "N idle projects"; 0 is never.
    var idleDays: Int { didSet { defaults.set(idleDays, forKey: Key.idleDays) } }
    /// Whether the "N idle projects" section is open.
    var idleExpanded: Bool { didSet { defaults.set(idleExpanded, forKey: Key.idleExpanded) } }

    /// Host and agent identity, independent of the project an agent currently belongs to.
    var collapsedAgentKeys: Set<String> { didSet { defaults.set(Array(collapsedAgentKeys), forKey: Key.collapsedAgents) } }
    var expandedFolds: Set<String> { didSet { defaults.set(Array(expandedFolds), forKey: Key.expandedFolds) } }

    private static func agentKey(_ target: CompanionTarget) -> String { "\(target.hostID)\u{1F}\(target.agentID)" }
    func isAgentCollapsed(_ target: CompanionTarget) -> Bool { collapsedAgentKeys.contains(Self.agentKey(target)) }
    func toggleAgentCollapsed(_ target: CompanionTarget) {
        let key = Self.agentKey(target)
        if !collapsedAgentKeys.insert(key).inserted { collapsedAgentKeys.remove(key) }
    }
    func collapsedAgents(in rows: [CompanionAgentTreeRow]) -> Set<CompanionTarget> {
        Set(rows.lazy.filter { self.isAgentCollapsed($0.id) }.map(\.id))
    }
    func toggleFold(_ key: String) {
        if !expandedFolds.insert(key).inserted { expandedFolds.remove(key) }
    }
    /// Offline/reconnecting catalogs are not evidence of disposal. Other hosts' preferences survive.
    func pruneAgentCollapse(hosts: [CompanionHost]) {
        var next = collapsedAgentKeys
        for host in hosts where host.connection == .connected && host.hasLoadedCatalog {
            let prefix = "\(host.id)\u{1F}"
            let live = Set(host.projects.flatMap(\.agents).map { Self.agentKey($0.id) })
            next = next.filter { !$0.hasPrefix(prefix) || live.contains($0) }
        }
        if next != collapsedAgentKeys { collapsedAgentKeys = next }
    }

    init(defaults: UserDefaults = .standard, systemDeviceName: String? = nil) {
        self.defaults = defaults
        appearanceCache = CompanionAppearanceCache(defaults: defaults)
        lastSeenCache = CompanionLastSeenCache(defaults: defaults)
        cachedAppearances = appearanceCache.read()
        appearanceRevision = appearanceCache.revision
        self.systemDeviceName = systemDeviceName ?? Self.currentDeviceName()
        lastTab = CompanionTab.restored(defaults.string(forKey: Key.lastTab))
        recentAgents = Array((defaults.data(forKey: Key.recentAgents).flatMap { try? JSONDecoder().decode([CompanionTarget].self, from: $0) } ?? []).prefix(3))
        savedDispatcherDesktops = defaults.data(forKey: Key.dispatcherDesktops).flatMap { try? JSONDecoder().decode([CompanionDispatcherDesktop].self, from: $0) }
        deviceName = defaults.string(forKey: Key.deviceName) ?? self.systemDeviceName
        projectSort = defaults.string(forKey: Key.projectSort).flatMap(CompanionProjectSort.init(rawValue:)) ?? .recent
        projectOrder = defaults.stringArray(forKey: Key.projectOrder) ?? []
        lastHostID = defaults.string(forKey: Key.lastHost)
        lastDispatcherHostID = (defaults.object(forKey: Key.lastDispatcherHost) as? String).flatMap { $0.isEmpty ? nil : $0 }
        pinnedProjects = defaults.stringArray(forKey: Key.pinnedProjects) ?? []
        inactiveProjects = defaults.stringArray(forKey: Key.inactiveProjects) ?? []
        projectActivity = ((defaults.dictionary(forKey: Key.projectActivity) as? [String: Double]) ?? [:]).mapValues(Date.init(timeIntervalSince1970:))
        idleDays = (defaults.object(forKey: Key.idleDays) as? Int) ?? CompanionIdleRule.defaultDays
        idleExpanded = defaults.bool(forKey: Key.idleExpanded)
        collapsedAgentKeys = Set(defaults.stringArray(forKey: Key.collapsedAgents) ?? [])
        expandedFolds = Set(defaults.stringArray(forKey: Key.expandedFolds) ?? [])
        defaults.removeObject(forKey: "companion.startScreen")
        defaults.removeObject(forKey: "companion.htmlRemoteGrants.v1") // Remote-content permissions that no build could use.
        if defaults.string(forKey: Key.lastTab) == "agents" { defaults.set(lastTab.rawValue, forKey: Key.lastTab) }
    }

    /// The name sent as `alias` when pairing: trimmed, never empty, and within the desktop's 128-character limit.
    var pairingAlias: String {
        let typed = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = systemDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        return String((typed.isEmpty ? (fallback.isEmpty ? "Device" : fallback) : typed).prefix(128))
    }

    /// Keeps the name that was used to pair, so a desktop and this phone agree on it.
    func saveDeviceName() { deviceName = pairingAlias }

    static func currentDeviceName() -> String {
        #if canImport(UIKit)
        UIDevice.current.name
        #else
        ProcessInfo.processInfo.hostName
        #endif
    }

    /// Records a new order from a drag, keeping projects that aren't shown right now (offline desktops) in place.
    func setProjectOrder(_ visible: [String]) {
        let hidden = projectOrder.filter { !visible.contains($0) }
        projectOrder = visible + hidden
    }

    var idleRule: CompanionIdleRule { .init(days: idleDays, pinned: Set(pinnedProjects), inactive: Set(inactiveProjects)) }

    func isPinned(_ key: String) -> Bool { pinnedProjects.contains(key) }

    func togglePinned(_ key: String) {
        if isPinned(key) { pinnedProjects.removeAll { $0 == key } } else { pinnedProjects.append(key) }
    }

    /// Folds a project into the idle section now, until it is marked active. Pinned projects can't be (unpin first).
    func markInactive(_ key: String) {
        guard !isPinned(key), !inactiveProjects.contains(key) else { return }
        inactiveProjects.append(key)
    }

    /// Brings a project out of the idle section: clears a mark, and counts as activity now.
    func markActive(_ key: String, at date: Date = Date()) {
        inactiveProjects.removeAll { $0 == key }
        projectActivity[key] = date
    }

    func refreshAppearanceCache() {
        let revision = appearanceCache.revision
        guard revision != appearanceRevision else { return }
        appearanceRevision = revision
        let next = appearanceCache.read()
        if next != cachedAppearances { cachedAppearances = next }
        // Only a fresh service report can repopulate a removed cache entry.
        clearedAppearanceHostIDs.subtract(next.keys)
    }
    func retainAppearance(on hostIDs: Set<String>) {
        appearanceCache.retain(hostIDs: hostIDs)
        clearedAppearanceHostIDs.formIntersection(hostIDs)
        refreshAppearanceCache()
    }
    func clearAppearance(hostID: String) {
        clearedAppearanceHostIDs.insert(hostID)
        appearanceCache.remove(hostID: hostID)
        refreshAppearanceCache()
        if let desktops = dispatcherDesktops {
            dispatcherDesktops = desktops.map { desktop in
                guard desktop.id == hostID else { return desktop }
                return desktop.clearingAppearance
            }
        }
    }

    /// The colors a desktop sent, or the Clubhouse default until it has.
    func theme(forHost hostID: String?, hosts: [CompanionHost]) -> CompanionDesktopTheme {
        if let hostID, let cached = cachedAppearances[hostID],
           !hosts.contains(where: { $0.id == hostID && $0.connection == .connected }) { return cached.theme }
        return hosts.first { $0.id == hostID }?.theme ?? hostID.flatMap { cachedAppearances[$0]?.theme } ?? .clubhouse
    }

    func theme(forHost hostID: String?, metadata: CompanionHostMetadata?) -> CompanionDesktopTheme {
        if let hostID, let cached = cachedAppearances[hostID], metadata?.connection != .connected { return cached.theme }
        return metadata?.theme ?? hostID.flatMap { cachedAppearances[$0]?.theme } ?? .clubhouse
    }

    /// The theme for screens that cover every desktop.
    func sharedTheme(hosts: [CompanionHost]) -> CompanionDesktopTheme {
        let preferred = lastTab == .dispatcher ? (lastDispatcherHostID ?? lastHostID) : lastHostID
        let host = preferred.flatMap { id in hosts.contains(where: { $0.id == id }) || cachedAppearances[id] != nil ? id : nil } ?? hosts.first?.id
        return theme(forHost: host, hosts: hosts)
    }

    func sharedTheme(hostThemes: [CompanionHostThemeEntry]) -> CompanionDesktopTheme {
        let preferred = lastTab == .dispatcher ? (lastDispatcherHostID ?? lastHostID) : lastHostID
        let hostID = preferred.flatMap { id in hostThemes.contains(where: { $0.id == id }) || cachedAppearances[id] != nil ? id : nil } ?? hostThemes.first?.id
        if let hostID, let cached = cachedAppearances[hostID],
           !hostThemes.contains(where: { $0.id == hostID && $0.isConnected }) { return cached.theme }
        return hostThemes.first { $0.id == hostID }?.theme ?? hostID.flatMap { cachedAppearances[$0]?.theme } ?? .clubhouse
    }
}
