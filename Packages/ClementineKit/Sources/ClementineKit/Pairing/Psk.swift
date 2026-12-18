import Foundation
import Network

/// A TLS 1.3 pre-shared key and the identity the phone offers it under.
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

    /// TLS for a connection to Clementine with this key: TLS 1.3 only, no certificates, and the
    /// key offered for an external PSK handshake with a key exchange (psk_dhe_ke), as "TLS" in
    /// Clementine's docs/remote-protocol.md describes. iOS offers X25519MLKEM768 first where it
    /// has it, and X25519 otherwise.
    func tlsOptions() -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv13)
        let keyData = self.key.withUnsafeBytes { DispatchData(bytes: $0) }
        let identityData = Data(self.identity.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(options, keyData as __DispatchData, identityData as __DispatchData)
        return tls
    }
}
