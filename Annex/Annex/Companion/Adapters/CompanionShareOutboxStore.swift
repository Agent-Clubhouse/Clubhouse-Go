import Foundation
import Darwin
#if !SHARE_EXTENSION
import ClubhouseTransport
#endif

/// Only the containing app can drain the outbox. The extension is a producer and never
/// instantiates a transport. Coordinate the whole read-modify-write, not just the rename.
actor CompanionShareOutboxStore {
    static let notification = "com.Agent-Clubhouse.Go.dispatcher-share-enqueued"
    static let group = "group.com.Agent-Clubhouse.Go"
    nonisolated let root: URL

    init(container: URL) {
        root = container.appendingPathComponent("DispatcherShares", isDirectory: true)
    }

    static func sharedContainer() throws -> CompanionShareOutboxStore {
        guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            throw CompanionShareIssue.storage
        }
        return CompanionShareOutboxStore(container: url)
    }

    func snapshot() throws -> CompanionShareIndex { try transaction { $0 } }

    func publish(_ targets: [CompanionShareTarget], paired: Set<String>, resolved: Set<String>,
                 preferred: String?) throws {
        try transaction { index in
            index.directory.publish(targets, paired: paired, resolved: resolved, preferred: preferred)
        }
    }

    @discardableResult
    func enqueue(_ draft: CompanionShareDraft, note: String, to target: CompanionShareTarget) throws -> CompanionShareItem {
        let text = try draft.message(note: note)
        let id = UUID()
        let folder = directory(id)
        do {
            return try transaction { index in
                guard let current = index.directory.targets.first(where: { $0.id == target.id }) else {
                    throw CompanionShareIssue.destination
                }
                try Self.makeDirectory(folder)
                try Self.write(Data(text.utf8), to: folder.appendingPathComponent("message"))
                for file in draft.files {
                    let count = try Self.copyFile(from: file.source, to: folder.appendingPathComponent(file.id.uuidString))
                    guard count == file.attachment.bytes else { throw CompanionShareIssue.invalidFile }
                }
                let item = CompanionShareItem(idempotencyKey: id, target: current, createdAt: Date(),
                    summary: String(text.prefix(80)), attachments: draft.files.map(\.attachment))
                index.items.append(item)
                index.directory.lastUsed = current.id
                return item
            }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    func message(_ item: CompanionShareItem) throws -> String {
        let data = try Data(contentsOf: directory(item.id).appendingPathComponent("message"))
        guard data.count <= CompanionShareDraft.maximumTextBytes, let text = String(data: data, encoding: .utf8),
              !text.isEmpty || !item.attachments.isEmpty else { throw CompanionShareIssue.invalidFile }
        return text
    }

    func bytes(_ attachment: CompanionShareAttachment, of item: CompanionShareItem) throws -> Data {
        let url = directory(item.id).appendingPathComponent(attachment.id.uuidString)
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, values.fileSize == attachment.bytes,
              attachment.bytes <= AnnexAttachmentFilename.maximumBytes else { throw CompanionShareIssue.invalidFile }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count == attachment.bytes else { throw CompanionShareIssue.invalidFile }
        return data
    }

    /// Called only under the app's exclusive drain ownership. Stale sends retain their exact attempt.
    @discardableResult
    func recoverInterrupted() throws -> Bool {
        try transaction { index in
            var recovered = false
            for i in index.items.indices where index.items[i].state == .sending {
                index.items[i].state = .queued
                recovered = true
            }
            // A crash either side of an atomic index replacement can leave an unreferenced directory.
            let keep = Set(index.items.map(\.id))
            for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
                if let id = UUID(uuidString: url.lastPathComponent), !keep.contains(id) {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            return recovered
        }
    }

    func claim(online: Set<CompanionShareTarget.Route>, excluding: Set<UUID>, now: Date = Date()) throws
        -> (item: CompanionShareItem?, retryAfter: Date?) {
        try transaction { $0.claim(online: online, excluding: excluding, now: now) }
    }

    func checkpoint(_ id: UUID, attempt: CompanionShareItem.Attempt?) throws {
        try transaction { index in
            guard let i = index.items.firstIndex(where: { $0.id == id }), index.items[i].state == .sending else {
                throw CompanionShareIssue.storage
            }
            index.items[i].attempt = attempt
        }
    }

    func deferDelivery(_ id: UUID, issue: CompanionShareIssue?, retryAfter: Date? = nil) throws {
        try transaction { index in
            guard let i = index.items.firstIndex(where: { $0.id == id }), index.items[i].state == .sending else { return }
            index.items[i].state = issue.map(CompanionShareState.failed) ?? .queued
            index.items[i].retryAfter = retryAfter
        }
    }

    /// A verified rejection is cached by commandId. Atomically retire that fingerprint and wait for
    /// explicit Retry. A crash must never leave a new command queued for an unconfirmed delivery.
    func recordRejection(_ item: CompanionShareItem) throws {
        try transaction { index in
            guard let i = index.items.firstIndex(where: { $0.id == item.id }), index.items[i].state == .sending,
                  index.items[i].commandID == item.commandID, index.items[i].attempt != nil else {
                throw CompanionShareIssue.storage
            }
            index.items[i].state = .failed(.refused)
            index.items[i].attempt = nil
            index.items[i].retryCommandID = UUID()
        }
    }

    func retry(_ id: UUID) throws {
        try transaction { index in
            guard let i = index.items.firstIndex(where: { $0.id == id }), index.items[i].state != .sending else { return }
            index.items[i].state = .queued
        }
    }

    /// Once dispatch starts, cancellation cannot promise that the message will not arrive.
    func remove(_ id: UUID, confirmed: Bool = false) throws {
        let removed = try transaction { index in
            guard let i = index.items.firstIndex(where: { $0.id == id }),
                  (index.items[i].state == .sending) == confirmed else { return false }
            index.items.remove(at: i)
            return true
        }
        if removed { try? FileManager.default.removeItem(at: directory(id)) }
    }

    private nonisolated func directory(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }

    private nonisolated func transaction<T>(_ update: (inout CompanionShareIndex) throws -> T) throws -> T {
        try Self.makeDirectory(root)
        var error: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(writingItemAt: root, options: .forMerging, error: &error) { folder in
            do {
                let url = folder.appendingPathComponent("index.json")
                var index = CompanionShareIndex()
                // A locked, corrupt or newer index must never look like an empty outbox.
                do { index = try JSONDecoder().decode(CompanionShareIndex.self, from: Data(contentsOf: url)) }
                catch CocoaError.fileReadNoSuchFile { }
                guard index.version == 1 else { throw CompanionShareIssue.storage }
                let original = index
                let value = try update(&index)
                if index != original { try Self.write(try JSONEncoder().encode(index), to: url) }
                result = .success(value)
            } catch { result = .failure(error) }
        }
        guard error == nil, let result else { throw CompanionShareIssue.storage }
        return try result.get()
    }

    #if os(iOS)
    static let protectionClass = FileProtectionType.completeUntilFirstUserAuthentication
    static let writingOptions: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
    #else
    static let writingOptions: Data.WritingOptions = .atomic
    #endif

    static func makeDirectory(_ url: URL) throws {
        #if os(iOS)
        let attributes: [FileAttributeKey: Any] = [.protectionKey: protectionClass]
        #else
        let attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        #endif
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: attributes)
        var directory = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
    }

    private static func write(_ data: Data, to url: URL) throws {
        // Apply protection during the atomic write. A fallible operation after publishing the index
        // could make the producer report failure (and remove blobs) for a committed share.
        try data.write(to: url, options: writingOptions)
    }

    /// Consume provider URLs inside their callback. Never decode a full-resolution image, map a
    /// remote provider's file or buffer a batch of ten files. The destination is private until commit.
    @discardableResult
    static func copyFile(from source: URL, to destination: URL, limit: Int = AnnexAttachmentFilename.maximumBytes) throws -> Int {
        guard source.isFileURL else { throw CompanionShareIssue.invalidFile }
        let fd = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw CompanionShareIssue.invalidFile }
        let reader = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? reader.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw CompanionShareIssue.invalidFile }
        guard info.st_size <= limit else { throw CompanionShareIssue.tooLarge }
        try write(Data(), to: destination)
        let writer = try FileHandle(forWritingTo: destination)
        defer { try? writer.close() }
        var count = 0
        while let chunk = try reader.read(upToCount: 128 * 1024), !chunk.isEmpty {
            count += chunk.count
            guard count <= limit else { throw CompanionShareIssue.tooLarge }
            try writer.write(contentsOf: chunk)
        }
        guard count == info.st_size else { throw CompanionShareIssue.invalidFile }
        try writer.synchronize()
        return count
    }
}
