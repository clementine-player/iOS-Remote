import CryptoKit
import Foundation
import Testing
@testable import ClementineKit

private func secret(_ first: UInt8) -> Data {
    Data((0..<32).map { first + $0 })
}

private func pairing(_ serverID: String, _ secret: Data) -> Pairing {
    Pairing(serverID: serverID, deviceID: "AAAAAAAAAAAAAAAAAAAAAA", secret: secret, deliveredOverGroup: 0)
}

/// A push from the Clementine that shares `secret` with this phone.
private func nudge(_ count: UInt64, secret: Data) throws -> Data {
    var nudge = Pb_Remote_PushNudge()
    nudge.count = count
    nudge.reason = .syncEdits
    let key = SymmetricKey(data: RemoteKeys.pushKey(secret: secret))
    return try ChaChaPoly.seal(try nudge.serializedData(), using: key).combined
}

/// Opening the pushes Clementine wakes the phone with, and taking each once.
struct PushNudgesTests {
    let pairings = PairingStore(storage: MemoryPairingStorage())

    /// The one in "Waking a phone" in Clementine's docs/remote-protocol.md.
    @Test func opensTheDocumentsNudge() throws {
        let sealed = try #require(Base64URL.decode("ICEiIyQlJicoKSorQAi5EOi9PVQqDxLkdLctueTNV_U8hSGeJp-v"))
        let opened = try #require(PushNudges.open(sealed, secret: secret(0)))
        #expect(opened.count == 1)
        #expect(opened.reason == .syncEdits)
    }

    @Test func readsTheNudgeFromAPush() {
        let payload: [AnyHashable: Any] = ["aps": ["content-available": 1], "n": "AAECAw"]
        #expect(PushNudges.sealed(in: payload) == Data([0, 1, 2, 3]))
        #expect(PushNudges.sealed(in: ["aps": ["content-available": 1]]) == nil)
        #expect(PushNudges.sealed(in: ["n": "not base64url!"]) == nil)
    }

    @Test func findsTheClementineThatSentIt() throws {
        pairings.put(pairing("zem", secret(0)))
        pairings.put(pairing("marvin", secret(1)))

        #expect(PushNudges.take(try nudge(1, secret: secret(1)), in: pairings)
            == TakenNudge(serverID: "marvin", reason: .syncEdits))
        #expect(pairings.lastPushCount(for: "marvin") == 1)
        #expect(pairings.lastPushCount(for: "zem") == 0)
    }

    @Test func leavesOneNoKeyOpens() throws {
        pairings.put(pairing("zem", secret(0)))
        #expect(PushNudges.take(try nudge(1, secret: secret(1)), in: pairings) == nil)
        #expect(PushNudges.take(Data(), in: pairings) == nil)
        var changed = try nudge(1, secret: secret(0))
        changed[changed.count - 1] ^= 1
        #expect(PushNudges.take(changed, in: pairings) == nil)
        #expect(pairings.lastPushCount(for: "zem") == 0)
    }

    @Test func takesEachOnlyOnceAndNoneOlder() throws {
        pairings.put(pairing("zem", secret(0)))
        let second = try nudge(2, secret: secret(0))
        #expect(PushNudges.take(second, in: pairings) != nil)
        #expect(PushNudges.take(second, in: pairings) == nil)
        #expect(PushNudges.take(try nudge(1, secret: secret(0)), in: pairings) == nil)
        #expect(PushNudges.take(try nudge(3, secret: secret(0)), in: pairings) != nil)
    }

    @Test func takesTheOldSecretsUntilTheNewOneHasConnected() throws {
        let old = pairing("zem", secret(0))
        pairings.put(old)
        #expect(PushNudges.take(try nudge(4, secret: secret(0)), in: pairings) != nil)
        #expect(pairings.putRekeyed(pairing("zem", secret(1)), replacing: old))
        // The count carries on.
        #expect(pairings.lastPushCount(for: "zem") == 4)

        #expect(PushNudges.take(try nudge(5, secret: secret(0)), in: pairings) != nil)
        // A connection made with the old one, before the new one arrived, changes nothing.
        pairings.connected(to: "zem", withKey: RemoteKeys.devicePsk(secret: secret(0)))
        #expect(PushNudges.take(try nudge(6, secret: secret(0)), in: pairings) != nil)

        pairings.connected(to: "zem", withKey: RemoteKeys.devicePsk(secret: secret(1)))
        #expect(PushNudges.take(try nudge(7, secret: secret(0)), in: pairings) == nil)
        #expect(PushNudges.take(try nudge(7, secret: secret(1)), in: pairings) != nil)
        #expect(pairings.pairing(for: "zem")?.secret == secret(1))
    }

    @Test func startsCountingAgainWhenPairedAgain() throws {
        pairings.put(pairing("zem", secret(0)))
        #expect(PushNudges.take(try nudge(9, secret: secret(0)), in: pairings) != nil)
        pairings.put(pairing("zem", secret(1)))
        #expect(pairings.lastPushCount(for: "zem") == 0)
        #expect(PushNudges.take(try nudge(1, secret: secret(1)), in: pairings) != nil)
    }

    @Test func listsWhereAClementineAnswered() {
        pairings.rememberAddress("zem", at: Endpoint(host: "192.168.1.20", port: 5500))
        pairings.rememberAddress("zem", at: Endpoint(host: "fd00::20", port: 5501))
        pairings.rememberAddress("marvin", at: Endpoint(host: "192.168.1.21", port: 5500))
        #expect(Set(pairings.endpoints(for: "zem"))
            == [Endpoint(host: "192.168.1.20", port: 5500), Endpoint(host: "fd00::20", port: 5501)])
    }
}

/// Telling Clementine where to push to.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct PushRegistrarTests {
    let settings = Settings(suiteName: "PushTests-\(UUID().uuidString)")
    let pairings = PairingStore(storage: MemoryPairingStorage())
    let token = PushToken(token: Data([1, 2, 3]), service: .apnsProduction)

    /// A session connected to `clementine`, which said it sends pushes, inside TLS if `encrypted`.
    private func connected(to clementine: FakeClementine, encrypted: Bool = true) async throws -> RemoteSession {
        clementine.respondLikeClementine()
        let session = RemoteSession()
        session.connect(to: clementine.endpoint, authCode: 0)
        try await eventually { session.status == .connected }
        session.apply(SyncerTests.syncingInfo(features: [.sync, .push]), encrypted: encrypted)
        return session
    }

    private func registrations(_ clementine: FakeClementine) -> [Pb_Remote_RequestReportPushRegistration] {
        clementine.received.filter { $0.type == .reportPushRegistration }.map(\.requestReportPushRegistration)
    }

    @Test func sendsTheTokenWhileTheSettingIsOn() async throws {
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        pairings.put(pairing(SyncerTests.server, secret(0)))
        #expect(pairings.takePush(7, from: SyncerTests.server))
        let session = try await connected(to: clementine)
        let registrar = PushRegistrar(session: session, settings: settings, pairings: pairings)
        // Nothing to say before there's a token.
        registrar.register(with: session)

        registrar.tokenChanged(to: token)
        try await eventually { registrations(clementine).count == 1 }
        #expect(registrations(clementine)[0].service == .apnsProduction)
        #expect(registrations(clementine)[0].token == Data([1, 2, 3]))
        #expect(registrations(clementine)[0].lastCount == 7)

        settings.store.set(false, forKey: SettingKey.backgroundSync)
        registrar.settingsChanged()
        try await eventually { registrations(clementine).count == 2 }
        #expect(!registrations(clementine)[1].hasService)
        #expect(!registrations(clementine)[1].hasToken)
        #expect(registrar.token == nil)

        // On again, it waits for iOS to give the token back, though it's the same one.
        settings.store.set(true, forKey: SettingKey.backgroundSync)
        registrar.settingsChanged()
        registrar.tokenChanged(to: token)
        try await eventually { registrations(clementine).count == 3 }
        #expect(registrations(clementine)[2].token == Data([1, 2, 3]))
        await session.finishAndDisconnect()
    }

    @Test func keepsTheTokenFromAClementineInTheClear() async throws {
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        let session = try await connected(to: clementine, encrypted: false)
        let registrar = PushRegistrar(session: session, settings: settings, pairings: pairings)
        registrar.tokenChanged(to: token)
        // The goodbye comes after everything sent before it.
        await session.finishAndDisconnect()
        try await clementine.waitUntil { $0.received.contains { $0.type == .disconnect } }
        #expect(registrations(clementine).isEmpty)
    }
}

/// What the phone does when a push wakes it.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct PushWakeTests {
    let store: SyncStore
    let session = RemoteSession()
    let pairings = PairingStore(storage: MemoryPairingStorage())

    init() throws {
        store = try SyncStore(url: nil)
        pairings.put(pairing(SyncerTests.server, secret(0)))
    }

    /// Clementine with the change to keep playlist/7 waiting, which it sends once the phone says
    /// it takes changes.
    private func clementineWithAChange() async throws -> FakeClementine {
        let clementine = try await FakeClementine()
        clementine.respond { message, client in
            switch message.type {
            case .connect:
                let info = SyncerTests.syncingInfo(features: [.sync, .syncState, .syncEdits])
                for reply in [info] + FakeClementine.firstData.dropFirst() {
                    try? await client.send(reply)
                }
            case .reportSyncState where message.requestReportSyncState.features.contains(.edits)
                && message.requestReportSyncState.rules.isEmpty:
                try? await client.send(RemoteMessage(.syncEdits) {
                    var edit = Pb_Remote_SyncEdit()
                    edit.editID = "edit_1"
                    edit.kind = .addRule
                    edit.rule.sourceID = "playlist/7"
                    edit.rule.title = "Running"
                    edit.rule.kind = .playlist
                    $0.responseSyncEdits.edits = [edit]
                })
            case .requestSyncManifest:
                try? await client.send(SyncerTests.manifest(message.requestSyncManifest.sourceID))
            default:
                break
            }
        }
        return clementine
    }

    private func wake(_ sealed: Data, at endpoint: Endpoint, downloads: Bool) async -> Bool {
        pairings.rememberAddress(SyncerTests.server, at: endpoint)
        let settings = BackgroundSyncTests.settings(endpoint)
        let syncer = Syncer(
            session: session, store: store, folder: FileManager.default.temporaryDirectory, settings: settings)
        return await BackgroundSync.wake(
            by: sealed, session: session, syncer: syncer, settings: settings, pairings: pairings, downloads: downloads)
    }

    @Test func takesTheChangesAnswersThemAndSyncs() async throws {
        let clementine = try await clementineWithAChange()
        defer { clementine.stop() }

        #expect(await wake(try nudge(1, secret: secret(0)), at: clementine.endpoint, downloads: true))

        #expect(try await store.rules(serverID: SyncerTests.server).map(\.title) == ["Running"])
        try await clementine.waitUntil { $0.received.contains { $0.type == .disconnect } }
        // Answered, synced, and reported, before it disconnects.
        let types = clementine.received.map(\.type)
        let answered = try #require(types.firstIndex(of: .reportSyncEditsResult))
        let synced = try #require(types.firstIndex(of: .requestSyncManifest))
        let reported = try #require(types.lastIndex(of: .reportSyncState))
        #expect(answered < synced)
        #expect(synced < reported)
        #expect(types.last == .disconnect)
        #expect(clementine.received[answered].requestReportSyncEditsResult.results.map(\.outcome) == [.applied])
        #expect(session.status == .disconnected)
    }

    @Test func takesTheChangesOverANetworkDownloadsArentAllowedOn() async throws {
        let clementine = try await clementineWithAChange()
        defer { clementine.stop() }

        #expect(await wake(try nudge(1, secret: secret(0)), at: clementine.endpoint, downloads: false))

        try await clementine.waitUntil { $0.received.contains { $0.type == .disconnect } }
        #expect(clementine.received.contains { $0.type == .reportSyncEditsResult })
        #expect(!clementine.received.contains { $0.type == .requestSyncManifest })
        #expect(clementine.received.last { $0.type == .reportSyncState }?.requestReportSyncState.rules.count == 1)
    }

    @Test func triesTheNextAddressWhenOneDoesntAnswer() async throws {
        let clementine = try await clementineWithAChange()
        defer { clementine.stop() }
        // Something else has the address the app last connected to, and says nothing.
        let other = try await FakeClementine()
        defer { other.stop() }
        other.respond { _, _ in }
        pairings.rememberAddress(SyncerTests.server, at: clementine.endpoint)

        #expect(await wake(try nudge(1, secret: secret(0)), at: other.endpoint, downloads: false))

        #expect(other.received.contains { $0.type == .connect })
        try await clementine.waitUntil { $0.received.contains { $0.type == .reportSyncEditsResult } }
    }

    @Test func doesntConnectForAPushItCantOpen() async throws {
        let clementine = try await clementineWithAChange()
        defer { clementine.stop() }
        #expect(!(await wake(try nudge(1, secret: secret(5)), at: clementine.endpoint, downloads: true)))
        #expect(clementine.clientCount == 0)
    }
}
