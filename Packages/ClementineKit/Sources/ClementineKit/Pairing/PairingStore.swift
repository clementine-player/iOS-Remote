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
    /// Every store reads and writes the same items: held while changing part of a record.
    private static let recordLock = Mutex(())

    public init(storage: any PairingStorage = KeychainPairingStorage()) {
        self.storage = storage
    }

    private struct Record: Codable {
        var deviceID: String
        var secret: String
        var group: Int
        /// The secret before a re-key, until a connection has used the new one: Clementine seals
        /// pushes with it until then.
        var previousSecret: String?
        /// The count of the last push taken from this Clementine.
        var pushCount: UInt64?

        enum CodingKeys: String, CodingKey {
            case deviceID = "device_id"
            case secret
            case group
            case previousSecret = "previous_secret"
            case pushCount = "push_count"
        }

        init(_ pairing: Pairing) {
            deviceID = pairing.deviceID
            secret = Base64URL.encode(pairing.secret)
            group = pairing.deliveredOverGroup
        }
    }

    private func record(for serverID: String) -> Record? {
        storage.data(for: Self.pairedPrefix + serverID).flatMap { try? JSONDecoder().decode(Record.self, from: $0) }
    }

    private func store(_ record: Record, for serverID: String) {
        guard let data = try? JSONEncoder().encode(record) else { return }
        storage.set(data, for: Self.pairedPrefix + serverID)
    }

    public func pairing(for serverID: String) -> Pairing? {
        guard let record = record(for: serverID),
              let secret = Base64URL.decode(record.secret), secret.count == RemoteKeys.keySize else { return nil }
        return Pairing(serverID: serverID, deviceID: record.deviceID, secret: secret, deliveredOverGroup: record.group)
    }

    /// Stores `pairing`, replacing what this phone held for its server id.
    public func put(_ pairing: Pairing) {
        Self.recordLock.withLock { _ in store(Record(pairing), for: pairing.serverID) }
        markOffersTLS(pairing.serverID)
    }

    /// Stores `rekeyed`, a new secret for `old`, unless what this phone holds for that server id
    /// changed meanwhile, as when it paired again. Returns whether it was stored.
    @discardableResult
    public func putRekeyed(_ rekeyed: Pairing, replacing old: Pairing) -> Bool {
        Self.recordLock.withLock { _ in
            guard let held = record(for: old.serverID), held.deviceID == old.deviceID,
                  held.secret == Base64URL.encode(old.secret) else { return false }
            var record = Record(rekeyed)
            record.previousSecret = held.secret
            // Clementine's count carries on over a re-key.
            record.pushCount = held.pushCount
            store(record, for: old.serverID)
            return true
        }
    }

    /// Notes that a connection to `serverID` has used `key`, the PSK of one of this phone's
    /// secrets. If that's the current one, Clementine has dropped the one before it, and so does
    /// this phone.
    public func connected(to serverID: String, withKey key: Data) {
        Self.recordLock.withLock { _ in
            guard var held = record(for: serverID), held.previousSecret != nil,
                  let secret = Base64URL.decode(held.secret), RemoteKeys.devicePsk(secret: secret) == key
            else { return }
            held.previousSecret = nil
            store(held, for: serverID)
        }
    }

    /// The secrets `serverID` may have sealed a push with: the current one, and while re-keying,
    /// the one before it.
    func pushSecrets(for serverID: String) -> [Data] {
        guard let held = record(for: serverID) else { return [] }
        return [held.secret, held.previousSecret].compactMap { $0.flatMap(Base64URL.decode) }
    }

    /// The count of the last push taken from `serverID`; 0 before the first.
    public func lastPushCount(for serverID: String) -> UInt64 {
        record(for: serverID)?.pushCount ?? 0
    }

    /// Takes the push numbered `count` from `serverID`: false if it isn't newer than the last.
    func takePush(_ count: UInt64, from serverID: String) -> Bool {
        Self.recordLock.withLock { _ in
            guard var held = record(for: serverID), count > held.pushCount ?? 0 else { return false }
            held.pushCount = count
            store(held, for: serverID)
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

    /// Every address `serverID` was the last to answer at, in no order.
    public func endpoints(for serverID: String) -> [Endpoint] {
        storage.accounts().filter { $0.hasPrefix(Self.addressPrefix) }.compactMap { account in
            guard storage.data(for: account) == Data(serverID.utf8) else { return nil }
            let parts = account.dropFirst(Self.addressPrefix.count).split(separator: "/", maxSplits: 1)
            guard parts.count == 2, let port = UInt16(parts[0]) else { return nil }
            return Endpoint(host: String(parts[1]), port: port)
        }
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

/// Generic password items of one Keychain service, one per account. In the app and its widget
/// they're in the app group they share, as the widget's buttons connect to Clementine too.
public struct KeychainPairingStorage: PairingStorage {
    public static let defaultService = "org.clementine-player.remote.pairing"

    /// The app group, from Info.plist: none in tests.
    public static var sharedGroup: String? {
        Bundle.main.object(forInfoDictionaryKey: "AppGroup") as? String
    }

    private let service: String
    private let group: String?

    public init(service: String = defaultService, group: String? = sharedGroup) {
        self.service = service
        self.group = group
    }

    /// Moves items to the group the widget can read: builds before it was shared kept them in the
    /// app's own. Queries without a group look in every one the app has.
    public func moveToSharedGroup() {
        guard let group else { return }
        for account in accounts() where data(for: account, in: group) == nil {
            SecItemUpdate(query(account) as CFDictionary, [kSecAttrAccessGroup as String: group] as CFDictionary)
        }
    }

    private func data(for account: String, in group: String) -> Data? {
        var query = query(account)
        query[kSecAttrAccessGroup as String] = group
        return data(matching: query)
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
        data(matching: query(account))
    }

    private func data(matching query: [String: Any]) -> Data? {
        var query = query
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
            if let group {
                add[kSecAttrAccessGroup as String] = group
            }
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
