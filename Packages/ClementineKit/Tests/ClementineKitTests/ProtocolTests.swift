import Foundation
import Testing
@testable import ClementineKit

struct FramingTests {

    @Test func framesWithABigEndianLength() throws {
        let message = RemoteMessage(.play)
        let data = try Framing.encode(message)
        let body = try message.serializedData()
        #expect(data.prefix(4) == Data([0, 0, 0, UInt8(body.count)]))
        #expect(data.dropFirst(4) == body)
    }

    @Test func decodesWhatItEncodes() throws {
        let message = Messages.changeSong(index: 3, playlistID: 9)
        let data = try Framing.encode(message)
        let length = try Framing.length(ofHeader: data.prefix(4))
        let decoded = try Framing.decode(data.dropFirst(4).prefix(length))
        #expect(decoded == message)
        #expect(decoded.version == RemoteProtocol.version)
    }

    @Test func putsASmartPlaylistOnThePlaylist() throws {
        let message = Messages.addSmartPlaylist("smart/library/0b6e", action: .replace)
        let body = try message.serializedData()
        // REQUEST_SMART_PLAYLIST_ADD, with the request in field 80.
        #expect(message.type == .requestSmartPlaylistAdd)
        #expect(message.type.rawValue == 401)
        #expect(body.firstRange(of: Data([0x82, 0x05])) != nil)
        let decoded = try Framing.decode(body)
        #expect(decoded == message)
        #expect(decoded.requestSmartPlaylistAdd.smartPlaylistID == "smart/library/0b6e")
        #expect(decoded.requestSmartPlaylistAdd.action == .replace)

        var answer = RemoteMessage(.smartPlaylistAddResult)
        answer.responseSmartPlaylistAdd.smartPlaylistID = "smart/library/0b6e"
        answer.responseSmartPlaylistAdd.result = .gone
        let answered = try Framing.decode(try answer.serializedData())
        #expect(answered.type.rawValue == 411)
        #expect(answered.responseSmartPlaylistAdd.smartPlaylistID == "smart/library/0b6e")
        #expect(answered.responseSmartPlaylistAdd.result == .gone)
    }

    @Test func refusesNegativeAndHugeLengths() {
        #expect(throws: ProtocolError.invalidLength) {
            try Framing.length(ofHeader: Data([0xff, 0xff, 0xff, 0xff]))
        }
        #expect(throws: ProtocolError.invalidLength) {
            try Framing.length(ofHeader: Data([0x04, 0, 0, 0]))
        }
    }

    @Test func refusesAClementineOlderThan13() throws {
        var old = RemoteMessage(.info)
        old.version = RemoteProtocol.oldestServerVersion - 1
        #expect(throws: ProtocolError.oldProtocol) {
            try Framing.decode(try old.serializedData())
        }
        var unversioned = RemoteMessage(.info)
        unversioned.clearVersion()
        #expect(throws: ProtocolError.oldProtocol) {
            try Framing.decode(try unversioned.serializedData())
        }
    }

    /// Clementine 1.3 and 1.4 send 21, and newer ones more. The app's own version goes up when it
    /// takes a newer Clementine's protocol, and that mustn't turn released ones away.
    @Test(arguments: [Int32(21), 23, 24, 1000])
    func acceptsEveryClementineSince13(version: Int32) throws {
        #expect(RemoteProtocol.oldestServerVersion == 21)
        var message = RemoteMessage(.info)
        message.version = version
        #expect(try Framing.decode(try message.serializedData()).version == version)
    }

    @Test func refusesGarbage() {
        #expect(throws: ProtocolError.invalidData) {
            try Framing.decode(Data([0xff, 0xff, 0xff]))
        }
    }
}

struct MessagesTests {

    @Test func connect() {
        let message = Messages.connect(authCode: 12345, sendPlaylistSongs: true, downloader: false)
        #expect(message.type == .connect)
        #expect(message.requestConnect.authCode == 12345)
        #expect(message.requestConnect.sendPlaylistSongs)
        #expect(message.requestConnect.hasDownloader)
        #expect(!message.requestConnect.downloader)
    }

    @Test func modes() {
        #expect(Messages.shuffle(.insideAlbum).shuffle.shuffleMode == .shuffleInsideAlbum)
        #expect(Messages.repeat(.track).repeat.repeatMode == .repeatTrack)
    }

    @Test func download() {
        let message = Messages.downloadSongs(.urls, urls: ["a", "b"])
        #expect(message.requestDownloadSongs.downloadItem == .urls)
        #expect(message.requestDownloadSongs.playlistID == -1)
        #expect(message.requestDownloadSongs.urls == ["a", "b"])
    }

    @Test func modesCycle() {
        #expect(ShuffleMode.allCases.map(\.next) == [.all, .insideAlbum, .albums, .off])
        #expect(RepeatMode.allCases.map(\.next) == [.track, .album, .playlist, .off])
    }

    @Test func bestLyricsAreTheLongest() {
        let lyrics = [
            Lyrics(provider: "a", title: "A", content: "short"),
            Lyrics(provider: "b", title: "B", content: "much longer"),
            Lyrics(provider: "c", title: "C", content: "mid length"),
        ]
        #expect(Lyrics.best(of: lyrics)?.provider == "b")
        #expect(Lyrics.best(of: []) == nil)
    }
}

struct SongArtTests {
    static func metadata(automatic: String? = nil, manual: String? = nil) -> SongMetadata {
        var metadata = SongMetadata()
        metadata.title = "Clair de lune"
        metadata.art = Data([0x89, 0x50, 0x4E, 0x47])
        if let automatic {
            metadata.artAutomatic = automatic
        }
        if let manual {
            metadata.artManual = manual
        }
        return metadata
    }

    @Test func keepsACover() {
        #expect(Song(Self.metadata(automatic: "/music/cover.jpg", manual: "")).artData != nil)
        #expect(Song(Self.metadata(automatic: "", manual: "/covers/mine.png")).artData != nil)
    }

    @Test func dropsTheNoCoverPicture() {
        // Clementine's "no cover" picture comes with neither an automatic nor a manual cover.
        #expect(Song(Self.metadata(automatic: "", manual: "")).artData == nil)
        #expect(Song(Self.metadata(automatic: "/music/cover.jpg", manual: "(unset)")).artData == nil)
    }

    @Test func trustsClementineThatDoesNotSay() {
        #expect(Song(Self.metadata()).artData != nil)
    }
}

struct RetryAfterAndModesTests {
    @Test func retryAfterFormatsNonZeroAndZeroSafely() {
        let english = Locale(identifier: "en_US")
        #expect(Duration.seconds(3600).waitDescription(locale: english) == "1 hour")
        #expect(Duration.seconds(0).waitDescription(locale: english) == "a while")

        var missing = Pb_Remote_ResponseDisconnect()
        missing.retryAfterSeconds = 0
        #expect(missing.retryAfter == nil)
    }

    @Test func unknownRepeatModesMapToOff() {
        #expect(RepeatMode(.repeatOneByOne) == .off)
        #expect(RepeatMode(.repeatIntro) == .off)
    }
}
