import Foundation
import Testing
@testable import ClementineKit

/// TLS 1.3 with a pre-shared key over OpenSSL, against a Clementine whose end is set up as
/// Clementine's own (src/networkremote/pairing/remotetls.cpp): real handshakes, not stand-ins.
struct TlsTests {
    let key = Psk(identity: "d1:test", key: Data((0..<32).map { UInt8($0) }))

    @Test func messagesGoBothWaysInsideTls() async throws {
        let clementine = try await FakeClementine(psk: key)
        defer { clementine.stop() }
        clementine.respondLikeClementine()

        let channel = MessageChannel(endpoint: clementine.endpoint, psk: key)
        defer { channel.cancel() }
        try await channel.open()
        // The hybrid post-quantum key exchange, which both ends have.
        #expect(channel.tlsGroup == "X25519MLKEM768")
        #expect(channel.tlsGroupCode == 0x11EC)

        try await channel.send(RemoteMessage(.connect))
        for expected in FakeClementine.firstData {
            let message = try await channel.receive(timeout: .seconds(5))
            #expect(message.type == expected.type)
        }
        #expect(clementine.received.map(\.type) == [.connect])
    }

    @Test func aMessageLongerThanARecordArrivesWhole() async throws {
        let clementine = try await FakeClementine(psk: key)
        defer { clementine.stop() }
        // TLS records carry at most 16 KB.
        let version = String(repeating: "1.4.1-", count: 20_000)
        clementine.respond { message, client in
            guard message.type == .connect else { return }
            try? await client.send(RemoteMessage(.info) { $0.responseClementineInfo.version = version })
        }

        let channel = MessageChannel(endpoint: clementine.endpoint, psk: key)
        defer { channel.cancel() }
        try await channel.open()
        try await channel.send(RemoteMessage(.connect))
        let message = try await channel.receive(timeout: .seconds(5))
        #expect(message.responseClementineInfo.version == version)
    }

    @Test func aWrongKeyFailsTheHandshake() async throws {
        let clementine = try await FakeClementine(psk: key)
        defer { clementine.stop() }

        let wrong = Psk(identity: key.identity, key: Data(repeating: 7, count: 32))
        let channel = MessageChannel(endpoint: clementine.endpoint, psk: wrong)
        defer { channel.cancel() }
        await #expect(throws: ChannelError.handshakeFailed) {
            try await channel.open()
        }
        try await clementine.waitUntil { $0.failedHandshakes == 1 }
        #expect(clementine.received.isEmpty)
    }

    @Test func anUnknownIdentityFailsTheHandshake() async throws {
        let clementine = try await FakeClementine(psk: key)
        defer { clementine.stop() }

        let other = Psk(identity: "d1:other", key: key.key)
        let channel = MessageChannel(endpoint: clementine.endpoint, psk: other)
        defer { channel.cancel() }
        await #expect(throws: ChannelError.handshakeFailed) {
            try await channel.open()
        }
    }

    @Test func aClementineInTheClearFailsTheHandshake() async throws {
        let clementine = try await FakeClementine()
        defer { clementine.stop() }

        let channel = MessageChannel(endpoint: clementine.endpoint, psk: key)
        defer { channel.cancel() }
        await #expect(throws: ChannelError.handshakeFailed) {
            try await channel.open()
        }
    }

    @Test func pairingRecordsTheKeyExchangeItWasDeliveredOver() async throws {
        let code = "mango-dime-prong-bok-canal-fig-otter-zest"
        let clementine = try await FakeClementine(psk: .pairing(canonicalCode: code))
        defer { clementine.stop() }
        let secret = Data(repeating: 9, count: RemoteKeys.keySize)
        clementine.respond { message, client in
            guard message.type == .requestPair else { return }
            try? await client.send(RemoteMessage(.paired) {
                $0.responsePaired.serverID = "zem"
                $0.responsePaired.deviceID = "AAAAAAAAAAAAAAAAAAAAAA"
                $0.responsePaired.deviceSecret = secret
            })
        }

        let result = await PairingClient.pair(
            endpoint: clementine.endpoint, psk: .pairing(canonicalCode: code), clientName: "iPhone")
        #expect(result == .paired(Pairing(
            serverID: "zem", deviceID: "AAAAAAAAAAAAAAAAAAAAAA", secret: secret, deliveredOverGroup: 0x11EC)))
    }

    @Test func rekeyingOverTheHybridGroupGivesANewSecret() async throws {
        let clementine = try await FakeClementine(psk: key)
        defer { clementine.stop() }
        let secret = Data(repeating: 9, count: RemoteKeys.keySize)
        clementine.respond { message, client in
            guard message.type == .requestPair else { return }
            try? await client.send(RemoteMessage(.paired) {
                $0.responsePaired.serverID = "zem"
                $0.responsePaired.deviceID = "AAAAAAAAAAAAAAAAAAAAAA"
                $0.responsePaired.deviceSecret = secret
            })
        }

        let overX25519 = Pairing(
            serverID: "zem", deviceID: "AAAAAAAAAAAAAAAAAAAAAA", secret: Data(repeating: 7, count: RemoteKeys.keySize),
            deliveredOverGroup: 0x001D)
        let rekeyed = await PairingClient.rekey(overX25519, at: clementine.endpoint, psk: key)
        #expect(rekeyed == Pairing(
            serverID: "zem", deviceID: "AAAAAAAAAAAAAAAAAAAAAA", secret: secret, deliveredOverGroup: 0x11EC))
        #expect(clementine.received.map(\.type) == [.requestPair])
        #expect(clementine.received.first?.requestPair.platform == .ios)
    }

    @Test func aSecretForAnotherRecordIsNotTaken() async throws {
        let clementine = try await FakeClementine(psk: key)
        defer { clementine.stop() }
        clementine.respond { message, client in
            guard message.type == .requestPair else { return }
            try? await client.send(RemoteMessage(.paired) {
                $0.responsePaired.serverID = "zem"
                $0.responsePaired.deviceID = "BBBBBBBBBBBBBBBBBBBBBB"
                $0.responsePaired.deviceSecret = Data(repeating: 9, count: RemoteKeys.keySize)
            })
        }

        let overX25519 = Pairing(
            serverID: "zem", deviceID: "AAAAAAAAAAAAAAAAAAAAAA", secret: Data(repeating: 7, count: RemoteKeys.keySize),
            deliveredOverGroup: 0x001D)
        #expect(await PairingClient.rekey(overX25519, at: clementine.endpoint, psk: key) == nil)
    }

    @Test func aSecretAlreadyFromTheHybridGroupIsNotRekeyed() async throws {
        let clementine = try await FakeClementine(psk: key)
        defer { clementine.stop() }
        clementine.respondLikeClementine()

        let overHybrid = Pairing(
            serverID: "zem", deviceID: "AAAAAAAAAAAAAAAAAAAAAA", secret: Data(repeating: 7, count: RemoteKeys.keySize),
            deliveredOverGroup: 0x11EC)
        #expect(await PairingClient.rekey(overHybrid, at: clementine.endpoint, psk: key) == nil)
        #expect(clementine.received.isEmpty)
    }
}
