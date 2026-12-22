import SwiftUI
import WebKit
import CryptoKit

/// Transient, bounded snapshots. No source or WebKit instance survives a render.
@MainActor enum CompanionHTMLThumbnail {
    static let maximumSourceBytes = 512 * 1024
    private(set) static var cache: [String: Data] = [:]
    private static var order: [String] = []
    private static var active: UUID?
    private static weak var thumbnailCoordinator: CompanionHTMLSandbox.Coordinator?
    private static weak var foregroundCoordinator: CompanionHTMLSandbox.Coordinator?
    private static var foregroundAdmissions = 0
    /// Nil while a foreground preview is live; a changed value means one was admitted in between.
    static var idleForegroundEpoch: Int? { foregroundCoordinator?.retired == false ? nil : foregroundAdmissions }
    /// Foreground admission wins synchronously, before its coordinator reaches the single-owner gate.
    static func admitForeground(_ coordinator: CompanionHTMLSandbox.Coordinator) {
        thumbnailCoordinator?.retire()
        thumbnailCoordinator = nil; active = nil
        foregroundCoordinator = coordinator
        foregroundAdmissions += 1
    }
    static func key(path: String, source: String, dark: Bool) -> String {
        CompanionRawPath(path).hexKey + ":" + String(dark) + ":" + SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    static func remember(_ bytes: Data, for key: String) {
        guard bytes.count <= 64 * 1024 else { return }
        order.removeAll { $0 == key }; order.append(key)
        while order.count > 24 { cache.removeValue(forKey: order.removeFirst()) }
        cache[key] = bytes
    }
    /// `launchTimeout` bounds WebKit startup up to the first document request; `timeout` starts after it,
    /// so a cold helper-process launch does not consume the load and snapshot budget (#1303).
    static func render(path: String, source: String, dark: Bool, timeout: TimeInterval = 4, queueTimeout: TimeInterval = 12,
                       launchTimeout: TimeInterval = 8,
                       afterAdmission: @MainActor (CompanionHTMLSandbox.Coordinator) async -> Void = { _ in },
                       afterSnapshot: @MainActor () async -> Void = {}) async -> Data? {
        guard source.utf8.count <= maximumSourceBytes, timeout > 0, queueTimeout > 0, launchTimeout > 0 else { return nil }
        let key = key(path: path, source: source, dark: dark)
        if let hit = cache[key] { remember(hit, for: key); return hit }
        // Admission is bounded separately; other cards do not spend this card's execution budget.
        // Every wait here polls on ContinuousClock: cancellation, retirement, takeover and the deadline have no callback.
        let queueDeadline = ContinuousClock.now.advanced(by: .seconds(queueTimeout))
        while active != nil {
            guard !Task.isCancelled, ContinuousClock.now < queueDeadline else { return nil }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return nil }
        }
        guard !Task.isCancelled, ContinuousClock.now < queueDeadline, foregroundCoordinator?.retired != false else { return nil }
        let launchDeadline = ContinuousClock.now.advanced(by: .seconds(launchTimeout))
        // Recheck after admission: another visible card may have populated this entry.
        if let hit = cache[key] { remember(hit, for: key); return hit }
        let token = UUID(); active = token
        var snapshot: Data?
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { _ in })
        thumbnailCoordinator = coordinator
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator, scripts: false)
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 640)
        view.overrideUserInterfaceStyle = dark ? .dark : .light
        defer {
            coordinator.retire()
            if active == token { active = nil; thumbnailCoordinator = nil }
        }
        coordinator.update(source: source)
        await afterAdmission(coordinator)
        // The scheme handler reports receipt: WebKit has launched and requested the document.
        while !coordinator.document.served {
            guard !Task.isCancelled, active == token, !coordinator.retired, ContinuousClock.now < launchDeadline else { return nil }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return nil }
        }
        guard ContinuousClock.now < launchDeadline else { return nil }
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        // Native loading must then finish before snapshotting.
        while view.isLoading {
            guard !Task.isCancelled, active == token, !coordinator.retired, ContinuousClock.now < deadline else { return nil }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return nil }
        }
        guard !Task.isCancelled, active == token, !coordinator.retired, ContinuousClock.now < deadline else { return nil }
        let configuration = WKSnapshotConfiguration()
        configuration.rect = view.bounds
        configuration.snapshotWidth = 195
        view.takeSnapshot(with: configuration) { image, _ in
            guard active == token, !coordinator.retired, ContinuousClock.now < deadline else { return }
            snapshot = image?.jpegData(compressionQuality: 0.65)
        }
        while snapshot == nil {
            guard !Task.isCancelled, active == token, !coordinator.retired, ContinuousClock.now < deadline else { return nil }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return nil }
        }
        await afterSnapshot()
        guard !Task.isCancelled, active == token, !coordinator.retired, ContinuousClock.now < deadline else { return nil }
        guard let bytes = snapshot, bytes.count <= 64 * 1024 else { return nil }
        remember(bytes, for: key)
        return bytes
    }
}
