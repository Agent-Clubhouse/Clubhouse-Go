import Foundation
import ClubhouseTransport

/// Canonical fixture files are immutable for the lifetime of a test process.
/// AnnexJSON contains only values: scenario edits detach their Array/Dictionary storage.
public final class AnnexContractFixtureCache: @unchecked Sendable {
    public static let shared = AnnexContractFixtureCache()
    private let lock = NSLock()
    private var entries: [URL: Entry] = [:]
    private let load: @Sendable (URL) throws -> AnnexJSON

    private final class Entry {
        private let lock = NSLock()
        private var value: AnnexJSON?

        func json(load: () throws -> AnnexJSON) throws -> AnnexJSON {
            try lock.withLock {
                if let value { return value }
                let value = try load()
                self.value = value
                return value
            }
        }
    }

    public init(load: @escaping @Sendable (URL) throws -> AnnexJSON = {
        try JSONDecoder().decode(AnnexJSON.self, from: Data(contentsOf: $0))
    }) {
        self.load = load
    }

    public func json(at url: URL) throws -> AnnexJSON {
        let entry = lock.withLock {
            if let entry = entries[url] { return entry }
            let entry = Entry()
            entries[url] = entry
            return entry
        }
        // Coalesce first reads of this file, without holding the directory lock during decoding.
        return try entry.json { try load(url) }
    }
}
