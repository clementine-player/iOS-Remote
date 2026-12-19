import Foundation
import Security
import Synchronization

/// What a phone holds for one Clementine it has paired with.
public struct Pairing: Sendable, Equatable {
    public let serverID: String
    /// Names this phone's record in that Clementine.
    public let deviceID: String
    /// The device secret its keys are derived from.
    public let secret: Data
    /// The TLS key exchange group the secret came over, as its code point in ``TlsGroups``, or 0
    /// for a pairing stored before the group was noted.
    public let deliveredOverGroup: Int

    public init(serverID: String, deviceID: String, secret: Data, deliveredOverGroup: Int) {
        self.serverID = serverID
        self.deviceID = deviceID
        self.secret = secret
        self.deliveredOverGroup = deliveredOverGroup
    }

    /// Whether a connection that negotiated `group` should ask for a new secret: one delivered over
    /// a weaker group, as ranked by ``TlsGroups/byStrength``, could be recovered later from a
    /// recording of the pairing if that group is broken, and the stronger one now in use protects
    /// a new one. A secret stored before its group was noted counts as the weakest.
    public func shouldRekey(over group: Int) -> Bool {
        guard let rank = TlsGroups.rank(of: group) else { return false }
        guard let deliveredRank = TlsGroups.rank(of: deliveredOverGroup) else { return true }
        return rank < deliveredRank
    }

    /// The PSK for a new connection, with an identity of its own.
    public func newPsk() -> Psk {
        Psk(identity: RemoteKeys.newDeviceIdentity(secret: secret), key: RemoteKeys.devicePsk(secret: secret))
    }
}

/// The TLS key exchange groups the phone offers Clementine, strongest first, as `kGroups` in
/// CTls lists them. A secret delivered over one is replaced as soon as a connection uses one before
/// it (see ``Pairing/shouldRekey(over:)``), so a stronger group added at the front retires secrets
/// from the weaker ones by itself.
public enum TlsGroups {
    public static let x25519MLKEM768 = 0x11EC
    public static let x25519 = 0x001D

    /// Code points and OpenSSL's names for them.
    public static let byStrength: [(code: Int, name: String)] = [
        (x25519MLKEM768, "X25519MLKEM768"),
        (x25519, "X25519"),
    ]

    /// Where `code` is in ``byStrength``, 0 for the strongest, or nil for none or for a group the
    /// phone doesn't offer.
    public static func rank(of code: Int) -> Int? {
        byStrength.firstIndex { $0.code == code }
    }

    /// The code point of the group OpenSSL calls `name`, or 0 for one the phone doesn't offer.
    static func code(named name: String) -> Int {
        byStrength.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.code ?? 0
    }
}

/// Where ``PairingStore`` keeps its items: the Keychain, or memory in tests.
public protocol PairingStorage: Sendable {
    func data(for account: String) -> Data?
    func set(_ data: Data, for account: String)
    func remove(_ account: String)
    func accounts() -> [String]
}

/// The device secrets this phone holds, one per server id, and the servers it has seen offer
/// encryption. Kept in the Keychain, readable after the first unlock so background sync can
/// connect, and not tied to this device, so an encrypted backup restored to a new phone just
/// works: see "Rules for clients" in Clementine's docs/remote-protocol.md. Never cleared because
/// a handshake failed.
public final class PairingStore: Sendable {
    private static let pairedPrefix = "paired:"
    private static let offersTLSPrefix = "offers_tls:"
    private static let addressPrefix = "address:"

    private let storage: any PairingStorage
    /// Every store reads and writes the same items.
    private static let rekeyLock = Mutex(())

    public init(storage: any PairingStorage = KeychainPairingStorage()) {
        self.storage = storage
    }

    private struct Record: Codable {
        var deviceID: String
        var secret: String
        var group: Int

        enum CodingKeys: String, CodingKey {
            case deviceID = "device_id"
            case secret
            case group
        }
    }

    public func pairing(for serverID: String) -> Pairing? {
        guard let data = storage.data(for: Self.pairedPrefix + serverID),
              let record = try? JSONDecoder().decode(Record.self, from: data),
              let secret = Base64URL.decode(record.secret), secret.count == RemoteKeys.keySize else { return nil }
        return Pairing(serverID: serverID, deviceID: record.deviceID, secret: secret, deliveredOverGroup: record.group)
    }

    /// Stores `pairing`, replacing what this phone held for its server id.
    public func put(_ pairing: Pairing) {
        let record = Record(
            deviceID: pairing.deviceID, secret: Base64URL.encode(pairing.secret), group: pairing.deliveredOverGroup)
        guard let data = try? JSONEncoder().encode(record) else { return }
        storage.set(data, for: Self.pairedPrefix + pairing.serverID)
        markOffersTLS(pairing.serverID)
    }

    /// Stores `rekeyed`, a new secret for `old`, unless what this phone holds for that server id
    /// changed meanwhile, as when it paired again. Returns whether it was stored.
    @discardableResult
    public func putRekeyed(_ rekeyed: Pairing, replacing old: Pairing) -> Bool {
        Self.rekeyLock.withLock { _ in
            guard let held = pairing(for: old.serverID), held.deviceID == old.deviceID,
                  held.secret == old.secret else { return false }
            put(rekeyed)
            return true
        }
    }

    /// Forgets the secret for `serverID`, as when that Clementine says this phone was removed.
    public func forget(_ serverID: String) {
        storage.remove(Self.pairedPrefix + serverID)
    }

    /// Notes that `serverID` offered encryption, after which this phone never uses the clear with it.
    public func markOffersTLS(_ serverID: String) {
        if !offersTLS(serverID) {
            storage.set(Data([1]), for: Self.offersTLSPrefix + serverID)
        }
    }

    public func offersTLS(_ serverID: String) -> Bool {
        storage.data(for: Self.offersTLSPrefix + serverID) != nil
    }

    /// Notes that `serverID` answered at `endpoint`, as after pairing there, so that a connection to
    /// that address knows which secret to prove.
    public func rememberAddress(_ serverID: String, at endpoint: Endpoint) {
        storage.set(Data(serverID.utf8), for: Self.addressKey(endpoint))
    }

    /// The server id last seen at `endpoint`, if any.
    public func serverID(at endpoint: Endpoint) -> String? {
        storage.data(for: Self.addressKey(endpoint)).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// The pairing for the Clementine last seen at `endpoint`, if this phone holds one.
    public func pairing(at endpoint: Endpoint) -> Pairing? {
        serverID(at: endpoint).flatMap(pairing(for:))
    }

    /// Host names are case-insensitive; an IPv6 address has colons, so the port goes first.
    private static func addressKey(_ endpoint: Endpoint) -> String {
        let host = endpoint.host.trimmingCharacters(in: .whitespaces).lowercased()
        return "\(addressPrefix)\(endpoint.port)/\(host)"
    }

    /// The server ids this phone holds a secret for.
    public func serverIDs() -> [String] {
        storage.accounts().filter { $0.hasPrefix(Self.pairedPrefix) }.map { String($0.dropFirst(Self.pairedPrefix.count)) }
    }
}

/// Generic password items of one Keychain service, one per account.
public struct KeychainPairingStorage: PairingStorage {
    public static let defaultService = "org.clementine-player.remote.pairing"

    private let service: String

    public init(service: String = defaultService) {
        self.service = service
    }

    private func query(_ account: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if let account {
            query[kSecAttrAccount as String] = account
        }
        return query
    }

    public func data(for account: String) -> Data? {
        var query = query(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    public func set(_ data: Data, for account: String) {
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let status = SecItemUpdate(query(account) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = query(account)
            add.merge(attributes) { $1 }
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    public func remove(_ account: String) {
        SecItemDelete(query(account) as CFDictionary)
    }

    public func accounts() -> [String] {
        var query = query()
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return [] }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }
    }
}

/// Items in memory, for tests and previews.
public final class MemoryPairingStorage: PairingStorage {
    private let items = Mutex<[String: Data]>([:])

    public init() {}

    public func data(for account: String) -> Data? { items.withLock { $0[account] } }
    public func set(_ data: Data, for account: String) { items.withLock { $0[account] = data } }
    public func remove(_ account: String) { _ = items.withLock { $0.removeValue(forKey: account) } }
    public func accounts() -> [String] { items.withLock { Array($0.keys) } }
}
