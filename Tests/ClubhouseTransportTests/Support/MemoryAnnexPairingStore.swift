import ClubhouseTransport

public actor MemoryAnnexPairingStore: AnnexPairingStore {
    private var records: [String: AnnexSavedPairing] = [:]
    public init() {}
    public func loadAll() -> [AnnexSavedPairing] { Array(records.values) }
    public func save(_ pairing: AnnexSavedPairing) { records[pairing.host.hostID] = pairing }
    public func remove(hostID: String) { records.removeValue(forKey: hostID) }
}
