import Foundation
import CryptoKit

/// A full-view copy lives only in the app's private UUID namespace. Cleanup never follows links or deletes edits.
nonisolated struct CompanionHTMLTemporaryCopy: Sendable {
    let url: URL
    let hash: String
    static var root: URL { FileManager.default.temporaryDirectory.appendingPathComponent("clubhouse-html-full-view", isDirectory: true) }
    static func create(_ source: String) throws -> Self {
        let data = Data(source.utf8)
        guard data.count <= CompanionHTMLPreviewPolicy.maximumSourceBytes else { throw CompanionStructuredPreviewError.limit }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let attributes = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard attributes.isDirectory == true, attributes.isSymbolicLink != true else { throw URLError(.noPermissionsToReadFile) }
        sweepExpired()
        let file = root.appendingPathComponent(UUID().uuidString).appendingPathExtension("html")
        var options: Data.WritingOptions = [.withoutOverwriting]
        #if os(iOS)
        options.insert(.completeFileProtection)
        #endif
        try data.write(to: file, options: options)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let hash = digest(data)
        let manifest = try JSONSerialization.data(withJSONObject: ["hash": hash, "expiresAt": Date().addingTimeInterval(600).timeIntervalSince1970])
        try manifest.write(to: file.appendingPathExtension("owner"), options: options)
        return .init(url: file, hash: hash)
    }
    /// False means the file was preserved or could not be cleaned. No private path/content is logged.
    @discardableResult func removeIfUnchanged() -> Bool {
        guard url.deletingLastPathComponent() == Self.root, url.pathExtension == "html",
              UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil else { return false }
        do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  (values.fileSize ?? Int.max) <= CompanionHTMLPreviewPolicy.maximumSourceBytes,
                  Self.digest(try Data(contentsOf: url)) == hash else { return false }
            try FileManager.default.removeItem(at: url)
            let owner = url.appendingPathExtension("owner")
            let ownerValues = try? owner.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if ownerValues?.isRegularFile == true, ownerValues?.isSymbolicLink != true { try? FileManager.default.removeItem(at: owner) }
            return true
        } catch { return false }
    }
    static func sweepExpired(now: Date = .now) {
        guard let files = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]) else { return }
        for manifest in files.prefix(256) where manifest.pathExtension == "owner" {
            guard let values = try? manifest.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? Int.max) <= 2048,
                  let bytes = try? Data(contentsOf: manifest), let fields = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                  let hash = fields["hash"] as? String, hash.count == 64,
                  let expiry = fields["expiresAt"] as? Double, expiry < now.timeIntervalSince1970 else { continue }
            let copy = Self(url: manifest.deletingPathExtension(), hash: hash)
            copy.removeIfUnchanged()
        }
    }
    private static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}
