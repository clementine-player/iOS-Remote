import CryptoKit
import Foundation

/// The keys and PSK identities a phone uses to connect to Clementine over TLS 1.3 with a pre-shared
/// key, as "Keys" in Clementine's docs/remote-protocol.md describes. Each derivation is checked
/// against vectors computed separately from that document.
public enum RemoteKeys {
    /// Every key and secret, and the HKDF output, is this long.
    public static let keySize = 32
    /// The nonce and tag in a device identity are each this long.
    public static let identityPartSize = 16
    /// Words in a pairing code.
    public static let pairingCodeWords = 8

    /// The PSK identity for pairing with the typed words.
    public static let pairingIdentity = "p1"
    /// The PSK identity for pairing from a QR code's link.
    public static let linkIdentity = "l1"

    private static let devicePrefix = "d1:"
    private static let pairingSalt = "clementine-remote-pairing-v1"
    private static let linkSalt = "clementine-remote-pairing-link-v1"
    private static let devicePskSalt = "clementine-remote-device-psk-v1"
    private static let identityKeySalt = "clementine-remote-device-identity-v1"
    private static let pushSalt = "clementine-remote-device-push-v1"
    private static let zeroconfSalt = "clementine-remote-zeroconf-v1"
    private static let zeroconfTagSize = 12

    /// HKDF-SHA256 (RFC 5869), Extract then Expand, with empty info.
    public static func hkdf(salt: Data, ikm: Data, length: Int = keySize) -> Data {
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm), salt: salt, info: Data(), outputByteCount: length)
        return key.withUnsafeBytes { Data($0) }
    }

    /// The pairing PSK for a pairing code in canonical form.
    public static func pairingKey(canonicalCode: String) -> Data {
        hkdf(salt: Data(pairingSalt.utf8), ikm: Data(canonicalCode.utf8))
    }

    /// The link PSK for the link secret in a QR code.
    public static func linkKey(linkSecret: Data) -> Data {
        hkdf(salt: Data(linkSalt.utf8), ikm: linkSecret)
    }

    /// The TLS PSK on every connection by a paired phone.
    public static func devicePsk(secret: Data) -> Data {
        hkdf(salt: Data(devicePskSalt.utf8), ikm: secret)
    }

    /// The key that a device identity's tag is made with.
    public static func identityKey(secret: Data) -> Data {
        hkdf(salt: Data(identityKeySalt.utf8), ikm: secret)
    }

    /// The key that a push from Clementine to this phone is sealed with (see ``PushNudges``).
    public static func pushKey(secret: Data) -> Data {
        hkdf(salt: Data(pushSalt.utf8), ikm: secret)
    }

    /// The first ``identityPartSize`` bytes of HMAC-SHA256(identity key, nonce).
    public static func identityTag(identityKey: Data, nonce: Data) -> Data {
        let mac = HMAC<SHA256>.authenticationCode(for: nonce, using: SymmetricKey(data: identityKey))
        return Data(mac).prefix(identityPartSize)
    }

    /// The device identity for `secret` with `nonce`: `d1:`, the nonce, `.` and the tag.
    public static func deviceIdentity(secret: Data, nonce: Data) -> String {
        devicePrefix + Base64URL.encode(nonce) + "."
            + Base64URL.encode(identityTag(identityKey: identityKey(secret: secret), nonce: nonce))
    }

    /// A device identity with a new random nonce, as each connection gets.
    public static func newDeviceIdentity(secret: Data) -> String {
        var nonce = Data(count: identityPartSize)
        nonce.withUnsafeMutableBytes { bytes in
            var generator = SystemRandomNumberGenerator()
            for i in bytes.indices { bytes[i] = generator.next() }
        }
        return deviceIdentity(secret: secret, nonce: nonce)
    }

    /// The tag Clementine publishes as `sid` in its Zeroconf TXT record for `serverID`.
    public static func zeroconfTag(serverID: String) -> String {
        Base64URL.encode(hkdf(salt: Data(zeroconfSalt.utf8), ikm: Data(serverID.utf8)).prefix(zeroconfTagSize))
    }

    /// `typed` as the canonical form that goes into ``pairingKey(canonicalCode:)``: lower case, one
    /// hyphen between words. Any run of characters other than ASCII letters separates words, and
    /// only ASCII letters are lower-cased, whatever the locale. Nil unless it is
    /// ``pairingCodeWords`` words from `words`.
    public static func canonicalPairingCode(_ typed: String, words: Set<String>) -> String? {
        var found: [String] = []
        var word = ""
        for scalar in typed.unicodeScalars {
            switch scalar.value {
            case 0x61...0x7A:
                word.unicodeScalars.append(scalar)
            case 0x41...0x5A:
                word.unicodeScalars.append(Unicode.Scalar(scalar.value + 0x20)!)
            default:
                if !word.isEmpty { found.append(word) }
                word = ""
            }
        }
        if !word.isEmpty { found.append(word) }
        guard found.count == pairingCodeWords, found.allSatisfy(words.contains) else { return nil }
        return found.joined(separator: "-")
    }

    /// The words pairing codes are made of: EFF's short wordlist 1 without "yo-yo", the same list
    /// as Clementine's.
    public static let pairingWords: Set<String> = {
        guard let url = Bundle.module.url(forResource: "pairingwords", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return Set(text.split(whereSeparator: \.isNewline).map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty })
    }()
}

/// Unpadded base64url, which identities and pairing links use.
public enum Base64URL {
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// The bytes `text` encodes, or nil unless it's their one canonical spelling.
    public static func decode(_ text: String) -> Data? {
        guard text.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }),
              text.count % 4 != 1 else { return nil }
        var standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        standard += String(repeating: "=", count: (4 - standard.count % 4) % 4)
        guard let data = Data(base64Encoded: standard), encode(data) == text else { return nil }
        return data
    }
}
