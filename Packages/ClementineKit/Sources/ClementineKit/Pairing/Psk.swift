import Foundation

/// A TLS 1.3 pre-shared key and the identity the phone offers it under: [TlsSession] does the
/// handshake with it.
public struct Psk: Sendable, Equatable {
    public let identity: String
    public let key: Data

    public init(identity: String, key: Data) {
        self.identity = identity
        self.key = key
    }

    /// The PSK for pairing with the typed words, in canonical form.
    public static func pairing(canonicalCode: String) -> Psk {
        Psk(identity: RemoteKeys.pairingIdentity, key: RemoteKeys.pairingKey(canonicalCode: canonicalCode))
    }
}
