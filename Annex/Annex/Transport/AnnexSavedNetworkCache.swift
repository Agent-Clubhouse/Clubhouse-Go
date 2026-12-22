import Foundation

/// The network state each host's saved record is known to hold, so an unchanged one is not loaded again.
/// Absent whenever that is uncertain: before the first load, during a write, and after a failed write or
/// one that overlapped another. The registry is the only writer of saved records.
nonisolated struct AnnexSavedNetworkCache: Sendable {
    /// A host's writes so far, noted before a load to tell whether one raced it.
    struct Writes: Sendable {
        fileprivate var begun = 0, inFlight = 0, overlapped = false
    }
    private var networks: [String: AnnexNetworkState] = [:]
    private(set) var writes: [String: Writes] = [:]

    func holds(_ state: AnnexNetworkState, hostID: String) -> Bool { networks[hostID] == state }
    /// A loaded record is current only if no write of it was in progress or began meanwhile.
    mutating func noteLoaded(_ record: AnnexSavedPairing, since before: Writes?) {
        let hostID = record.host.hostID, before = before ?? Writes()
        guard before.inFlight == 0, (writes[hostID]?.begun ?? 0) == before.begun else { return }
        networks[hostID] = record.network
    }
    mutating func beginWrite(_ hostID: String) {
        networks.removeValue(forKey: hostID)
        var current = writes[hostID] ?? Writes()
        current.begun += 1
        current.inFlight += 1
        if current.inFlight > 1 { current.overlapped = true }
        writes[hostID] = current
    }
    /// `saved` is what the write stored; nil when it failed or erased the record. It is not kept when
    /// another write overlapped: which of the two landed last is unknown.
    mutating func endWrite(_ hostID: String, saved: AnnexSavedPairing? = nil) {
        guard var current = writes[hostID] else { return }
        let alone = !current.overlapped
        current.inFlight -= 1
        if current.inFlight == 0 { current.overlapped = false }
        writes[hostID] = current
        if alone, let saved { networks[hostID] = saved.network }
    }
}
