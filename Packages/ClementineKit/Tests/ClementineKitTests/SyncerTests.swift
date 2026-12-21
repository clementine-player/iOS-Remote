import Foundation
import Network
import Synchronization
import Testing
@testable import ClementineKit

/// Syncing with the connected Clementine.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct SyncerTests {
    nonisolated static let server = "4f1c2d6e-8a0b-4c8e-9b7a-2e3f5d6c7b8a"

    /// Clementine that syncs, and lets the phone download songs.
    nonisolated static func syncingInfo(
        serverID: String = server, allowDownloads: Bool = true, features: [Pb_Remote_ServerFeature] = [.sync]
    ) -> RemoteMessage {
        RemoteMessage(.info) {
            $0.responseClementineInfo.version = "1.4.4"
            $0.responseClementineInfo.features = features
            $0.responseClementineInfo.serverID = serverID
            $0.responseClementineInfo.allowDownloads = allowDownloads
        }
    }

    nonisolated static func request(_ sourceID: String) -> Pb_Remote_RequestSyncManifest {
        var request = Pb_Remote_RequestSyncManifest()
        request.sourceID = sourceID
        return request
    }

    nonisolated static func manifest(_ sourceID: String, items: [Pb_Remote_SyncItem] = []) -> RemoteMessage {
        RemoteMessage(.syncManifest) {
            $0.responseSyncManifest.sourceID = sourceID
            $0.responseSyncManifest.state = .ready
            $0.responseSyncManifest.items = items
        }
    }

    /// What was sent to Clementine.
    @MainActor
    final class Sent {
        var messages: [RemoteMessage] = []
    }

    @Test func theSessionSaysWhetherClementineSyncs() async throws {
        let session = RemoteSession()
        session.apply(Self.syncingInfo())
        #expect(session.syncing == Syncing(supported: true, serverID: Self.server, downloadsAllowed: true))
        #expect(session.syncing.available)

        session.apply(Self.syncingInfo(allowDownloads: false))
        #expect(session.syncing.supported)
        #expect(!session.syncing.available)

        // A Clementine without a server id can't keep the phone's songs apart from another's.
        session.apply(Self.syncingInfo(serverID: ""))
        #expect(!session.syncing.supported)

        session.apply(FakeClementine.firstData[0])
        #expect(session.syncing == Syncing())
    }

    @Test func theSessionListsClementinesSmartPlaylists() {
        let session = RemoteSession()
        // Without syncing: playing them only needs Clementine to have them.
        session.apply(RemoteMessage(.info) {
            $0.responseClementineInfo.version = "1.4.4"
            $0.responseClementineInfo.features = [.smartPlaylists]
        })
        #expect(!session.syncing.supported)
        session.apply(RemoteMessage(.smartPlaylists) {
            $0.responseSmartPlaylists.smartPlaylists = [
                .with {
                    $0.id = "smart/library/0b6e"
                    $0.name = "Newest tracks"
                },
                .with {
                    $0.id = "smart/library/7d21"
                    $0.name = "Dynamic random mix"
                },
            ]
        })
        #expect(session.smartPlaylists.map(\.name) == ["Newest tracks", "Dynamic random mix"])

        // Asked for again on each INFO.
        session.apply(Self.syncingInfo())
        #expect(session.smartPlaylists.isEmpty)
    }

    @Test func smartPlaylistsAreKeptAsTheyChange() {
        let rule = SyncSources.smartPlaylistRule(serverID: Self.server, sourceID: "smart/library/0b6e", name: "Newest tracks")
        #expect(rule.sourceID == "smart/library/0b6e")
        #expect(rule.kind == .smartPlaylist)
        #expect(rule.refreshPolicy == .onConnect)
    }

    @Test func waitsForTheManifestOfItsOwnSource() async throws {
        let manifests = SyncManifests()
        let sent = Sent()
        let answer = Task {
            try await manifests.ask(Self.request("playlist/1"), send: { sent.messages.append($0) }, timeout: .seconds(10))
        }
        try await eventually { sent.messages.count == 1 }
        #expect(sent.messages[0].type == .requestSyncManifest)
        #expect(sent.messages[0].requestSyncManifest.sourceID == "playlist/1")

        manifests.handle(Self.manifest("playlist/2"))
        var item = Pb_Remote_SyncItem()
        item.itemKey = "a"
        manifests.handle(Self.manifest("playlist/1", items: [item]))
        let manifest = try await answer.value
        #expect(manifest.sourceID == "playlist/1")
        #expect(manifest.items.map(\.itemKey) == ["a"])
    }

    @Test func givesUpWhenClementineDoesntAnswer() async throws {
        let manifests = SyncManifests()
        await #expect(throws: SyncConnectionError.noAnswer("playlist/1")) {
            try await manifests.ask(Self.request("playlist/1"), send: { _ in }, timeout: .milliseconds(100))
        }
    }

    @Test func manifestFailsImmediatelyWhenDisconnectedBeforeAsk() async throws {
        let sent = Sent()
        let conn = ClementineSyncConnection(
            serverID: Self.server, manifests: SyncManifests(),
            send: { sent.messages.append($0) },
            server: { nil },
            isConnected: { false },
            timeout: .seconds(60))
        defer { conn.invalidate() }

        let started = ContinuousClock.now
        await #expect(throws: SyncConnectionError.notConnected) {
            try await conn.manifest(Self.request("playlist/1"))
        }
        #expect(ContinuousClock.now - started < .seconds(2))
        #expect(sent.messages.isEmpty)
    }

    @Test func fetchesSongsFromClementinesHTTPServer() async throws {
        let http = try await FakeHTTPServer(body: Data("song".utf8))
        defer { http.stop() }
        let connection = ClementineSyncConnection(
            serverID: Self.server, manifests: SyncManifests(), send: { _ in },
            server: { Endpoint(host: "127.0.0.1", port: http.port) })
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }

        try await connection.download("/d/token/1", to: file)
        #expect(try Data(contentsOf: file) == Data("song".utf8))
        #expect(http.paths == ["/d/token/1"])
    }

    @Test func fetchesOnlyFromTheConnectedClementine() {
        let server = Endpoint(host: "192.168.1.20", port: 5500)
        func resolve(_ path: String) -> String? {
            ClementineSyncConnection.resolveOnServer(path, on: server)?.absoluteString
        }

        #expect(resolve("/d/t/1") == "http://192.168.1.20:5500/d/t/1")
        #expect(resolve("http://192.168.1.20:5500/d/t/1") == "http://192.168.1.20:5500/d/t/1")
        #expect(resolve("http://192.168.1.20:8080/d/t/1") == "http://192.168.1.20:8080/d/t/1")
        // Another host or scheme, or a user name, isn't Clementine's computer.
        #expect(resolve("http://192.168.1.21:5500/d/t/1") == nil)
        #expect(resolve("http://clementine.example.org:5500/d/t/1") == nil)
        #expect(resolve("https://192.168.1.20:5500/d/t/1") == nil)
        #expect(resolve("file:///var/mobile/a.mp3") == nil)
        #expect(resolve("http://me@192.168.1.20:5500/d/t/1") == nil)
        // A path that names another host doesn't get past the check either.
        #expect(resolve("//192.168.1.21:5500/d/t/1") == nil)
        #expect(ClementineSyncConnection.resolveOnServer("/d/t/1", on: nil) == nil)
    }

    @Test func refusesAnotherHostsURLWithoutFetchingIt() async throws {
        let http = try await FakeHTTPServer(body: Data("song".utf8))
        defer { http.stop() }
        // Clementine is somewhere else; the manifest points at this other server.
        let connection = ClementineSyncConnection(
            serverID: Self.server, manifests: SyncManifests(), send: { _ in },
            server: { Endpoint(host: "192.0.2.1", port: 5500) })
        defer { connection.invalidate() }
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let url = "http://127.0.0.1:\(http.port)/d/token/1"

        await #expect(throws: SyncConnectionError.notOnServer(url)) {
            try await connection.download(url, to: file)
        }
        #expect(http.paths.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func doesntFollowRedirects() async throws {
        let http = try await FakeHTTPServer(status: 302, body: Data(), headers: "Location: /elsewhere\r\n")
        defer { http.stop() }
        let connection = ClementineSyncConnection(
            serverID: Self.server, manifests: SyncManifests(), send: { _ in },
            server: { Endpoint(host: "127.0.0.1", port: http.port) })
        defer { connection.invalidate() }
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

        await #expect(throws: SyncConnectionError.status(302)) {
            try await connection.download("/d/token/1", to: file)
        }
        #expect(http.paths == ["/d/token/1"])
    }

    @Test func aRefusedSongFails() async throws {
        let http = try await FakeHTTPServer(status: 404, body: Data())
        defer { http.stop() }
        let connection = ClementineSyncConnection(
            serverID: Self.server, manifests: SyncManifests(), send: { _ in },
            server: { Endpoint(host: "127.0.0.1", port: http.port) })
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

        await #expect(throws: SyncConnectionError.status(404)) {
            try await connection.download("/d/token/1", to: file)
        }
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func syncsWhenClementineConnects() async throws {
        let http = try await FakeHTTPServer(body: Data("song".utf8))
        defer { http.stop() }
        var item = Pb_Remote_SyncItem()
        item.itemKey = "a"
        item.version = "1"
        item.url = "http://127.0.0.1:\(http.port)/d/token/1"
        item.mimeType = "audio/flac"
        item.delivery = .original
        item.song.title = "Debaser"
        item.song.artist = "Pixies"
        item.song.album = "Doolittle"
        item.song.track = 1
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        clementine.respond { [item] message, client in
            switch message.type {
            case .connect:
                for reply in FakeClementine.firstData + [SyncerTests.syncingInfo()] {
                    try? await client.send(reply)
                }
            case .requestSyncManifest:
                try? await client.send(SyncerTests.manifest(message.requestSyncManifest.sourceID, items: [item]))
            default:
                break
            }
        }

        let store = try SyncStore(url: nil)
        let rule = try await store.addRule(
            SyncRule(serverID: Self.server, sourceID: "playlist/1", title: "Playlist 1", kind: .playlist, refreshPolicy: .onConnect))
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = RemoteSession()
        let syncer = Syncer(session: session, store: store, folder: folder)
        session.connect(to: clementine.endpoint, authCode: 0)

        try await eventually { syncer.status.results[rule] != nil }
        await syncer.finish()
        #expect(syncer.status.results[rule] == .synced(songs: 1, downloaded: 1, skipped: 0))
        #expect(!syncer.status.running)
        #expect(try Data(contentsOf: folder.appending(path: "Pixies/Doolittle/01 Debaser.flac")) == Data("song".utf8))
        session.disconnect()
    }

    @Test func tellsClementineWhatItKeepsAfterSyncing() async throws {
        let http = try await FakeHTTPServer(body: Data("song".utf8))
        defer { http.stop() }
        var item = Pb_Remote_SyncItem()
        item.itemKey = "library/7"
        item.version = "1"
        item.url = "http://127.0.0.1:\(http.port)/d/token/1"
        item.mimeType = "audio/flac"
        item.sizeBytes = 4
        item.delivery = .original
        item.song.title = "Debaser"
        item.song.artist = "Pixies"
        item.song.album = "Doolittle"
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        clementine.respond { [item] message, client in
            switch message.type {
            case .connect:
                for reply in FakeClementine.firstData + [SyncerTests.syncingInfo(features: [.sync, .syncState])] {
                    try? await client.send(reply)
                }
            case .requestSyncManifest:
                try? await client.send(SyncerTests.manifest(message.requestSyncManifest.sourceID, items: [item]))
            default:
                break
            }
        }

        let store = try SyncStore(url: nil)
        let rule = try await store.addRule(
            SyncRule(serverID: Self.server, sourceID: "playlist/1", title: "Playlist 1", kind: .playlist, refreshPolicy: .onConnect))
        let ruleID = try #require(try await store.rule(id: rule)).ruleID
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = RemoteSession()
        let syncer = Syncer(session: session, store: store, folder: folder)
        session.connect(to: clementine.endpoint, authCode: 0)

        try await eventually { syncer.status.results[rule] != nil }
        await syncer.finish()
        // Once on connecting, and again once the sync is done, with its song.
        func synced(_ message: RemoteMessage) -> Bool {
            message.type == .reportSyncState && !message.requestReportSyncState.items.isEmpty
        }
        try await eventually { clementine.received.contains(where: synced) }
        let report = try #require(clementine.received.first(where: synced)).requestReportSyncState
        #expect(report.rules.map(\.ruleID) == [ruleID])
        #expect(report.rules.map(\.itemKeys) == [["library/7"]])
        #expect(report.rules[0].refresh == .onConnect)
        #expect(report.rules[0].hasLastSyncedMsec)
        #expect(report.items.map(\.itemKey) == ["library/7"])
        #expect(report.items[0].hold == .rules)
        // Clementine has the song in its library, so it needn't be told what it is.
        #expect(!report.items[0].hasSong)
        #expect(report.storage.usedBytes == 4)
        session.disconnect()
    }

    @Test func tellsClementineWhatItKeepsWhenItCantSync() async throws {
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        clementine.respondLikeClementine(extra: [Self.syncingInfo(allowDownloads: false, features: [.sync, .syncState])])
        let store = try SyncStore(url: nil)
        _ = try await store.addRule(
            SyncRule(serverID: Self.server, sourceID: "playlist/1", title: "Playlist 1", kind: .playlist, refreshPolicy: .onConnect))
        let session = RemoteSession()
        let syncer = Syncer(session: session, store: store, folder: FileManager.default.temporaryDirectory)
        session.connect(to: clementine.endpoint, authCode: 0)

        try await eventually { clementine.received.contains { $0.type == .reportSyncState } }
        let report = try #require(clementine.received.first { $0.type == .reportSyncState }).requestReportSyncState
        #expect(report.rules.map(\.sourceID) == ["playlist/1"])
        #expect(!report.rules[0].hasLastSyncedMsec)
        #expect(report.items.isEmpty)
        _ = syncer
        session.disconnect()
    }

    @Test func appliesChangesFromClementineAndAnswersThem() async throws {
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        clementine.respondLikeClementine(
            extra: [Self.syncingInfo(allowDownloads: false, features: [.sync, .syncState, .syncEdits])])
        let store = try SyncStore(url: nil)
        let id = try await store.addRule(
            SyncRule(serverID: Self.server, sourceID: "playlist/1", title: "Playlist 1", kind: .playlist, refreshPolicy: .onConnect))
        let rule = try #require(try await store.rule(id: id))
        let session = RemoteSession()
        let syncer = Syncer(session: session, store: store, folder: FileManager.default.temporaryDirectory)
        session.connect(to: clementine.endpoint, authCode: 0)

        // It says it takes changes.
        try await eventually { clementine.received.contains { $0.type == .reportSyncState } }
        let first = try #require(clementine.received.first { $0.type == .reportSyncState }).requestReportSyncState
        #expect(first.features == [.edits])

        await clementine.broadcast(RemoteMessage(.syncEdits) {
            var edit = Pb_Remote_SyncEdit()
            edit.editID = "edit_1"
            edit.kind = .removeRule
            edit.ruleID = rule.ruleID
            edit.baseRevision = rule.revision
            $0.responseSyncEdits.edits = [edit]
        })

        try await eventually { clementine.received.contains { $0.type == .reportSyncEditsResult } }
        let answer = try #require(clementine.received.first { $0.type == .reportSyncEditsResult })
        #expect(answer.requestReportSyncEditsResult.results.map(\.editID) == ["edit_1"])
        #expect(answer.requestReportSyncEditsResult.results.map(\.outcome) == [.applied])
        #expect(answer.requestReportSyncEditsResult.results.map(\.ruleID) == [rule.ruleID])
        // Then what it keeps now.
        try await eventually {
            clementine.received.filter { $0.type == .reportSyncState }.contains { $0.requestReportSyncState.rules.isEmpty }
        }
        #expect(try await store.rules(serverID: Self.server).isEmpty)
        _ = syncer
        session.disconnect()
    }

    @Test func doesntSayItTakesChangesToAnOlderClementine() async throws {
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        clementine.respondLikeClementine(extra: [Self.syncingInfo(allowDownloads: false, features: [.sync, .syncState])])
        let session = RemoteSession()
        let syncer = Syncer(session: session, store: try SyncStore(url: nil), folder: FileManager.default.temporaryDirectory)
        session.connect(to: clementine.endpoint, authCode: 0)

        try await eventually { clementine.received.contains { $0.type == .reportSyncState } }
        let report = try #require(clementine.received.first { $0.type == .reportSyncState }).requestReportSyncState
        #expect(report.features.isEmpty)
        _ = syncer
        session.disconnect()
    }

    @Test func doesntSyncWhenClementineWontLetThePhoneDownload() async throws {
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        clementine.respondLikeClementine(extra: [Self.syncingInfo(allowDownloads: false)])
        let store = try SyncStore(url: nil)
        _ = try await store.addRule(
            SyncRule(serverID: Self.server, sourceID: "playlist/1", title: "Playlist 1", kind: .playlist, refreshPolicy: .onConnect))
        let session = RemoteSession()
        let syncer = Syncer(session: session, store: store, folder: FileManager.default.temporaryDirectory)
        session.connect(to: clementine.endpoint, authCode: 0)

        try await eventually { session.syncing.supported }
        syncer.syncNow()
        await syncer.finish()
        #expect(syncer.status == Syncer.Status())
        #expect(!clementine.received.contains { $0.type == .requestSyncManifest })
        session.disconnect()
    }

    @Test func disconnectingMidSyncAbortsRemainingRulesImmediatelyWithoutStalling() async throws {
        let firstAsked = AsyncStream<Void>.makeStream()
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        clementine.respond { message, client in
            switch message.type {
            case .connect:
                for reply in FakeClementine.firstData + [SyncerTests.syncingInfo()] {
                    try? await client.send(reply)
                }
            case .requestSyncManifest:
                firstAsked.continuation.yield()
                // Never answer so only statusObserver disconnection can wake the waiter.
            default:
                break
            }
        }

        let store = try SyncStore(url: nil)
        _ = try await store.addRule(
            SyncRule(serverID: Self.server, sourceID: "playlist/1", title: "One", kind: .playlist, refreshPolicy: .onConnect))
        _ = try await store.addRule(
            SyncRule(serverID: Self.server, sourceID: "playlist/2", title: "Two", kind: .playlist, refreshPolicy: .onConnect))
        _ = try await store.addRule(
            SyncRule(serverID: Self.server, sourceID: "playlist/3", title: "Three", kind: .playlist, refreshPolicy: .onConnect))

        let session = RemoteSession()
        let syncer = Syncer(
            session: session, store: store, folder: FileManager.default.temporaryDirectory,
            timeout: .seconds(60))
        session.connect(to: clementine.endpoint, authCode: 0)

        for await _ in firstAsked.stream { break }
        let started = ContinuousClock.now
        session.disconnect()
        await syncer.finish()
        #expect(ContinuousClock.now - started < .seconds(2))
        #expect(!syncer.status.running)
        #expect(!syncer.status.unavailable)
        #expect(clementine.received.filter { $0.type == .requestSyncManifest }.count == 1)
    }
}

extension SyncerTests {
    @Test func doesntSyncOverANetworkDownloadOverDoesntAllow() async throws {
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        clementine.respondLikeClementine(extra: [Self.syncingInfo()])
        let store = try SyncStore(url: nil)
        _ = try await store.addRule(
            SyncRule(serverID: Self.server, sourceID: "playlist/1", title: "Playlist 1", kind: .playlist, refreshPolicy: .onConnect))
        let settings = Settings(suiteName: "SyncerTests-\(UUID().uuidString)")
        settings.store.set(DownloadNetwork.wifiOnly.rawValue, forKey: SettingKey.downloadNetwork)
        var asked: [DownloadNetwork] = []
        let session = RemoteSession()
        let syncer = Syncer(session: session, store: store, folder: FileManager.default.temporaryDirectory, settings: settings)
        syncer.networkAllows = { asked.append($0); return false }
        session.connect(to: clementine.endpoint, authCode: 0)

        try await eventually { syncer.status.networkNotAllowed }
        await syncer.finish()
        #expect(asked.first == .wifiOnly)
        #expect(syncer.status.results.isEmpty)
        #expect(!clementine.received.contains { $0.type == .requestSyncManifest })
        session.disconnect()
    }
}

/// Rules keeping music on the phone.
@MainActor
struct KeepTests {
    @Test func namesSourcesAsClementineDoes() {
        #expect(SyncSources.album(albumArtist: "AC/DC", album: "Back in Black") == "library/album/AC%2FDC/Back%20in%20Black")
        #expect(SyncSources.artist("Sigur Rós") == "library/artist/Sigur%20R%C3%B3s")
        #expect(SyncSources.artist("a-b.c_d~e") == "library/artist/a-b.c_d~e")
        #expect(SyncSources.playlist(3) == "playlist/3")
        let rule = SyncSources.albumRule(serverID: SyncerTests.server, albumArtist: "Pixies", album: "Doolittle")
        #expect(rule.title == "Doolittle")
        #expect(rule.kind == Pb_Remote_SyncSourceKind.album)
        #expect(rule.refreshPolicy == .never)
        let playlist = SyncSources.playlistRule(serverID: SyncerTests.server, id: 7, name: "Satie")
        #expect(playlist.sourceID == "playlist/7")
        #expect(playlist.title == "Satie")
        #expect(playlist.kind == Pb_Remote_SyncSourceKind.playlist)
        #expect(playlist.refreshPolicy == .onConnect)
    }

    @Test func keepsEachSourceOnceAndRemovesItsSongs() async throws {
        let settings = Settings(suiteName: "KeepTests-\(UUID().uuidString)")
        settings.syncServerID = SyncerTests.server
        let store = try SyncStore(url: nil)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let syncer = Syncer(session: RemoteSession(), store: store, folder: folder, settings: settings)

        let album = SyncSources.albumRule(serverID: SyncerTests.server, albumArtist: "Pixies", album: "Doolittle")
        syncer.keep([album, album, SyncSources.artistRule(serverID: SyncerTests.server, artist: "Pixies")])
        try await eventually { syncer.kept.count == 2 }
        #expect(syncer.kept.map(\.rule.sourceID) == ["library/album/Pixies/Doolittle", "library/artist/Pixies"])
        #expect(syncer.kept.map(\.rule.position) == [0, 1])
        syncer.keep([album])
        syncer.refresh()
        try await Task.sleep(for: .milliseconds(100))
        #expect(syncer.kept.count == 2)

        // A song only the album has goes with it.
        let file = folder.appending(path: "Pixies/Doolittle/01 Debaser.flac")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("song".utf8).write(to: file)
        try await store.putItem(SyncedItem(
            serverID: SyncerTests.server, itemKey: "a", version: "1", path: "Pixies/Doolittle/01 Debaser.flac",
            mimeType: "audio/flac", sizeBytes: 4, delivery: .original, artKey: nil, metadata: Data(), added: .now))
        try await store.setRuleItems(ruleID: syncer.kept[0].id, serverID: SyncerTests.server, itemKeys: ["a"])
        syncer.refresh()
        try await eventually { syncer.kept.first?.songs == 1 }
        #expect(syncer.kept[0].bytes == 4)

        syncer.remove(syncer.kept[0].id)
        try await eventually { syncer.kept.count == 1 }
        #expect(syncer.kept[0].rule.sourceID == "library/artist/Pixies")
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try await store.item(serverID: SyncerTests.server, itemKey: "a") == nil)
    }

    @Test func showsNothingWithoutAClementineThatSyncs() async throws {
        let settings = Settings(suiteName: "KeepTests-\(UUID().uuidString)")
        let store = try SyncStore(url: nil)
        _ = try await store.addRule(SyncSources.artistRule(serverID: SyncerTests.server, artist: "Pixies"))
        let syncer = Syncer(session: RemoteSession(), store: store, folder: FileManager.default.temporaryDirectory, settings: settings)
        syncer.refresh()
        try await Task.sleep(for: .milliseconds(100))
        #expect(syncer.kept.isEmpty)

        settings.syncServerID = SyncerTests.server
        syncer.refresh()
        try await eventually { syncer.kept.count == 1 }
    }
}

/// Answers every HTTP request with [status] and [body], on a local port.
final class FakeHTTPServer: Sendable {
    private let listener: NWListener
    private let requested = Mutex([String]())

    init(status: Int = 200, body: Data, headers: String = "") async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        let ready = AsyncStream<Void>.makeStream()
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.continuation.yield() }
        }
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                // "GET /path HTTP/1.1": the path.
                let line = String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ")
                self?.requested.withLock { $0.append(line.count > 1 ? String(line[1]) : "") }
                var response = Data(
                    "HTTP/1.1 \(status) Status\r\n\(headers)Content-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
                response.append(body)
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .global())
        for await _ in ready.stream { break }
    }

    var port: UInt16 { listener.port!.rawValue }

    /// The paths asked for so far.
    var paths: [String] { requested.withLock { $0 } }

    func stop() {
        listener.cancel()
    }
}

@MainActor
struct RangeResumeTests {
    @Test func resumesPartialDownloadWithRangeAndIfRangeAndHandlesETagMismatch() async throws {
        let requests = Mutex([String]())
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let ready = AsyncStream<Void>.makeStream()
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.continuation.yield() }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                let raw = String(decoding: data ?? Data(), as: UTF8.self)
                requests.withLock { $0.append(raw) }
                let lower = raw.lowercased()
                let response: Data
                if lower.contains("range: bytes=5-") && lower.contains("if-range: \"k:v1\"") {
                    let tail = Data("56789".utf8)
                    let head = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 5-9/10\r\nContent-Length: \(tail.count)\r\nETag: \"k:v1\"\r\nConnection: close\r\n\r\n"
                    response = Data(head.utf8) + tail
                } else {
                    let fresh = Data("freshdata!".utf8)
                    let head = "HTTP/1.1 200 OK\r\nContent-Length: \(fresh.count)\r\nETag: \"k:v2\"\r\nConnection: close\r\n\r\n"
                    response = Data(head.utf8) + fresh
                }
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .global())
        for await _ in ready.stream { break }
        defer { listener.cancel() }

        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let partial = dir.appending(path: "song.part")
        try Data("01234".utf8).write(to: partial)
        try Data("\"k:v1\"".utf8).write(to: partial.appendingPathExtension("etag"))

        let conn = ClementineSyncConnection(
            serverID: "s", manifests: SyncManifests(), send: { _ in },
            server: { Endpoint(host: "127.0.0.1", port: listener.port!.rawValue) })
        defer { conn.invalidate() }

        try await conn.download("/d/1", to: partial)
        #expect(try Data(contentsOf: partial) == Data("0123456789".utf8))
        #expect(!FileManager.default.fileExists(atPath: partial.appendingPathExtension("etag").path))

        // If ETag mismatches on a leftover partial, server responds 200 OK and file is replaced cleanly.
        try Data("stale".utf8).write(to: partial)
        try Data("\"k:old\"".utf8).write(to: partial.appendingPathExtension("etag"))
        try await conn.download("/d/2", to: partial)
        #expect(try Data(contentsOf: partial) == Data("freshdata!".utf8))
        #expect(requests.withLock { $0.count } == 2)
    }

    @Test func contentRangeMismatchRecoversOrThrowsSyncErrorWithoutCancellationError() async throws {
        let mode = Mutex(0)
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let ready = AsyncStream<Void>.makeStream()
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.continuation.yield() }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                let raw = String(decoding: data ?? Data(), as: UTF8.self).lowercased()
                let currentMode = mode.withLock { $0 }
                let response: Data
                if currentMode == 0 && raw.contains("range: bytes=5-") {
                    // Bad Content-Range on a 206 resume triggers a fresh retry.
                    let head = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-4/10\r\nContent-Length: 5\r\nConnection: close\r\n\r\n"
                    response = Data(head.utf8) + Data("wrong".utf8)
                } else if currentMode == 1 {
                    // Unexpected 206 even without Range must throw SyncConnectionError, not CancellationError.
                    let head = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-2/10\r\nContent-Length: 3\r\nConnection: close\r\n\r\n"
                    response = Data(head.utf8) + Data("bad".utf8)
                } else {
                    let fresh = Data("freshdata!".utf8)
                    let head = "HTTP/1.1 200 OK\r\nContent-Length: \(fresh.count)\r\nETag: \"k:v3\"\r\nConnection: close\r\n\r\n"
                    response = Data(head.utf8) + fresh
                }
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .global())
        for await _ in ready.stream { break }
        defer { listener.cancel() }

        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let partial = dir.appending(path: "song.part")
        let etag = partial.appendingPathExtension("etag")
        let conn = ClementineSyncConnection(
            serverID: "s", manifests: SyncManifests(), send: { _ in },
            server: { Endpoint(host: "127.0.0.1", port: listener.port!.rawValue) })
        defer { conn.invalidate() }

        try Data("01234".utf8).write(to: partial)
        try Data("\"k:v1\"".utf8).write(to: etag)
        try await conn.download("/d/1", to: partial)
        #expect(try Data(contentsOf: partial) == Data("freshdata!".utf8))

        mode.withLock { $0 = 1 }
        try Data("01234".utf8).write(to: partial)
        try Data("\"k:v1\"".utf8).write(to: etag)
        do {
            try await conn.download("/d/2", to: partial)
            Issue.record("Expected unexpected 206 to fail")
        } catch let error as SyncConnectionError {
            #expect(error == .status(206))
        }
    }

    @Test func rapidDownloadCancellationNeverHangsOrLeaksContinuation() async throws {
        let http = try await FakeHTTPServer(body: Data("audio".utf8))
        defer { http.stop() }

        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let conn = ClementineSyncConnection(
            serverID: "s", manifests: SyncManifests(), send: { _ in },
            server: { Endpoint(host: "127.0.0.1", port: http.port) })
        defer { conn.invalidate() }

        for i in 0..<25 {
            let file = dir.appending(path: "\(i).part")
            let task = Task {
                try await conn.download("/d/\(i)", to: file)
            }
            if i.isMultiple(of: 2) {
                task.cancel()
            } else {
                await Task.yield()
                task.cancel()
            }
            do {
                try await task.value
            } catch is CancellationError {
                // Expected
            } catch let error as URLError where error.code == .cancelled {
                // Expected
            }
        }
    }
}
