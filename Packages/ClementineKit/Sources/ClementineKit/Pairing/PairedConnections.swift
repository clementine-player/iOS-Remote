import Synchronization

/// Picks how to reach Clementine at an address: inside TLS, proving this phone's device secret, if
/// it paired with the Clementine last seen there, and in the clear otherwise. A paired Clementine
/// is never reached in the clear, as "Rules for clients" in Clementine's docs/remote-protocol.md
/// asks.
public enum PairedConnections {
    private static let store = Mutex(PairingStore())

    /// The key to connect to `endpoint` with, with a new identity each time so that connections
    /// can't be linked; nil to connect in the clear.
    public static func psk(for endpoint: Endpoint) -> Psk? {
        store.withLock { $0 }.pairing(at: endpoint)?.newPsk()
    }

    /// The key to connect with to the paired Clementine that calls itself `serverID`, wherever it
    /// is, with a new identity each time; nil if this phone isn't paired with it.
    static func psk(forServer serverID: String) -> Psk? {
        store.withLock { $0 }.pairing(for: serverID)?.newPsk()
    }

    /// Server ids being re-keyed now, so that reconnecting doesn't start a second one.
    private static let rekeying = Mutex<Set<String>>([])

    /// Called once `channel` has opened to `endpoint` with `psk`. If it reached a paired Clementine over a
    /// stronger key exchange group than this phone's secret for it came over, asks for a new secret in the background, on a connection of its own, so that this one carries on
    /// undisturbed.
    static func opened(_ channel: MessageChannel, with psk: Psk?, to endpoint: Endpoint) {
        guard let psk else { return }
        let pairings = store.withLock { $0 }
        guard let pairing = pairings.pairing(at: endpoint) else { return }
        pairings.connected(to: pairing.serverID, withKey: psk.key)
        // Downloads connect to the address a host name led to, so they need its key there too.
        if let resolved = channel.remoteEndpoint, pairings.serverID(at: resolved) != pairing.serverID {
            pairings.rememberAddress(pairing.serverID, at: resolved)
        }
        guard pairing.shouldRekey(over: channel.tlsGroupCode),
              rekeying.withLock({ $0.insert(pairing.serverID).inserted }) else { return }
        Task.detached {
            await rekey(pairing, at: endpoint, in: pairings)
            rekeying.withLock { _ = $0.remove(pairing.serverID) }
        }
    }

    /// Re-keys `pairing` with the Clementine at `endpoint`; whether a new secret was stored.
    @discardableResult
    static func rekey(_ pairing: Pairing, at endpoint: Endpoint, in pairings: PairingStore) async -> Bool {
        guard let rekeyed = await PairingClient.rekey(pairing, at: endpoint) else { return false }
        return pairings.putRekeyed(rekeyed, replacing: pairing)
    }

    /// Whether a Clementine that answered in the clear at `endpoint`, calling itself `serverID`, is
    /// one this phone is paired with, as when its address changed. If so, the address is noted as
    /// its own, and the caller drops the connection and connects again, which then goes inside
    /// TLS: a paired Clementine is never used in the clear. Whatever answered has to prove it
    /// holds the phone's secret there, so claiming another's server id gains nothing.
    public static func pairedButInTheClear(serverID: String, at endpoint: Endpoint) -> Bool {
        guard !serverID.isEmpty else { return false }
        let pairings = store.withLock { $0 }
        guard pairings.pairing(for: serverID) != nil else { return false }
        pairings.rememberAddress(serverID, at: endpoint)
        return true
    }

    /// Notes that a Clementine found on the network at `endpoint` publishes `tag` as its Zeroconf
    /// `sid`, so that if it's one this phone is paired with, connecting there goes inside TLS
    /// from the start. The tag is only a hint: the handshake is what's trusted.
    public static func foundOnNetwork(tag: String?, at endpoint: Endpoint) {
        guard let tag, !tag.isEmpty else { return }
        let pairings = store.withLock { $0 }
        guard let serverID = pairings.serverIDs().first(where: { RemoteKeys.zeroconfTag(serverID: $0) == tag }),
              pairings.serverID(at: endpoint) != serverID else { return }
        pairings.rememberAddress(serverID, at: endpoint)
    }

    /// Looks pairings up in `pairingStore` instead of the Keychain, for tests.
    static func use(_ pairingStore: PairingStore) {
        store.withLock { $0 = pairingStore }
    }
}
