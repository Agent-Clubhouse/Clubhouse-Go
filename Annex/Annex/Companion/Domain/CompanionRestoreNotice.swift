import Foundation

/// Whether a cold launch shows the floating "Restoring computers…" capsule (#1010).
///
/// The capsule sits over the top of the screen. Once something cached is on screen it only covers that screen's
/// title: cached computers on Home, Needs you and Search (they carry their own connection state), or a cached
/// Dispatcher when Dispatch is the visible tab (it has its own loading state). With nothing cached, it's the only
/// sign that saved pairings are being restored, so it stays.
enum CompanionRestoreNotice {
    static func shows(isRestoring: Bool, hasHosts: Bool, tab: CompanionTab, hasCachedDispatcher: Bool) -> Bool {
        guard isRestoring, !hasHosts else { return false }
        return !(tab == .dispatcher && hasCachedDispatcher)
    }
}
