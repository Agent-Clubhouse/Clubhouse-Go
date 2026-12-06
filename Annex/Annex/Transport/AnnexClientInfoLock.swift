import Foundation
#if canImport(os)
import os
#endif

/// Only a cached String is owned. The synchronous callback never escapes, and
/// every mutable access uses the platform lock; off-main ARC has no UI teardown.
nonisolated final class AnnexClientInfoLock: @unchecked Sendable {
    nonisolated deinit {}
    #if canImport(os)
    private let native: OSAllocatedUnfairLock<String?>
    #else
    private let mutex = NSLock()
    private var value: String?
    #endif

    init(initialState: String?) {
        #if canImport(os)
        native = .init(initialState: initialState)
        #else
        value = initialState
        #endif
    }
    func withLock(_ body: @Sendable (inout String?) -> String) -> String {
        #if canImport(os)
        return native.withLock(body)
        #else
        mutex.lock(); defer { mutex.unlock() }
        return body(&value)
        #endif
    }
}
