import SwiftUI
import WebKit
import CryptoKit
import ClubhouseTransport

/// Transient, bounded snapshots. No source or WebKit instance survives a render.
@MainActor enum CompanionHTMLThumbnail {
    static let maximumSourceBytes = 512 * 1024
    private static var storage = CompanionBoundedLRU<String, Data>(capacity: 24)
    static var cache: [String: Data] { storage.values }
    private static var active: UUID?
    private static weak var thumbnailCoordinator: CompanionHTMLSandbox.Coordinator?
    private static weak var foregroundCoordinator: CompanionHTMLSandbox.Coordinator?
    private static var foregroundAdmissions = 0
    /// Nil while a foreground preview is live; a changed value means one was admitted in between.
    static var idleForegroundEpoch: Int? { foregroundCoordinator?.retired == false ? nil : foregroundAdmissions }
    private static var backgroundEntries = 0
    private static let backgroundObserver: any NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { appEnteredBackground() }
        }
    /// Nil while the app is in the background; a changed value means it went there in between.
    static var visibleAppEpoch: Int? {
        _ = backgroundObserver
        return UIApplication.shared.applicationState == .background ? nil : backgroundEntries
    }
    /// iOS freezes WebKit in the background, so a render can't finish there. It ends now and is asked for again on return.
    static func appEnteredBackground() {
        backgroundEntries += 1
        thumbnailCoordinator?.retire()
    }
    /// Foreground admission wins synchronously, before its coordinator reaches the single-owner gate.
    static func admitForeground(_ coordinator: CompanionHTMLSandbox.Coordinator) {
        thumbnailCoordinator?.retire()
        thumbnailCoordinator = nil; active = nil
        foregroundCoordinator = coordinator
        foregroundAdmissions += 1
    }
    static func key(path: String, source: String, dark: Bool, stylesheets: CompanionHTMLStylesheets = .init()) -> String {
        let page = CompanionRawPath(path).hexKey + ":" + String(dark) + ":" + SHA256.hash(data: Data(source.utf8)).lowercaseHex
        guard !stylesheets.assets.isEmpty else { return page }
        var digest = SHA256()
        for (name, asset) in stylesheets.assets.sorted(by: { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }) {
            digest.update(data: SHA256.hash(data: Data(name.utf8)).withUnsafeBytes { Data($0) })
            digest.update(data: SHA256.hash(data: asset.bytes).withUnsafeBytes { Data($0) })
        }
        return page + ":" + digest.finalize().lowercaseHex
    }
    static func remember(_ bytes: Data, for key: String) {
        guard bytes.count <= 64 * 1024 else { return }
        storage.set(bytes, for: key)
    }
    /// `launchTimeout` bounds WebKit startup up to the first document request; `timeout` starts after it,
    /// so a cold helper-process launch does not consume the load and snapshot budget (#1303).
    static func render(path: String, source: String, dark: Bool, stylesheets: CompanionHTMLStylesheets = .init(), timeout: TimeInterval = 4, queueTimeout: TimeInterval = 12,
                       launchTimeout: TimeInterval = 8,
                       afterAdmission: @MainActor (CompanionHTMLSandbox.Coordinator) async -> Void = { _ in },
                       afterSnapshot: @MainActor () async -> Void = {}) async -> Data? {
        guard source.utf8.count <= maximumSourceBytes, timeout > 0, queueTimeout > 0, launchTimeout > 0 else { return nil }
        let key = key(path: path, source: source, dark: dark, stylesheets: stylesheets)
        if let hit = cache[key] { remember(hit, for: key); return hit }
        // Admission is bounded separately; other cards do not spend this card's execution budget.
        // Every wait here polls on ContinuousClock: cancellation, retirement, takeover and the deadline have no callback.
        let queueDeadline = ContinuousClock.now.advanced(by: .seconds(queueTimeout))
        while active != nil {
            guard !Task.isCancelled, ContinuousClock.now < queueDeadline else { return nil }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return nil }
        }
        guard !Task.isCancelled, ContinuousClock.now < queueDeadline, visibleAppEpoch != nil, foregroundCoordinator?.retired != false else { return nil }
        let launchDeadline = ContinuousClock.now.advanced(by: .seconds(launchTimeout))
        // Recheck after admission: another visible card may have populated this entry.
        if let hit = cache[key] { remember(hit, for: key); return hit }
        let token = UUID(); active = token
        var snapshot: Data?
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { _ in }, stylesheets: stylesheets, watchdogs: .callerManaged)
        thumbnailCoordinator = coordinator
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator, scripts: false)
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 640)
        view.overrideUserInterfaceStyle = dark ? .dark : .light
        // A dark page that sets no background of its own sits on its theme color, never on white.
        let backdrop = CompanionHTMLThumbnailMetadata(source).backdrop(dark: dark)
        if let backdrop { view.isOpaque = false; view.backgroundColor = backdrop; view.scrollView.backgroundColor = backdrop }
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
            snapshot = image.map { backdrop.map($0.drawn(over:)) ?? $0 }?.jpegData(compressionQuality: 0.65)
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

private extension UIImage {
    func drawn(over color: UIColor) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale; format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            color.setFill(); context.fill(CGRect(origin: .zero, size: size))
            draw(at: .zero)
        }
    }
}

private extension CompanionHTMLThumbnailMetadata {
    /// Only when the page says it is dark and its theme color agrees, so its light text stays readable.
    func backdrop(dark: Bool) -> UIColor? {
        guard colorScheme?.isDark(inDarkMode: dark) == true, let color = themeColor(dark: dark), color.isDark else { return nil }
        return UIColor(color)
    }
}

private extension UIColor {
    convenience init(_ color: CompanionHTMLThumbnailMetadata.ThemeColor) {
        self.init(red: CGFloat(color.red) / 255, green: CGFloat(color.green) / 255, blue: CGFloat(color.blue) / 255, alpha: 1)
    }
}

/// Stands in for a page that would show only raw unstyled text or nothing: its title on its own theme color.
/// Without one the background stays clear, so the chat card's fill shows through in any app theme.
struct CompanionHTMLFallbackCard: View {
    let metadata: CompanionHTMLThumbnailMetadata
    let name: String
    let dark: Bool

    static let size = CGSize(width: 97.5, height: 160)
    private var background: Color? {
        if let color = metadata.themeColor(dark: dark) { return Color(uiColor: UIColor(color)) }
        return metadata.colorScheme.map { Color(white: $0.isDark(inDarkMode: dark) ? 0.09 : 0.97) }
    }
    private var ink: Color {
        let onDark = metadata.themeColor(dark: dark)?.isDark ?? metadata.colorScheme?.isDark(inDarkMode: dark) ?? dark
        return onDark ? .white : .black
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Image(systemName: metadata.hasScript ? "macwindow" : "doc.richtext")
                .font(.system(size: 20))
                .foregroundStyle(ink.opacity(0.7))
            Spacer(minLength: 8)
            Text(metadata.title ?? name)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(5)
                .minimumScaleFactor(0.85)
                .foregroundStyle(ink.opacity(0.92))
            Text(metadata.hasScript ? "Interactive HTML" : "HTML")
                .font(.system(size: 8, weight: .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .foregroundStyle(ink.opacity(0.75))
                .padding(.horizontal, 5).padding(.vertical, 3)
                .background(ink.opacity(0.12), in: .capsule)
                .padding(.top, 8)
        }
        .padding(10)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .leading)
        .background(background ?? .clear)
    }

    /// Same size and bound as a rendered snapshot, so a chat card treats both alike.
    @MainActor static func snapshot(_ metadata: CompanionHTMLThumbnailMetadata, name: String, dark: Bool) -> Data? {
        let renderer = ImageRenderer(content: Self(metadata: metadata, name: name, dark: dark)
            .environment(\.dynamicTypeSize, .large))
        renderer.scale = 3
        guard let bytes = renderer.uiImage?.pngData(), bytes.count <= 64 * 1024 else { return nil }
        return bytes
    }
}
