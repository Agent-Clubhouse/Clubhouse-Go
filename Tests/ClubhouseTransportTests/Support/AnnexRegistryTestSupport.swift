import ClubhouseTransport

// Cleanup convenience used by registry/security tests; the app owns its explicit lifecycle path.
public extension AnnexTransportRegistry {
    func disconnectAll() async {
        for registration in all() { await registration.transport.disconnect() }
    }
}
