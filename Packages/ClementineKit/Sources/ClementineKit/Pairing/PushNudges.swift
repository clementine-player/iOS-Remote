import CryptoKit
import Foundation

/// What a push says, once this phone has opened it and taken it.
public struct TakenNudge: Sendable, Equatable {
    /// The Clementine that sent it.
    public let serverID: String
    public let reason: Pb_Remote_PushReason
}

/// Opens the pushes Clementine wakes this phone with, as "Waking a phone" in its
/// docs/remote-protocol.md describes. A push carries a nudge: a count and a reason, sealed with a
/// key only this phone and that Clementine have, so that the services passing it on can't read
/// it, make one, or wake the phone with an old one.
public enum PushNudges {
    /// Where the relay puts the nudge in a push, in base64url.
    private static let payloadKey = "n"

    /// The sealed nudge in the push `payload`, if it has one.
    public static func sealed(in payload: [AnyHashable: Any]) -> Data? {
        (payload[payloadKey] as? String).flatMap(Base64URL.decode)
    }

    /// Opens `sealed` with the key of each Clementine in `pairings`, and takes it: nil if none
    /// opens it, or if its count isn't higher than the last one taken from that Clementine.
    public static func take(_ sealed: Data, in pairings: PairingStore) -> TakenNudge? {
        for serverID in pairings.serverIDs() {
            for secret in pairings.pushSecrets(for: serverID) {
                guard let nudge = open(sealed, secret: secret) else { continue }
                guard pairings.takePush(nudge.count, from: serverID) else { return nil }
                return TakenNudge(serverID: serverID, reason: nudge.reason)
            }
        }
        return nil
    }

    /// The nudge in `sealed`, a 12-byte nonce, the ciphertext and a 16-byte tag, if the push key
    /// of `secret` opens it.
    static func open(_ sealed: Data, secret: Data) -> Pb_Remote_PushNudge? {
        guard let box = try? ChaChaPoly.SealedBox(combined: sealed),
              let plain = try? ChaChaPoly.open(box, using: SymmetricKey(data: RemoteKeys.pushKey(secret: secret)))
        else { return nil }
        return try? Pb_Remote_PushNudge(serializedBytes: plain)
    }
}
