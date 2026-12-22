import SwiftUI

/// Redraws relative last-seen text each minute, only while there is a time to age. A computer that stays off sends no
/// updates, so nothing else would move "last seen 1m ago" along.
struct CompanionLastSeenClock<Content: View>: View {
    let isActive: Bool
    @ViewBuilder let content: (Date) -> Content

    var body: some View {
        // The schedule's first date is the start of the current minute, up to 59 s ago: it only prompts the redraw.
        if isActive { TimelineView(.everyMinute) { content(max($0.date, Date())) } }
        else { content(Date()) }
    }
}

/// The computer behind this content has settled as offline: cached turns and tools keep their place without spinning.
private struct CompanionHostOfflineKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var companionHostOffline: Bool {
        get { self[CompanionHostOfflineKey.self] }
        set { self[CompanionHostOfflineKey.self] = newValue }
    }
}

/// "Offline · last seen 4h ago" for one computer, kept current.
struct CompanionOfflineLabel: View {
    let connection: CompanionConnection
    let lastSeen: Date?

    static func text(_ connection: CompanionConnection, lastSeen: Date?, now: Date = Date()) -> String {
        [connection.label, connection == .offline ? CompanionLastSeen.text(lastSeen, now: now) : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }
    var body: some View {
        CompanionLastSeenClock(isActive: connection == .offline && lastSeen != nil) { now in
            Text(Self.text(connection, lastSeen: lastSeen, now: now))
        }
    }
}

/// A read from one computer. It spins only while that computer could answer; once it settles as offline, the same
/// place says so and offers Retry. The read itself still ends, succeeds or restarts under its owner.
struct CompanionHostLoadingView: View {
    let title: String
    let store: CompanionStore
    let hostID: String?

    init(_ title: String, store: CompanionStore, hostID: String?) {
        self.title = title; self.store = store; self.hostID = hostID
    }

    var body: some View {
        if let hostID, let host = store.hostMetadata(forHostID: hostID), host.connection == .offline {
            VStack(spacing: 8) {
                Label { CompanionOfflineLabel(connection: host.connection, lastSeen: host.lastSeen) }
                    icon: { Image(systemName: "wifi.slash") }
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("host-loading-offline-\(hostID)")
                CompanionConnectionRetryButton(store: store, hostID: hostID)
            }
        } else {
            ProgressView(title)
        }
    }
}

/// An explicit reconnect of one computer. The brief Connecting state it starts replaces this button.
struct CompanionConnectionRetryButton: View {
    let store: CompanionStore
    let hostID: String

    var body: some View {
        Button("Retry") { Task { await store.reconnect(hostID: hostID) } }
            .accessibilityLabel("Retry \(store.hostMetadata(forHostID: hostID)?.name ?? "computer")")
            .accessibilityIdentifier("host-connection-retry-\(hostID)")
    }
}

/// A whole page whose computer is unreachable and has nothing cached to show in its place.
struct CompanionHostUnavailableView: View {
    let store: CompanionStore
    let host: CompanionHostMetadata

    var body: some View {
        ContentUnavailableView {
            Label { CompanionOfflineLabel(connection: host.connection, lastSeen: host.lastSeen) }
                icon: { Image(systemName: "wifi.exclamationmark") }
        } description: {
            Text(host.connection.detail)
        } actions: {
            CompanionConnectionRetryButton(store: store, hostID: host.id)
        }
    }
}

/// A Dispatcher known from an earlier session whose computer hasn't sent it yet.
struct CompanionDispatcherCachedView: View {
    let store: CompanionStore
    let desktop: CompanionDispatcherDesktop

    var body: some View {
        VStack(spacing: 20) {
            CompanionIdentityFace(name: desktop.displayName, color: desktop.color,
                                  emoji: desktop.emoji, icon: desktop.icon, size: 72, cachedOnly: true)
            Text(desktop.displayName).font(.headline)
            if let host = store.hostMetadata(forHostID: desktop.id), !host.connection.isRecovering, !host.connection.canOperate {
                VStack(spacing: 8) {
                    Text(desktop.name).font(.caption).foregroundStyle(.secondary)
                    CompanionOfflineLabel(connection: host.connection, lastSeen: host.lastSeen)
                        .font(.subheadline).foregroundStyle(.secondary)
                        .accessibilityIdentifier("dispatcher-cached-offline")
                    CompanionConnectionRetryButton(store: store, hostID: desktop.id)
                }
            } else {
                VStack(spacing: 20) {
                    ProgressView("Loading the Dispatcher…")
                    Text("Waiting for \(desktop.name)").font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("dispatcher-cached-loading")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .companionBackground()
    }
}
