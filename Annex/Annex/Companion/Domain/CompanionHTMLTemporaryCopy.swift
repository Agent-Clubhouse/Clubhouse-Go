import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Private UUID snapshots only. Reads pin a regular file without following links; cleanup preserves edits/replacements.
nonisolated struct CompanionHTMLTemporaryCopy: Sendable {
    private struct Stamp: Codable, Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int64
        let modifiedNanos: Int64
        init(_ value: stat) {
            device = UInt64(value.st_dev); inode = UInt64(value.st_ino); size = Int64(value.st_size)
            #if canImport(Darwin)
            modifiedSeconds = Int64(value.st_mtimespec.tv_sec); modifiedNanos = Int64(value.st_mtimespec.tv_nsec)
            #else
            modifiedSeconds = Int64(value.st_mtim.tv_sec); modifiedNanos = Int64(value.st_mtim.tv_nsec)
            #endif
        }
    }
    private struct Owner: Codable { let hash: String; let expiresAt: Date; let stamp: Stamp }
    let url: URL
    private let hash: String
    private let stamp: Stamp
    static var root: URL { FileManager.default.temporaryDirectory.appendingPathComponent("clubhouse-html-full-view", isDirectory: true) }
    static func create(_ source: String) throws -> Self {
        let data = Data(source.utf8)
        guard data.count <= CompanionHTMLPreviewPolicy.maximumSourceBytes else { throw CompanionStructuredPreviewError.limit }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let attributes = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard attributes.isDirectory == true, attributes.isSymbolicLink != true else { throw URLError(.noPermissionsToReadFile) }
        sweepExpired()
        let existing = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        guard existing.count < 256 else { throw URLError(.cannotCreateFile) }
        let file = root.appendingPathComponent(UUID().uuidString).appendingPathExtension("html")
        var options: Data.WritingOptions = [.withoutOverwriting]
        #if os(iOS)
        options.insert(.completeFileProtection)
        #endif
        try data.write(to: file, options: options)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let snapshot = try readPinned(file, maximumBytes: CompanionHTMLPreviewPolicy.maximumSourceBytes)
        let hash = digest(data)
        guard digest(snapshot.data) == hash else { throw URLError(.cannotOpenFile) }
        let owner = try JSONEncoder().encode(Owner(hash: hash, expiresAt: Date().addingTimeInterval(600), stamp: snapshot.stamp))
        try owner.write(to: file.appendingPathExtension("owner"), options: options)
        return .init(url: file, hash: hash, stamp: snapshot.stamp)
    }
    @discardableResult func removeIfUnchanged() -> Bool {
        guard url.deletingLastPathComponent().standardizedFileURL == Self.root.standardizedFileURL,
              url.pathExtension == "html", UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil else { return false }
        do {
            let snapshot = try Self.readPinned(url, maximumBytes: CompanionHTMLPreviewPolicy.maximumSourceBytes)
            guard snapshot.stamp == stamp, Self.digest(snapshot.data) == hash else { return false }
            // Recheck the path's identity. unlink removes the named entry itself, never a symlink target.
            let check = try Self.readPinned(url, maximumBytes: CompanionHTMLPreviewPolicy.maximumSourceBytes)
            guard check.stamp == stamp else { return false }
            try FileManager.default.removeItem(at: url)
            let manifest = url.appendingPathExtension("owner")
            if let owner = try? Self.readPinned(manifest, maximumBytes: 2048),
               let record = try? JSONDecoder().decode(Owner.self, from: owner.data), record.hash == hash, record.stamp == stamp {
                try? FileManager.default.removeItem(at: manifest)
            }
            return true
        } catch { return false }
    }
    static func sweepExpired(now: Date = .now) {
        guard let files = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for manifest in files.prefix(256) where manifest.pathExtension == "owner" {
            guard let snapshot = try? readPinned(manifest, maximumBytes: 2048),
                  let owner = try? JSONDecoder().decode(Owner.self, from: snapshot.data), owner.expiresAt < now else { continue }
            Self(url: manifest.deletingPathExtension(), hash: owner.hash, stamp: owner.stamp).removeIfUnchanged()
        }
    }
    private static func readPinned(_ file: URL, maximumBytes: Int) throws -> (data: Data, stamp: Stamp) {
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw URLError(.noPermissionsToReadFile) }
        defer { close(descriptor) }
        var before = stat()
        guard fstat(descriptor, &before) == 0, (before.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              before.st_size >= 0, before.st_size <= maximumBytes else { throw URLError(.cannotOpenFile) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
        var after = stat()
        guard data.count == before.st_size, fstat(descriptor, &after) == 0, Stamp(before) == Stamp(after) else { throw URLError(.cannotOpenFile) }
        return (data, Stamp(before))
    }
    private static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}
