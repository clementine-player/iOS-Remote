import Foundation
import Testing
@testable import ClementineKit

struct DownloadTests {

    /// Serves two songs, as Clementine does: the total size, then for each an offer, and if
    /// accepted, its chunks; then "queue empty".
    private func serve(_ clementine: FakeClementine, songs: [(SongMetadata, Data)]) {
        clementine.respond { message, client in
            guard message.type == .downloadSongs else { return }
            try? await client.send(RemoteMessage(.downloadTotalSize) {
                $0.responseDownloadTotalSize.totalSize = Int32(songs.reduce(0) { $0 + $1.1.count })
                $0.responseDownloadTotalSize.fileCount = Int32(songs.count)
            })
            for (number, (song, data)) in songs.enumerated() {
                try? await client.send(RemoteMessage(.songFileChunk) {
                    $0.responseSongFileChunk.chunkNumber = 0
                    $0.responseSongFileChunk.chunkCount = 0
                    $0.responseSongFileChunk.fileNumber = Int32(number + 1)
                    $0.responseSongFileChunk.fileCount = Int32(songs.count)
                    $0.responseSongFileChunk.size = Int32(data.count)
                    $0.responseSongFileChunk.songMetadata = song
                })
                // The app answers each offer before the chunks come.
                try? await clementine.waitUntil { $0.received.filter { $0.type == .songOfferResponse }.count > number }
                guard clementine.received.last(where: { $0.type == .songOfferResponse })?.responseSongOffer.accepted == true else { continue }
                let chunkSize = 4
                let count = (data.count + chunkSize - 1) / chunkSize
                for chunk in 1...count {
                    try? await client.send(RemoteMessage(.songFileChunk) {
                        $0.responseSongFileChunk.chunkNumber = Int32(chunk)
                        $0.responseSongFileChunk.chunkCount = Int32(count)
                        $0.responseSongFileChunk.fileNumber = Int32(number + 1)
                        $0.responseSongFileChunk.fileCount = Int32(songs.count)
                        $0.responseSongFileChunk.size = Int32(data.count)
                        $0.responseSongFileChunk.data = data[(chunk - 1) * chunkSize..<min(chunk * chunkSize, data.count)]
                    })
                }
            }
            try? await client.send(RemoteMessage(.downloadQueueEmpty))
        }
    }

    private func song(_ title: String, artist: String, album: String) -> SongMetadata {
        var song = SongMetadata()
        song.title = title
        song.artist = artist
        song.album = album
        song.filename = "\(title).ogg"
        return song
    }

    @Test func downloadsSongsIntoArtistAndAlbumFolders() async throws {
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        let songs = [
            (song("Clair de lune", artist: "Claude Debussy", album: "Suite bergamasque"), Data("0123456789".utf8)),
            (song("Menuet", artist: "Claude Debussy", album: "Suite: bergamasque?"), Data("abcdef".utf8)),
        ]
        serve(clementine, songs: songs)

        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let downloader = SongDownloader(
            endpoint: clementine.endpoint, authCode: 0, request: Messages.downloadSongs(.itemAlbum),
            playlistName: nil, options: DownloadOptions(directory: directory))
        let status = await downloader.run { _ in }

        #expect(status.state == .finished(nil))
        #expect(status.progress == 1)
        #expect(status.fileCount == 2)
        #expect(status.totalBytes == 16)
        #expect(status.bytes == 16)
        let first = directory.appending(path: "Claude Debussy/Suite bergamasque/Clair de lune.ogg")
        let second = directory.appending(path: "Claude Debussy/Suite bergamasque/Menuet.ogg")
        #expect(try Data(contentsOf: first) == songs[0].1)
        #expect(try Data(contentsOf: second) == songs[1].1)
        #expect(status.songs.map(\.title) == ["Clair de lune", "Menuet"])
        let connect = try #require(clementine.received.first)
        #expect(connect.requestConnect.downloader)
        #expect(clementine.received[1].requestDownloadSongs.downloadItem == .itemAlbum)
    }

    /// Clementine caps totalSize at 2 GiB, and sends the real size of a bigger download in
    /// totalSize64.
    @Test func readsTheSizeOfADownloadOver2GiB() async throws {
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        let size: Int64 = 3_972_844_748
        clementine.respond { message, client in
            guard message.type == .downloadSongs else { return }
            try? await client.send(RemoteMessage(.downloadTotalSize) {
                $0.responseDownloadTotalSize.totalSize = Int32.max
                $0.responseDownloadTotalSize.totalSize64 = size
                $0.responseDownloadTotalSize.fileCount = 1000
            })
            try? await client.send(RemoteMessage(.downloadQueueEmpty))
        }

        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let status = await SongDownloader(
            endpoint: clementine.endpoint, authCode: 0, request: Messages.downloadSongs(.itemAlbum),
            playlistName: nil, options: DownloadOptions(directory: directory)
        ).run { _ in }
        #expect(status.totalBytes == size)
    }

    @Test func skipsSongsItHasUnlessReplacing() async throws {
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        let songs = [(song("Clair de lune", artist: "Claude Debussy", album: "Suite"), Data("new".utf8))]
        serve(clementine, songs: songs)

        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        var options = DownloadOptions(directory: directory)
        options.artistFolder = false
        let existing = directory.appending(path: "Clair de lune.ogg")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: existing)

        let status = await SongDownloader(
            endpoint: clementine.endpoint, authCode: 0, request: Messages.downloadSongs(.currentItem),
            playlistName: nil, options: options
        ).run { _ in }
        #expect(status.state == .finished(nil))
        #expect(try Data(contentsOf: existing) == Data("old".utf8))
        #expect(status.songs.map(\.file) == [existing])
        #expect(clementine.received.last { $0.type == .songOfferResponse }?.responseSongOffer.accepted == false)
    }

    /// Downloads [data] as "Clair de lune.ogg" into a folder holding [saved] under that name,
    /// replacing existing files; returns the file, whether the offer was accepted, and the result.
    private func downloadOver(_ saved: Data, with data: Data) async throws -> (file: URL, accepted: Bool?, status: DownloadStatus) {
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        serve(clementine, songs: [(song("Clair de lune", artist: "Claude Debussy", album: "Suite"), data)])

        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        var options = DownloadOptions(directory: directory)
        options.artistFolder = false
        options.replaceExisting = true
        let file = directory.appending(path: "Clair de lune.ogg")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try saved.write(to: file)

        let status = await SongDownloader(
            endpoint: clementine.endpoint, authCode: 0, request: Messages.downloadSongs(.currentItem),
            playlistName: nil, options: options
        ).run { _ in }
        let accepted = clementine.received.last { $0.type == .songOfferResponse }?.responseSongOffer.accepted
        return (file, accepted, status)
    }

    @Test func replacesSongsThatDiffer() async throws {
        let (file, accepted, status) = try await downloadOver(Data("old".utf8), with: Data("longer".utf8))
        #expect(status.state == .finished(nil))
        #expect(accepted == true)
        #expect(try Data(contentsOf: file) == Data("longer".utf8))
        #expect(status.songs.map(\.file) == [file])
    }

    @Test func keepsSongsOfTheSameSizeWhenReplacing() async throws {
        let (file, accepted, status) = try await downloadOver(Data("old".utf8), with: Data("new".utf8))
        #expect(status.state == .finished(nil))
        #expect(accepted == false)
        #expect(try Data(contentsOf: file) == Data("old".utf8))
        #expect(status.songs.map(\.file) == [file])
    }

    @Test func shouldDownload() {
        #expect(SongDownloader.shouldDownload(savedSize: nil, offeredSize: 10, replaceExisting: false))
        #expect(SongDownloader.shouldDownload(savedSize: nil, offeredSize: 10, replaceExisting: true))
        #expect(!SongDownloader.shouldDownload(savedSize: 9, offeredSize: 10, replaceExisting: false))
        #expect(SongDownloader.shouldDownload(savedSize: 9, offeredSize: 10, replaceExisting: true))
        #expect(!SongDownloader.shouldDownload(savedSize: 10, offeredSize: 10, replaceExisting: true))
    }

    @Test func listsTheSongsSaved() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        for path in [
            "Claude Debussy/Suite bergamasque/10 Passepied.ogg",
            "Claude Debussy/Suite bergamasque/2 Menuet.FLAC",
            "Claude Debussy/Suite bergamasque/cover.jpg",
            "Claude Debussy/.hidden/Prélude.mp3",
            "Arvo Pärt/Für Alina.mp3",
            "Spiegel im Spiegel.m4a",
        ] {
            let file = directory.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: file)
        }

        let songs = DownloadedSong.saved(in: directory)
        #expect(songs.map(\.title) == ["Spiegel im Spiegel", "Für Alina", "2 Menuet", "10 Passepied"])
        #expect(songs.map(\.artist) == ["", "Arvo Pärt", "Claude Debussy", "Claude Debussy"])
        #expect(songs.map(\.album) == ["", "", "Suite bergamasque", "Suite bergamasque"])
        #expect(songs.map(\.file.lastPathComponent) == ["Spiegel im Spiegel.m4a", "Für Alina.mp3", "2 Menuet.FLAC", "10 Passepied.ogg"])
        #expect(try Data(contentsOf: songs[0].file) == Data("x".utf8))
    }

    @Test func groupsSongsByAlbumAndArtist() {
        func song(_ title: String, _ artist: String, _ album: String) -> DownloadedSong {
            DownloadedSong(title: title, artist: artist, album: album, file: URL(filePath: "/\(title).mp3"))
        }
        let songs = [
            song("Gnossienne No. 1", "Erik Satie", "Gnossiennes"),
            song("Gymnopédie No. 1", "Erik Satie", "Gymnopédies"),
            song("Gymnopédie No. 2", "Erik Satie", "Gymnopédies"),
            song("Für Alina", "Arvo Pärt", ""),
            song("Spiegel im Spiegel", "", ""),
        ]
        let albums = DownloadedSong.albums(of: songs)
        #expect(albums.map(\.title) == ["Gnossiennes", "Gymnopédies"])
        #expect(albums[1].songs.map(\.title) == ["Gymnopédie No. 1", "Gymnopédie No. 2"])
        #expect(DownloadedSong.artists(of: songs) == ["Arvo Pärt", "Erik Satie"])
    }

    @Test func leavesOutTheSyncedSongs() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        for path in ["Arvo Pärt/Für Alina.mp3", "Synced/Pixies/Doolittle/01 Debaser.flac"] {
            let file = directory.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: file)
        }
        let songs = DownloadedSong.saved(in: directory, skipping: directory.appending(path: "Synced"))
        #expect(songs.map(\.title) == ["Für Alina"])
    }

    @Test func listsNothingWithoutTheFolder() {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        #expect(DownloadedSong.saved(in: directory).isEmpty)
    }

    @Test func listsWhatItDownloads() async throws {
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        serve(clementine, songs: [(song("Clair de lune", artist: "Claude Debussy", album: "Suite bergamasque"), Data("0123".utf8))])
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let status = await SongDownloader(
            endpoint: clementine.endpoint, authCode: 0, request: Messages.downloadSongs(.currentItem),
            playlistName: nil, options: DownloadOptions(directory: directory)
        ).run { _ in }
        #expect(status.state == .finished(nil))

        let songs = DownloadedSong.saved(in: directory)
        #expect(songs.map(\.title) == ["Clair de lune"])
        #expect(songs.map(\.artist) == ["Claude Debussy"])
        #expect(songs.map(\.album) == ["Suite bergamasque"])
    }

    @Test func playlistFolder() {
        var options = DownloadOptions(directory: URL(filePath: "/d"))
        options.playlistFolder = true
        var song = song("Aria", artist: "Bach", album: "Goldberg Variations")
        song.albumartist = "J. S. Bach"
        let downloader = SongDownloader(
            endpoint: Endpoint(host: "x"), authCode: 0, request: RemoteMessage(.downloadSongs),
            playlistName: "My/Playlist", options: options)
        #expect(downloader.file(for: song).path == "/d/MyPlaylist/J. S. Bach/Goldberg Variations/Aria.ogg")
    }

    @Test func savesNothingOutsideTheFolder() {
        var options = DownloadOptions(directory: URL(filePath: "/d"))
        options.playlistFolder = true
        var song = song("Aria", artist: "..", album: " .. ")
        song.filename = ".."
        let downloader = SongDownloader(
            endpoint: Endpoint(host: "x"), authCode: 0, request: RemoteMessage(.downloadSongs),
            playlistName: "...", options: options)
        #expect(downloader.file(for: song).path == "/d/Aria")
    }

    @Test func forbidden() async throws {
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        clementine.respond { message, client in
            guard message.type == .downloadSongs else { return }
            try? await client.send(RemoteMessage(.disconnect) { $0.responseDisconnect.reasonDisconnect = .downloadForbidden })
        }
        let status = await SongDownloader(
            endpoint: clementine.endpoint, authCode: 0, request: Messages.downloadSongs(.currentItem),
            playlistName: nil, options: DownloadOptions(directory: FileManager.default.temporaryDirectory)
        ).run { _ in }
        #expect(status.state == .finished(.forbidden))
    }

    @Test func wrongAuthCode() async throws {
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        clementine.respond { message, client in
            guard message.type == .connect else { return }
            try? await client.send(RemoteMessage(.disconnect) { $0.responseDisconnect.reasonDisconnect = .wrongAuthCode })
        }
        let status = await SongDownloader(
            endpoint: clementine.endpoint, authCode: 0, request: Messages.downloadSongs(.currentItem),
            playlistName: nil, options: DownloadOptions(directory: FileManager.default.temporaryDirectory)
        ).run { _ in }
        #expect(status.state == .finished(.wrongAuthCode))
    }

    @Test func notOnTheLocalNetwork() async throws {
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        clementine.respond { message, client in
            guard message.type == .connect else { return }
            try? await client.send(RemoteMessage(.disconnect) { $0.responseDisconnect.reasonDisconnect = .notLocalNetwork })
        }
        let status = await SongDownloader(
            endpoint: clementine.endpoint, authCode: 0, request: Messages.downloadSongs(.currentItem),
            playlistName: nil, options: DownloadOptions(directory: FileManager.default.temporaryDirectory)
        ).run { _ in }
        #expect(status.state == .finished(.notLocalNetwork))
    }

    @Test func tooManyWrongAuthCodes() async throws {
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        clementine.respond { message, client in
            guard message.type == .connect else { return }
            try? await client.send(RemoteMessage(.disconnect) {
                $0.responseDisconnect.reasonDisconnect = .tooManyWrongAuthCodes
                $0.responseDisconnect.retryAfterSeconds = 600
            })
        }
        let status = await SongDownloader(
            endpoint: clementine.endpoint, authCode: 0, request: Messages.downloadSongs(.currentItem),
            playlistName: nil, options: DownloadOptions(directory: FileManager.default.temporaryDirectory)
        ).run { _ in }
        #expect(status.state == .finished(.tooManyWrongAuthCodes(retryAfter: .seconds(600))))
    }

    @Test func emptyFilenameAndTitleFallBackToUntitled() {
        var song = SongMetadata()
        song.filename = "..."
        song.title = "/\\:"
        var options = DownloadOptions(directory: URL(filePath: "/d"))
        options.artistFolder = false
        let downloader = SongDownloader(
            endpoint: Endpoint(host: "x"), authCode: 0, request: RemoteMessage(.downloadSongs),
            playlistName: nil, options: options)
        #expect(downloader.file(for: song).path == "/d/Untitled")
        #expect(SongDownloader.clean(" song.mp3") == " song.mp3")
        #expect(SongDownloader.clean(".hidden.mp3") == "hidden.mp3")
        #expect(SongDownloader.clean(" . . ") == " . . ")
        #expect(SongDownloader.clean("..") == "")

        var spacedDotArtist = SongMetadata()
        spacedDotArtist.artist = ". . x"
        spacedDotArtist.album = " . . "
        spacedDotArtist.filename = "track.mp3"
        var folderOptions = DownloadOptions(directory: URL(filePath: "/d"))
        folderOptions.artistFolder = true
        folderOptions.albumFolder = true
        let folderDownloader = SongDownloader(
            endpoint: Endpoint(host: "x"), authCode: 0, request: RemoteMessage(.downloadSongs),
            playlistName: nil, options: folderOptions)
        #expect(folderDownloader.file(for: spacedDotArtist).path == "/d/x/track.mp3")

        var leadingSpaceDotArtist = SongMetadata()
        leadingSpaceDotArtist.artist = " .Foo"
        leadingSpaceDotArtist.album = "Bar"
        leadingSpaceDotArtist.filename = "track.mp3"
        #expect(folderDownloader.file(for: leadingSpaceDotArtist).path == "/d/Foo/Bar/track.mp3")
    }

    @Test func zeroReportedSizeDownloadSucceeds() async throws {
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let payload = Data("zero-size-payload".utf8)
        let item = song("ZeroSize", artist: "Claude Debussy", album: "Suite")
        clementine.respond { message, client in
            guard message.type == .downloadSongs else { return }
            try? await client.send(RemoteMessage(.songFileChunk) {
                $0.responseSongFileChunk.chunkNumber = 1
                $0.responseSongFileChunk.chunkCount = 1
                $0.responseSongFileChunk.fileNumber = 1
                $0.responseSongFileChunk.fileCount = 1
                $0.responseSongFileChunk.size = 0
                $0.responseSongFileChunk.songMetadata = item
                $0.responseSongFileChunk.data = payload
            })
            try? await client.send(RemoteMessage(.downloadQueueEmpty))
        }

        let status = await SongDownloader(
            endpoint: clementine.endpoint, authCode: 0, request: Messages.downloadSongs(.currentItem),
            playlistName: nil, options: DownloadOptions(directory: directory)
        ).run { _ in }
        #expect(status.state == .finished(nil))
        #expect(try Data(contentsOf: directory.appending(path: "Claude Debussy/Suite/ZeroSize.ogg")) == payload)
    }

    @Test func failedDownloadPreservesExistingSongAndDiscardsPartial() async throws {
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        var options = DownloadOptions(directory: directory)
        options.artistFolder = false
        options.replaceExisting = true
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let existing = directory.appending(path: "Clair de lune.ogg")
        try Data("old".utf8).write(to: existing)

        let item = song("Clair de lune", artist: "Claude Debussy", album: "Suite")
        clementine.respond { message, client in
            guard message.type == .downloadSongs else { return }
            try? await client.send(RemoteMessage(.songFileChunk) {
                $0.responseSongFileChunk.chunkNumber = 0
                $0.responseSongFileChunk.fileNumber = 1
                $0.responseSongFileChunk.fileCount = 1
                $0.responseSongFileChunk.size = 10
                $0.responseSongFileChunk.songMetadata = item
            })
            try? await clementine.waitUntil { $0.received.contains { $0.type == .songOfferResponse } }
            try? await client.send(RemoteMessage(.songFileChunk) {
                $0.responseSongFileChunk.chunkNumber = 1
                $0.responseSongFileChunk.chunkCount = 2
                $0.responseSongFileChunk.fileNumber = 1
                $0.responseSongFileChunk.fileCount = 1
                $0.responseSongFileChunk.size = 10
                $0.responseSongFileChunk.data = Data("12345".utf8)
            })
            // Queue ends prematurely while 5/10 bytes written.
            try? await client.send(RemoteMessage(.downloadQueueEmpty))
        }

        let status = await SongDownloader(
            endpoint: clementine.endpoint, authCode: 0, request: Messages.downloadSongs(.currentItem),
            playlistName: nil, options: options
        ).run { _ in }
        #expect(status.state == .finished(.connection))
        #expect(try Data(contentsOf: existing) == Data("old".utf8))
        let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(entries == ["Clair de lune.ogg"])
    }

    @Test func updatesMetadataFromFirstChunkWhenOfferSkipped() async throws {
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let item = song("Menuet", artist: "Claude Debussy", album: "Suite")
        let payload = Data("012345".utf8)
        clementine.respond { message, client in
            guard message.type == .downloadSongs else { return }
            try? await client.send(RemoteMessage(.songFileChunk) {
                $0.responseSongFileChunk.chunkNumber = 1
                $0.responseSongFileChunk.chunkCount = 1
                $0.responseSongFileChunk.fileNumber = 1
                $0.responseSongFileChunk.fileCount = 1
                $0.responseSongFileChunk.size = Int32(payload.count)
                $0.responseSongFileChunk.songMetadata = item
                $0.responseSongFileChunk.data = payload
            })
            try? await client.send(RemoteMessage(.downloadQueueEmpty))
        }

        let status = await SongDownloader(
            endpoint: clementine.endpoint, authCode: 0, request: Messages.downloadSongs(.currentItem),
            playlistName: nil, options: DownloadOptions(directory: directory)
        ).run { _ in }
        #expect(status.state == .finished(nil))
        #expect(status.songs.map(\.title) == ["Menuet"])
        #expect(try Data(contentsOf: directory.appending(path: "Claude Debussy/Suite/Menuet.ogg")) == payload)
    }
}
