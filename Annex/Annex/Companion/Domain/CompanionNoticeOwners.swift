import Foundation

/// Which mounted screen presents a shared alert: the one that claimed it last.
nonisolated struct CompanionNoticeOwners: Equatable, Sendable {
    private var claims: [UUID] = []
    var current: UUID? { claims.last }

    mutating func claim(_ id: UUID) {
        guard !claims.contains(id) else { return }
        claims.append(id)
    }

    mutating func release(_ id: UUID) { claims.removeAll { $0 == id } }
}
