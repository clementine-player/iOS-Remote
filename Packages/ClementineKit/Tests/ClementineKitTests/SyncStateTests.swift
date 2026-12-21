import Foundation
import Testing
@testable import ClementineKit

/// What the phone tells Clementine it keeps.
struct SyncStateTests {
    static let server = "4f1c2d6e-8a0b-4c8e-9b7a-2e3f5d6c7b8a"
    static let otherServer = "9d8c7b6a-5f4e-4d3c-8b2a-1f0e9d8c7b6a"

    let store: SyncStore

    init() throws {
        store = try SyncStore(url: nil)
    }

    func item(_ itemKey: String, serverID: String = server, sizeBytes: Int64, metadata: Data = Data()) -> SyncedItem {
        SyncedItem(
            serverID: serverID, itemKey: itemKey, version: "v1", path: "\(itemKey).flac", mimeType: "audio/flac",
            sizeBytes: sizeBytes, delivery: .original, artKey: nil, metadata: metadata,
            added: Date(timeIntervalSince1970: 1_700_000_000))
    }

    @Test func reportsRulesInOrderWithTheirSongs() async throws {
        let playlist = try await store.addRule(SyncRule(
            serverID: Self.server, sourceID: "playlist/1", title: "Road trip", kind: .playlist,
            refreshPolicy: .onConnect, limitItems: 50, position: 1,
            lastSynced: Date(timeIntervalSince1970: 1_700_000_000.5)))
        let album = try await store.addRule(SyncRule(
            serverID: Self.server, sourceID: "library/album/Pixies/Doolittle", title: "Doolittle", kind: .album,
            refreshPolicy: .never, position: 0))
        _ = try await store.addRule(SyncRule(
            serverID: Self.otherServer, sourceID: "playlist/9", title: "Elsewhere", kind: .playlist,
            refreshPolicy: .onConnect))
        for key in ["library/1", "library/2", "library/3"] {
            try await store.putItem(item(key, sizeBytes: 100))
        }
        try await store.setRuleItems(ruleID: album, serverID: Self.server, itemKeys: ["library/2", "library/1"])
        try await store.setRuleItems(ruleID: playlist, serverID: Self.server, itemKeys: ["library/3", "library/1"])

        let state = try await store.syncState(serverID: Self.server, freeBytes: 5_000)

        #expect(state.rules.map(\.sourceID) == ["library/album/Pixies/Doolittle", "playlist/1"])
        #expect(state.rules.map(\.itemKeys) == [["library/2", "library/1"], ["library/3", "library/1"]])
        let road = state.rules[1]
        let kept = try #require(try await store.rule(id: playlist))
        #expect(road.ruleID == kept.ruleID)
        #expect(road.revision == 1)
        #expect(road.title == "Road trip")
        #expect(road.kind == .playlist)
        #expect(road.refresh == .onConnect)
        #expect(road.limitItems == 50)
        #expect(road.lastSyncedMsec == 1_700_000_000_500)
        #expect(!state.rules[0].hasLastSyncedMsec)
        #expect(state.storage.usedBytes == 300)
        #expect(state.storage.freeBytes == 5_000)
    }

    @Test func namesOnlySongsOutsideClementinesLibrary() async throws {
        var song = SongMetadata()
        song.title = "Morning show"
        let metadata = try song.serializedData()
        try await store.putItem(item("library/1", sizeBytes: 10, metadata: metadata))
        try await store.putItem(item("url/https%3A%2F%2Fexample.com%2Fshow.mp3", sizeBytes: 20, metadata: metadata))
        try await store.setPinned(serverID: Self.server, itemKey: "library/1", pinned: true)

        let state = try await store.syncState(serverID: Self.server, freeBytes: nil)

        let items = Dictionary(uniqueKeysWithValues: state.items.map { ($0.itemKey, $0) })
        #expect(items["library/1"]?.hold == .pinned)
        #expect(items["library/1"]?.hasSong == false)
        #expect(items["url/https%3A%2F%2Fexample.com%2Fshow.mp3"]?.hold == .rules)
        #expect(items["url/https%3A%2F%2Fexample.com%2Fshow.mp3"]?.song.title == "Morning show")
        #expect(items["library/1"]?.version == "v1")
        #expect(!state.storage.hasFreeBytes)
    }

    @Test func survivesARoundTrip() async throws {
        let rule = try await store.addRule(SyncRule(
            serverID: Self.server, sourceID: "smart/1", title: "Newest", kind: .smartPlaylist,
            refreshPolicy: .afterListening, refreshAfterPercent: 80))
        try await store.putItem(item("library/1", sizeBytes: 10))
        try await store.setRuleItems(ruleID: rule, serverID: Self.server, itemKeys: ["library/1"])
        let state = try await store.syncState(serverID: Self.server, freeBytes: 1)

        let message = RemoteMessage(.reportSyncState) { $0.requestReportSyncState = state }
        let read = try RemoteMessage(serializedBytes: try message.serializedData())

        #expect(read.type == .reportSyncState)
        #expect(read.version == RemoteProtocol.version)
        #expect(read.requestReportSyncState == state)
        #expect(read.requestReportSyncState.rules[0].refresh == .afterListening)
        #expect(read.requestReportSyncState.rules[0].refreshAfterPercent == 80)
    }
}
