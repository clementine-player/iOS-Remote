import Testing
@testable import ClementineKit

/// The session says whether its connection is encrypted, from each INFO.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct EncryptionTests {
    static func info(_ features: [Pb_Remote_ServerFeature]) -> RemoteMessage {
        RemoteMessage(.info) {
            $0.responseClementineInfo.version = "1.5"
            $0.responseClementineInfo.features = features
        }
    }

    @Test func followsEachInfo() {
        let session = RemoteSession()
        #expect(session.encryption == nil)

        session.apply(Self.info([.tlsPsk]), encrypted: true)
        #expect(session.encryption == .encrypted)

        session.apply(Self.info([.tlsPsk]))
        #expect(session.encryption == .pairingOffered)

        session.apply(Self.info([]))
        #expect(session.encryption == .notOffered)
    }

    @Test func aClementineInTheClearOffersPairingWhenItCanEncrypt() async throws {
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        clementine.respondLikeClementine(extra: [Self.info([.tlsPsk])])

        let session = RemoteSession()
        session.connect(to: clementine.endpoint, authCode: 0)
        try await eventually { session.encryption == .pairingOffered }

        session.disconnect()
        try await eventually { session.status == .disconnected }
        #expect(session.encryption == nil)
    }
}
