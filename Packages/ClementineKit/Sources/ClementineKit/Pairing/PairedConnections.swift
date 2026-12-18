import Synchronization

/// Picks how to reach Clementine at an address: inside TLS, proving this phone's device secret, if
/// it paired with the Clementine last seen there, and in the clear otherwise. A paired Clementine
/// is never reached in the clear, as "Rules for clients" in Clementine's docs/remote-protocol.md
/// asks. Only with testing features, until pairing is released.
public enum PairedConnections {
    private static let store = Mutex(PairingStore())

    /// The key to connect to `endpoint` with, with a new identity each time so that connections
    /// can't be linked; nil to connect in the clear.
    public static func psk(for endpoint: Endpoint) -> Psk? {
        guard TestingFeatures.enabled else { return nil }
        return store.withLock { $0 }.pairing(at: endpoint)?.newPsk()
    }

    /// Looks pairings up in `pairingStore` instead of the Keychain, for tests.
    static func use(_ pairingStore: PairingStore) {
        store.withLock { $0 = pairingStore }
    }
}
