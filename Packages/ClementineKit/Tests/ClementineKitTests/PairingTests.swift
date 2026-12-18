import Foundation
import Testing
@testable import ClementineKit

private func hex(_ text: String) -> Data {
    var data = Data()
    var index = text.startIndex
    while index < text.endIndex {
        let next = text.index(index, offsetBy: 2)
        data.append(UInt8(text[index..<next], radix: 16)!)
        index = next
    }
    return data
}

private func bytes(from start: Int, count: Int) -> Data {
    Data((0..<count).map { UInt8(start + $0) })
}

/// The derivations match Clementine's. The vectors are the ones in Clementine's
/// tests/remotepairing_test.cpp, computed separately in Python from docs/remote-protocol.md, and
/// the Android client checks the same ones.
struct RemoteKeysTests {
    let words = RemoteKeys.pairingWords

    @Test func hkdfMatchesRFC5869TestCase3() {
        #expect(RemoteKeys.hkdf(salt: Data(), ikm: Data(repeating: 0x0b, count: 22), length: 42)
            == hex("8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d9d201395faa4b61a96c8"))
    }

    @Test func pairingKeyComesFromTheCanonicalCode() {
        #expect(RemoteKeys.pairingKey(canonicalCode: "mango-dime-prong-bok-canon-stung-clash-panda")
            == hex("58d76f908c6238941c5f455faea49fc3eea0eaa85818d53c05e29effa85418d8"))
    }

    @Test func linkKeyComesFromTheLinkSecret() {
        #expect(RemoteKeys.linkKey(linkSecret: bytes(from: 0, count: 32))
            == hex("2a4a5e0c7234badf52c149b9287b69d5dab6b355416cf278e3220325aeedc21f"))
    }

    @Test func deviceKeysComeFromTheSecret() {
        let secret = bytes(from: 0, count: 32)
        #expect(RemoteKeys.devicePsk(secret: secret)
            == hex("da170f72d5f6d4e691601317a2d5ccdc0fbf014fc1c285690e5602ea1597b238"))
        #expect(RemoteKeys.identityKey(secret: secret)
            == hex("c6eeb6899162a061234a4705de119d6e145107acc48d93998c4bcc6e9db3d46e"))
        #expect(RemoteKeys.deviceIdentity(secret: secret, nonce: bytes(from: 32, count: 16))
            == "d1:ICEiIyQlJicoKSorLC0uLw.sxak4TIoD-Ytp_6yfOlpZw")
    }

    @Test func eachConnectionHasItsOwnIdentity() {
        let secret = bytes(from: 0, count: 32)
        let first = RemoteKeys.newDeviceIdentity(secret: secret)
        let second = RemoteKeys.newDeviceIdentity(secret: secret)
        #expect(first != second)
        #expect(first.count == 48)
        #expect(second.count == 48)
    }

    @Test func zeroconfTagComesFromTheServerID() {
        #expect(RemoteKeys.zeroconfTag(serverID: "0b5c2f3e-7a41-4d8e-9c1f-2a6b8d4e0f13") == "7tMkv-aeCxp20LT8")
    }

    @Test func wordsAreTheShortListWithoutYoYo() {
        #expect(words.count == 1295)
        #expect(words.contains("acid") && words.contains("zoom") && !words.contains("yo-yo"))
    }

    @Test func typedCodesBecomeCanonical() {
        let canonical = "mango-dime-prong-bok-canon-stung-clash-panda"
        #expect(RemoteKeys.canonicalPairingCode(canonical, words: words) == canonical)
        #expect(RemoteKeys.canonicalPairingCode("  Mango dime PRONG bok\ncanon - stung clash panda ", words: words)
            == canonical)
        #expect(RemoteKeys.canonicalPairingCode("mango1dime.prong_bok\u{a0}canon\u{2014}stung,clash panda", words: words)
            == canonical)
        // Seven words, nine words, a word that isn't in the list, and letters that aren't ASCII: a
        // dotted capital I isn't "i".
        #expect(RemoteKeys.canonicalPairingCode("mango dime prong bok canon stung clash", words: words) == nil)
        #expect(RemoteKeys.canonicalPairingCode("\(canonical) acid", words: words) == nil)
        #expect(RemoteKeys.canonicalPairingCode("mango dime prong bok canon stung clash pandas", words: words) == nil)
        #expect(RemoteKeys.canonicalPairingCode("mango dime prong bok canon stung clash pand\u{130}", words: words) == nil)
        #expect(RemoteKeys.canonicalPairingCode("m\u{e1}ngo dime prong bok canon stung clash panda", words: words) == nil)
    }

    @Test func base64URLIsUnpaddedAndCanonical() {
        #expect(Base64URL.encode(bytes(from: 0, count: 32)) == "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8")
        #expect(Base64URL.decode("AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8") == bytes(from: 0, count: 32))
        #expect(Base64URL.decode("ICEiIyQlJicoKSorLC0uLw") == bytes(from: 32, count: 16))
        // Padding, other alphabets, and spare bits that are set.
        #expect(Base64URL.decode("ICEiIyQlJicoKSorLC0uLw==") == nil)
        #expect(Base64URL.decode("ICEiIyQlJicoKSorLC0u/w") == nil)
        #expect(Base64URL.decode("ICEiIyQlJicoKSorLC0uLx") == nil)
    }
}

/// Reads the links Clementine's QR code carries (Clementine's tests/remotepairing_test.cpp makes
/// this one).
struct PairingLinkTests {
    let link = "clementine-remote://pair?v=1&host=192.168.1.20&host=fd00::20"
        + "&host=zem.local&port=5500&id=0b5c2f3e-7a41-4d8e-9c1f-2a6b8d4e0f13"
        + "&secret=AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"

    private func parse(_ text: String) -> PairingLink? {
        URL(string: text).flatMap { PairingLink(url: $0) }
    }

    /// `link` without the parameter `name`.
    private func without(_ name: String) -> String {
        let base = String(link.prefix { $0 != "?" })
        let query = link.drop { $0 != "?" }.dropFirst()
        let kept = query.split(separator: "&").filter { !$0.hasPrefix("\(name)=") }
        return base + "?" + kept.joined(separator: "&")
    }

    @Test func readsClementinesLink() throws {
        let parsed = try #require(parse(link))
        #expect(parsed.hosts == ["192.168.1.20", "fd00::20", "zem.local"])
        #expect(parsed.port == 5500)
        #expect(parsed.serverID == "0b5c2f3e-7a41-4d8e-9c1f-2a6b8d4e0f13")
        #expect(parsed.linkSecret == bytes(from: 0, count: 32))
        #expect(parsed.psk.identity == "l1")
        #expect(parsed.psk.key == hex("2a4a5e0c7234badf52c149b9287b69d5dab6b355416cf278e3220325aeedc21f"))
    }

    @Test func percentEncodingAndUnknownParametersAreFine() {
        let parsed = parse(
            "CLEMENTINE-REMOTE://pair?v=1&future=yes&host=fd00%3A%3A20&port=5500&id=abc"
                + "&secret=AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8")
        #expect(parsed?.hosts == ["fd00::20"])
    }

    @Test func refusesWhatIsntAUsableLink() {
        #expect(parse(link.replacingOccurrences(of: "v=1", with: "v=2")) == nil)
        for name in ["v", "host", "port", "id", "secret"] {
            #expect(parse(without(name)) == nil, "without \(name)")
        }
        #expect(parse(link.replacingOccurrences(of: "port=5500", with: "port=70000")) == nil)
        // A short secret, padding, and another scheme or host.
        #expect(parse(link.replacingOccurrences(of: "Hh8", with: "Hh")) == nil)
        #expect(parse(link + "=") == nil)
        #expect(parse(link.replacingOccurrences(of: "clementine-remote://", with: "http://")) == nil)
        #expect(parse(link.replacingOccurrences(of: "://pair", with: "://connect")) == nil)
        #expect(parse("not a link") == nil)
    }

    @Test func theQueryReadsTheSameOnAnotherScheme() {
        let query = String(link.drop { $0 != "?" }.dropFirst())
        #expect(PairingLink(query: query)?.port == 5500)
    }
}

struct PairingStoreTests {
    let secret = bytes(from: 0, count: 32)

    @Test func keepsAPairingPerServerID() {
        let storage = MemoryPairingStorage()
        let store = PairingStore(storage: storage)
        store.put(Pairing(serverID: "zem", deviceID: "AAAAAAAAAAAAAAAAAAAAAA", secret: secret, deliveredOverGroup: 0x11EC))
        store.put(Pairing(
            serverID: "marvin", deviceID: "BBBBBBBBBBBBBBBBBBBBBB", secret: bytes(from: 1, count: 32),
            deliveredOverGroup: 0))

        let again = PairingStore(storage: storage)
        let zem = again.pairing(for: "zem")
        #expect(zem?.deviceID == "AAAAAAAAAAAAAAAAAAAAAA")
        #expect(zem?.secret == secret)
        #expect(zem?.deliveredOverGroup == 0x11EC)
        #expect(Set(again.serverIDs()) == ["zem", "marvin"])
        #expect(again.pairing(for: "someone-else") == nil)
    }

    @Test func pairingAgainReplacesTheSecret() {
        let store = PairingStore(storage: MemoryPairingStorage())
        store.put(Pairing(serverID: "zem", deviceID: "AAAAAAAAAAAAAAAAAAAAAA", secret: secret, deliveredOverGroup: 0))
        store.put(Pairing(
            serverID: "zem", deviceID: "CCCCCCCCCCCCCCCCCCCCCC", secret: bytes(from: 2, count: 32),
            deliveredOverGroup: 0))
        #expect(store.pairing(for: "zem")?.deviceID == "CCCCCCCCCCCCCCCCCCCCCC")
        #expect(store.serverIDs() == ["zem"])
    }

    @Test func aServerThatOfferedTLSIsRememberedAfterItsSecretIsForgotten() {
        let store = PairingStore(storage: MemoryPairingStorage())
        #expect(!store.offersTLS("zem"))
        store.put(Pairing(serverID: "zem", deviceID: "AAAAAAAAAAAAAAAAAAAAAA", secret: secret, deliveredOverGroup: 0))
        #expect(store.offersTLS("zem"))
        store.forget("zem")
        #expect(store.pairing(for: "zem") == nil)
        #expect(store.offersTLS("zem"))

        store.markOffersTLS("marvin")
        #expect(store.pairing(for: "marvin") == nil)
        #expect(store.offersTLS("marvin"))
    }

    @Test func eachConnectionGetsAFreshIdentityForTheSameKey() {
        let pairing = Pairing(serverID: "zem", deviceID: "AAAAAAAAAAAAAAAAAAAAAA", secret: secret, deliveredOverGroup: 0)
        let first = pairing.newPsk()
        let second = pairing.newPsk()
        #expect(first.identity != second.identity)
        #expect(first.identity.hasPrefix("d1:"))
        #expect(first.key == hex("da170f72d5f6d4e691601317a2d5ccdc0fbf014fc1c285690e5602ea1597b238"))
        #expect(second.key == first.key)
    }
}

/// Pairing over a channel that's already open: the TLS handshake comes before it, and the
/// messages are the same in the clear.
struct PairingClientTests {
    let serverID = "0b5c2f3e-7a41-4d8e-9c1f-2a6b8d4e0f13"
    let secret = bytes(from: 0, count: 32)

    private func paired(serverID: String, secret: Data) -> RemoteMessage {
        RemoteMessage(.paired) {
            $0.responsePaired.deviceID = "AAAAAAAAAAAAAAAAAAAAAA"
            $0.responsePaired.deviceSecret = secret
            $0.responsePaired.serverID = serverID
        }
    }

    private func pair(
        replying reply: RemoteMessage, expectedServerID: String?, replacesDeviceID: String? = nil
    ) async throws -> (PairingResult, [RemoteMessage]) {
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        clementine.respond { message, client in
            guard message.type == .requestPair else { return }
            try? await client.send(reply)
        }
        let channel = MessageChannel(endpoint: clementine.endpoint)
        defer { channel.cancel() }
        try await channel.open()
        let result = await PairingClient.pair(
            over: channel, clientName: "John's iPhone", expectedServerID: expectedServerID,
            replacesDeviceID: replacesDeviceID)
        return (result, clementine.received)
    }

    @Test func pairingGivesTheDeviceSecret() async throws {
        let (result, received) = try await pair(
            replying: paired(serverID: serverID, secret: secret), expectedServerID: serverID,
            replacesDeviceID: "BBBBBBBBBBBBBBBBBBBBBB")
        #expect(result == .paired(Pairing(
            serverID: serverID, deviceID: "AAAAAAAAAAAAAAAAAAAAAA", secret: secret, deliveredOverGroup: 0)))
        let request = try #require(received.first)
        #expect(request.type == .requestPair)
        #expect(request.type.rawValue == 420)
        #expect(request.requestPair.clientName == "John's iPhone")
        #expect(request.requestPair.platform == .ios)
        #expect(request.requestPair.replacesDeviceID == "BBBBBBBBBBBBBBBBBBBBBB")
    }

    @Test func typedWordsNeedNoServerID() async throws {
        let (result, received) = try await pair(
            replying: paired(serverID: serverID, secret: secret), expectedServerID: nil)
        guard case .paired(let pairing) = result else {
            Issue.record("not paired: \(result)")
            return
        }
        #expect(pairing.serverID == serverID)
        #expect(received.first?.requestPair.hasReplacesDeviceID == false)
    }

    @Test func anotherClementineIsRefused() async throws {
        let (result, _) = try await pair(
            replying: paired(serverID: "someone-else", secret: secret), expectedServerID: serverID)
        #expect(result == .otherServer)
    }

    @Test func aShortSecretIsntAPairing() async throws {
        let (result, _) = try await pair(
            replying: paired(serverID: serverID, secret: bytes(from: 0, count: 16)), expectedServerID: serverID)
        #expect(result == .cantConnect)
    }

    @Test func aRefusalIsReported() async throws {
        let refusal = RemoteMessage(.disconnect) { $0.responseDisconnect.reasonDisconnect = .pairingRefused }
        let (result, _) = try await pair(replying: refusal, expectedServerID: serverID)
        #expect(result == .refused)
    }

    @Test func nothingListeningCantConnect() async {
        let result = await PairingClient.pair(
            endpoint: Endpoint(host: "127.0.0.1", port: 1), psk: .pairing(canonicalCode: "mango-dime"),
            clientName: "iPhone")
        #expect(result == .cantConnect)
    }
}
