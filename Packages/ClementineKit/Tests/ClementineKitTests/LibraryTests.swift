import Foundation
import Testing
@testable import ClementineKit

/// A small library in Clementine's format, in a temporary directory.
struct SampleLibrary {
    let directory: URL
    let file: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        file = directory.appending(path: "sample.db")
        let database = try Database(path: file.path)
        try database.execute("""
            CREATE TABLE songs (title TEXT, album TEXT, artist TEXT, albumartist TEXT, track INTEGER,
                disc INTEGER, year INTEGER, genre TEXT, filename BLOB, unavailable INTEGER DEFAULT 0,
                effective_compilation INTEGER DEFAULT 0);
            """)
        let songs: [(String, String, String, Int, Int, String, String, Int)] = [
            ("Clair de lune", "Suite bergamasque", "Claude Debussy", 3, 1905, "Classical", "file:///m/Debussy/03%20Clair.ogg", 0),
            ("Prélude", "Suite bergamasque", "Claude Debussy", 1, 1905, "Classical", "file:///m/Debussy/01%20Pr%C3%A9lude.ogg", 0),
            ("Menuet", "Suite bergamasque", "Claude Debussy", 2, 1905, "Classical", "file:///m/Debussy/02+Menuet.ogg", 0),
            ("Gymnopédie No. 1", "Gymnopédies", "Erik Satie", 1, 1888, "Classical", "file:///m/Satie/01.ogg", 0),
            ("Gone", "Gymnopédies", "Erik Satie", 2, 1888, "Classical", "file:///m/Satie/02.ogg", 1),
            ("Untitled", "", "", 1, 0, "", "file:///m/unknown.ogg", 0),
        ]
        for song in songs {
            try database.run(
                "INSERT INTO songs (title, album, artist, albumartist, track, disc, year, genre, filename, unavailable) VALUES (?, ?, ?, '', ?, 1, ?, ?, ?, ?)",
                [.text(song.0), .text(song.1), .text(song.2), .integer(Int64(song.3)), .integer(Int64(song.4)),
                 .text(song.5), .text(song.6), .integer(Int64(song.7))])
        }
    }

    /// The library as it is after downloading: optimised, in its place.
    func store() throws -> LibraryStore {
        try LibraryStore.optimize(file)
        try FileManager.default.moveItem(at: file, to: directory.appending(path: "library.db"))
        return LibraryStore(directory: directory)
    }
}

struct LibraryTests {

    /// Clementine sends the columns' names, which mustn't run SQL of their own.
    @Test func takesColumnNamesAsTheyAre() throws {
        let sample = try SampleLibrary()
        let other = sample.directory.appending(path: "other.db")
        let name = "x); ATTACH DATABASE '\(other.path)' AS other; CREATE TABLE other.planted (\"a\"); --"
        try Database(path: sample.file.path)
            .execute("ALTER TABLE songs ADD COLUMN \"\(name.replacingOccurrences(of: "\"", with: "\"\""))\" TEXT")

        try LibraryStore.optimize(sample.file)

        #expect(!FileManager.default.fileExists(atPath: other.path))
        let database = try Database(path: sample.file.path)
        let columns = try database.query("PRAGMA table_info(songs_fts)").compactMap { $0[1] }
        #expect(columns.contains(name))
        #expect(try database.query("SELECT title FROM songs_fts WHERE songs_fts MATCH 'title:menuet'") == [["Menuet"]])
    }

    @Test func refusesTriggers() throws {
        let sample = try SampleLibrary()
        try Database(path: sample.file.path)
            .execute("CREATE TRIGGER planted DELETE ON songs BEGIN UPDATE songs SET title = ''; END")
        #expect(throws: DatabaseError.self) { try LibraryStore.optimize(sample.file) }
    }

    @Test func aDistrustedDatabaseCannotOpenOthers() throws {
        let sample = try SampleLibrary()
        let database = try Database(path: sample.file.path)
        try database.distrust()
        #expect(try database.query("PRAGMA trusted_schema") == [["0"]])
        #expect(throws: DatabaseError.self) {
            try database.execute("ATTACH DATABASE '\(sample.directory.appending(path: "other.db").path)' AS other")
        }
    }

    /// The space on the phone is checked against the size Clementine says.
    @Test func refusesALibraryBiggerThanItSaid() async throws {
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        clementine.respond { message, client in
            guard message.type == .getLibrary else { return }
            for number in 1...3 {
                try? await client.send(RemoteMessage(.libraryChunk) {
                    $0.responseLibraryChunk.chunkNumber = Int32(number)
                    $0.responseLibraryChunk.chunkCount = 1000
                    // Changing its mind doesn't help.
                    $0.responseLibraryChunk.size = number == 1 ? 1500 : 1_000_000
                    $0.responseLibraryChunk.data = Data(repeating: 0, count: 1000)
                })
            }
        }
        let library = LibraryStore(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        await #expect(throws: DownloadFailure.corrupt) {
            try await library.download(from: clementine.endpoint, authCode: 0) { _ in }
        }
    }

    @Test func findsTheAlbumsToKeep() async throws {
        let library = try await SampleLibrary().store()
        let artists = try await library.level(below: nil, grouping: .artistAlbum, sorting: .ascending)
        let debussy = artists.items[1]
        #expect(try await library.albums(of: debussy, grouping: .artistAlbum).map { [$0.albumArtist, $0.album] }
            == [["Claude Debussy", "Suite bergamasque"]])

        let albums = try await library.level(below: nil, grouping: .album, sorting: .ascending)
        let gymnopedies = try #require(albums.items.first { $0.value == "Gymnopédies" })
        #expect(try await library.albums(of: gymnopedies, grouping: .album).map { [$0.albumArtist, $0.album] }
            == [["Erik Satie", "Gymnopédies"]])
    }

    @Test func groupsByArtistThenAlbum() async throws {
        let library = try await SampleLibrary().store()
        let artists = try await library.level(below: nil, grouping: .artistAlbum, sorting: .ascending)
        #expect(artists.kind == .artist)
        #expect(artists.items.map(\.value) == ["", "Claude Debussy", "Erik Satie"])
        // An artist opens to their songs, so those are counted.
        #expect(artists.items.map(\.itemCount) == [1, 3, 1])
        #expect(artists.items.map(\.itemKind) == [.song, .song, .song])

        // An artist opens to their songs, under their albums.
        let debussy = artists.items[1]
        let songs = try await library.level(below: debussy, grouping: .artistAlbum, sorting: .ascending)
        #expect(songs.kind == .song)
        #expect(songs.sections.map(\.item.value) == ["Suite bergamasque"])
        #expect(songs.sections.map(\.item.kind) == [.album])
        #expect(songs.sections.map(\.range) == [0..<3])
        #expect(songs.items.map(\.track) == [1, 2, 3])
        #expect(songs.items.map(\.value) == ["Prélude", "Menuet", "Clair de lune"])
        #expect(songs.items[0].url == "file:///m/Debussy/01%20Pr%C3%A9lude.ogg")
        #expect(songs.items[1].url == "file:///m/Debussy/02+Menuet.ogg")
        #expect(songs.items[0].artist == "Claude Debussy")
        #expect(songs.items[0].itemCount == nil)

        // The album can still be added on its own.
        let urls = try await library.songURLs(
            of: [songs.sections[0].item], grouping: .artistAlbum, sorting: .ascending)
        #expect(urls == songs.items.map(\.url))
    }

    @Test func listsAnArtistsSongsUnderEachAlbum() throws {
        let database = try unsortedLibrary()
        for (sorting, albums, first) in [
            (LibrarySorting.ascending, ["Apple", "apple", "Été", "zebra"], "A first"),
            (.descending, ["zebra", "Été", "apple", "Apple"], "Song"),
        ] {
            let browser = SongBrowser(query: SongQuery(fields: ["artist", "album", "title"], sorting: sorting, table: "songs"))
            let various = try #require(browser.level(below: nil, in: database).items.first { $0.value == "Various" })
            let level = try browser.level(below: various, in: database)
            #expect(level.sections.map(\.item.value) == albums)
            #expect(level.sections.flatMap { Array($0.range) } == Array(level.items.indices))
            for section in level.sections {
                #expect(level.items[section.range].allSatisfy { $0.album == section.item.value })
            }
            let ete = try #require(level.sections.first { $0.item.value == "Été" })
            #expect(level.items[ete.range].first?.value == first)
        }
    }

    @Test func opensAnArtistInAGenreToTheirSongsInIt() async throws {
        let library = try await SampleLibrary().store()
        let genres = try await library.level(below: nil, grouping: .genreArtistAlbum, sorting: .ascending)
        let classical = try #require(genres.items.first { $0.value == "Classical" })
        let artists = try await library.level(below: classical, grouping: .genreArtistAlbum, sorting: .ascending)
        #expect(artists.kind == .artist)
        #expect(artists.sections.isEmpty)
        let songs = try await library.level(below: artists.items[0], grouping: .genreArtistAlbum, sorting: .ascending)
        #expect(songs.sections.map(\.item.value) == ["Suite bergamasque"])
        #expect(songs.items.count == 3)

        // A genre isn't an artist: it still opens to its albums.
        let albums = try await library.level(below: classical, grouping: .genreAlbum, sorting: .ascending)
        #expect(albums.kind == .album)
        #expect(albums.sections.isEmpty)
    }

    @Test func findsTheSongPlaying() async throws {
        let library = try await SampleLibrary().store()
        let debussy = try await library.level(below: nil, grouping: .artist, sorting: .ascending).items[1]
        let songs = try await library.level(below: debussy, grouping: .artist, sorting: .ascending).items
        func matching(_ url: String, _ title: String, isLocal: Bool = true) -> [String] {
            var metadata = SongMetadata()
            metadata.url = url
            metadata.title = title
            metadata.isLocal = isLocal
            return songs.filter { $0.matches(Song(metadata)) }.map(\.value)
        }
        // As Clementine writes them: spaces and accents aren't escaped.
        #expect(matching("file:///m/Debussy/01 Prélude.ogg", "Prélude") == ["Prélude"])
        #expect(matching("file:///m/Debussy/02+Menuet.ogg", "Menuet") == ["Menuet"])
        #expect(matching("file:///m/Debussy/01%20Pr%C3%A9lude.ogg", "Prélude") == ["Prélude"])
        // Another track of the same file, as a cue sheet's are.
        #expect(matching("file:///m/Debussy/02+Menuet.ogg", "Passepied").isEmpty)
        // A stream's title is what's on.
        #expect(matching("file:///m/Debussy/02+Menuet.ogg", "On air", isLocal: false) == ["Menuet"])
        #expect(matching("", "Menuet").isEmpty)
        #expect(!debussy.matches(Song(SongMetadata())))
    }

    @Test func dropsUnavailableSongs() async throws {
        let library = try await SampleLibrary().store()
        let satie = try await library.level(below: nil, grouping: .artist, sorting: .ascending).items[2]
        let songs = try await library.level(below: satie, grouping: .artist, sorting: .ascending)
        #expect(songs.items.map(\.value) == ["Gymnopédie No. 1"])
    }

    @Test func sortsDescending() async throws {
        let library = try await SampleLibrary().store()
        let albums = try await library.level(below: nil, grouping: .album, sorting: .descending)
        #expect(albums.items.map(\.value) == ["Suite bergamasque", "Gymnopédies", ""])
    }

    /// Names whose case and accents differ, and an album's songs whose names aren't in track order.
    private func unsortedLibrary() throws -> Database {
        let database = try Database(path: nil)
        try database.execute("CREATE TABLE songs (artist TEXT, album TEXT, title TEXT, filename TEXT, disc INTEGER, track INTEGER)")
        let songs: [(String, String, String, Int64)] = [
            ("ZZ Top", "Eliminator", "Song", 1), ("abba", "arrival", "Song", 1),
            ("Érik Satie", "Gymnopédies", "Song", 1), ("Blondie", "Parallel Lines", "Song", 1),
            // Names differing only in case, the lower-case one first, so their order doesn't come
            // from the rows'.
            ("Various", "zebra", "Song", 1), ("Various", "apple", "Song", 1), ("Various", "Apple", "Song", 1),
            ("Various", "Été", "Song", 3), ("Various", "Été", "b second", 2), ("Various", "Été", "A first", 1),
        ]
        for song in songs {
            try database.run("INSERT INTO songs VALUES (?, ?, ?, 'file:///song', 1, ?)",
                             [.text(song.0), .text(song.1), .text(song.2), .integer(song.3)])
        }
        return database
    }

    @Test func sortsIgnoringCaseAndAccents() throws {
        let database = try unsortedLibrary()
        let query = SongQuery(fields: ["artist", "album", "title"], sorting: .ascending, table: "songs")
        #expect(try query.items(in: database, level: 0, selection: []).map(\.value)
            == ["abba", "Blondie", "Érik Satie", "Various", "ZZ Top"])
        // Names differing only in case in a fixed order, the same as on Android.
        #expect(try query.items(in: database, level: 1, selection: ["Various"]).map(\.value)
            == ["Apple", "apple", "Été", "zebra"])
        // An album's songs stay in track order.
        #expect(try query.items(in: database, level: 2, selection: ["Various", "Été"]).map(\.value)
            == ["A first", "b second", "Song"])

        let descending = SongQuery(fields: ["artist", "album", "title"], sorting: .descending, table: "songs")
        #expect(try descending.items(in: database, level: 0, selection: []).map(\.value)
            == ["ZZ Top", "Various", "Érik Satie", "Blondie", "abba"])
        #expect(try descending.items(in: database, level: 1, selection: ["Various"]).map(\.value)
            == ["zebra", "Été", "apple", "Apple"])
    }

    @Test(arguments: [
        ("The Beatles", "beatles, the"), ("A Tribe Called Quest", "tribe called quest, a"),
        ("An Album", "album, an"), ("(The) Verve", "verve, the"), ("The The", "the, the"),
        // Only whole words are articles.
        ("Thelonious Monk", "thelonious monk"), ("A", "a"), ("a-ha", "aha"), ("Anthrax", "anthrax"),
        ("...And Justice for All", "and justice for all"), ("AC/DC", "acdc"), ("!!!", ""),
        // Without the spaces punctuation leaves.
        ("? and the Mysterians", "and the mysterians"), ("! The Band", "band, the"), ("The - Beatles", "beatles, the"),
        ("The !", "the"), ("( Unknown )", "unknown"),
        ("Érik Satie", "érik satie"), ("Кино", "кино"), ("", " unknown"), (BrowseItem.variousArtists, " various"),
    ])
    func sortsNamesByWhatClementineDoes(_ name: String, _ key: String) {
        #expect(SortName.key(for: name) == key)
    }

    @Test func listsNamesInClementinesOrder() throws {
        let database = try Database(path: nil)
        try database.execute("CREATE TABLE songs (artist TEXT, album TEXT, title TEXT, filename TEXT, disc INTEGER, track INTEGER)")
        for name in ["The Zombies", "Thelonious Monk", "The Beatles", "Beck", "\"Weird Al\" Yankovic", "10cc",
                     "A Tribe Called Quest", "Air", BrowseItem.variousArtists, "", "!!!", "? and the Mysterians", "Beach House"] {
            try database.run("INSERT INTO songs VALUES (?, ?, 'Song', 'file:///song', 1, 1)", [.text(name), .text(name)])
            try database.run("INSERT INTO songs VALUES ('Albums', ?, 'Song', 'file:///song', 1, 1)", [.text(name)])
        }
        let names = ["10cc", "Air", "? and the Mysterians", "Beach House", "The Beatles", "Beck", "Thelonious Monk", "A Tribe Called Quest",
                     "\"Weird Al\" Yankovic", "The Zombies"]
        for (sorting, artists) in [
            (LibrarySorting.ascending, ["!!!", "", BrowseItem.variousArtists] + names),
            (.descending, [BrowseItem.variousArtists] + names.reversed() + ["", "!!!"]),
        ] {
            let query = SongQuery(fields: ["artist", "album", "title"], sorting: sorting, table: "songs")
            #expect(try query.items(in: database, level: 0, selection: []).map(\.value).filter { $0 != "Albums" } == artists)
            // Their songs are in the order of the albums too.
            #expect(try query.items(in: database, level: 2, selection: ["Albums"]).map(\.album)
                .filter { $0 != BrowseItem.variousArtists } == artists.filter { $0 != BrowseItem.variousArtists })
        }
    }

    @Test func listsSongsByDiscThenTrackThenURL() throws {
        let database = try Database(path: nil)
        try database.execute("""
            CREATE TABLE songs (artist TEXT, album TEXT, title TEXT, filename TEXT, disc INTEGER, track INTEGER);
            INSERT INTO songs VALUES ('A', 'B', 'first', 'file:///3', 1, 1), ('A', 'B', 'b', 'file:///2', -1, -1),
                ('A', 'B', 'a', 'file:///1', 0, 0), ('A', 'B', 'c', 'file:///4', NULL, NULL),
                ('A', 'B', 'disc 2', 'file:///0', 2, 1), ('A', 'B', 'second', 'file:///0', 1, 2);
            """)
        let songs = ["a", "b", "c", "first", "second", "disc 2"]
        for (sorting, expected) in [(LibrarySorting.ascending, songs), (.descending, songs.reversed())] {
            let query = SongQuery(fields: ["artist", "album", "title"], sorting: sorting, table: "songs")
            #expect(try query.items(in: database, level: 2, selection: ["A", "B"]).map(\.value) == expected)
        }
    }

    /// Songs by album artist, and on compilations, as Clementine has them.
    private func compilationsLibrary() throws -> Database {
        let database = try Database(path: nil)
        try database.execute("""
            CREATE TABLE songs (artist TEXT, albumartist TEXT, album TEXT, title TEXT, filename TEXT,
                disc INTEGER, track INTEGER, effective_compilation INTEGER, year INTEGER DEFAULT 1982,
                genre TEXT DEFAULT 'Rock')
            """)
        let songs: [(String, String, String, String, Int64, Int64)] = [
            ("Blur", "", "Parklife", "Girls & Boys", 1, 0),
            ("David Bowie", "Queen", "Hot Space", "Under Pressure", 11, 0),
            ("Queen", "Queen", "Hot Space", "Staying Power", 1, 0),
            // A compilation, with an album artist, that Clementine finds is one.
            ("Blur", "Various", "Now 30", "Country House", 1, 1),
            // Songs whose tags Clementine took from their file names ("01 - Title.mp3"), so each
            // has an artist of its own, and Clementine finds their album is a compilation.
            ("01", "", "Powerage", "Rock n Roll Damnation", 1, 1),
            ("02", "", "Powerage", "Down Payment Blues", 2, 1),
        ]
        for song in songs {
            try database.run("""
                INSERT INTO songs (artist, albumartist, album, title, filename, disc, track, effective_compilation)
                VALUES (?, ?, ?, ?, 'file:///song', 1, ?, ?)
                """, [.text(song.0), .text(song.1), .text(song.2), .text(song.3), .integer(song.4), .integer(song.5)])
        }
        return database
    }

    private func groupedQuery(_ grouping: LibraryGrouping) -> SongQuery {
        SongQuery(fields: grouping.fields, sorting: .ascending, table: "songs", expressions: LibraryStore.groupExpressions)
    }

    @Test func groupsByAlbumArtistWithCompilationsUnderVariousArtistsFirst() throws {
        let database = try compilationsLibrary()
        let query = groupedQuery(.albumArtistAlbum)
        let artists = try query.items(in: database, level: 0, selection: [])
        #expect(artists.map(\.value) == [BrowseItem.variousArtists, "Blur", "Queen"])
        #expect(artists.map(\.isVariousArtists) == [true, false, false])
        #expect(try query.items(in: database, level: 1, selection: [BrowseItem.variousArtists]).map(\.value)
            == ["Now 30", "Powerage"])
        #expect(try query.items(in: database, level: 1, selection: ["Blur"]).map(\.value) == ["Parklife"])
        #expect(try query.items(in: database, level: 2, selection: [BrowseItem.variousArtists, "Powerage"]).map(\.value)
            == ["Rock n Roll Damnation", "Down Payment Blues"])
    }

    @Test func variousArtistsOpensToItsAlbums() throws {
        let database = try compilationsLibrary()
        let browser = SongBrowser(query: groupedQuery(.albumArtistAlbum))
        let artists = try browser.level(below: nil, in: database).items
        let various = try browser.level(below: artists[0], in: database)
        #expect(various.kind == .album)
        #expect(various.items.map(\.value) == ["Now 30", "Powerage"])
        #expect(various.sections.isEmpty)
        let queen = try browser.level(below: artists[2], in: database)
        #expect(queen.items.map(\.artist) == ["Queen", "David Bowie"])
        #expect(queen.sections.map(\.item.value) == ["Hot Space"])
    }

    @Test(arguments: LibraryGrouping.allCases)
    func countsWhatEachItemOpensTo(_ grouping: LibraryGrouping) throws {
        let database = try compilationsLibrary()
        let browser = SongBrowser(query: groupedQuery(grouping))
        var items = try browser.level(below: nil, in: database).items
        while let item = items.popLast() {
            let opened = try browser.level(below: item, in: database)
            #expect(item.itemCount == opened.items.count, "\(item.selection)")
            #expect(item.itemKind == opened.kind, "\(item.selection)")
            items += opened.items.filter { $0.kind != .song }
        }
    }

    @Test func countsWhatVariousArtistsOpensTo() throws {
        let database = try compilationsLibrary()
        for (grouping, kind) in [(LibraryGrouping.albumArtistAlbum, ItemKind.album), (.artistYear, .year)] {
            let artists = try SongBrowser(query: groupedQuery(grouping)).level(below: nil, in: database).items
            #expect(artists[0].isVariousArtists)
            #expect(artists[0].itemKind == kind)
            #expect(artists.dropFirst().allSatisfy { $0.itemKind == .song })
        }
    }

    @Test func countsSongsWithTheSameTitle() throws {
        let query = SongQuery(fields: ["artist", "album", "title"], sorting: .ascending, table: "songs")
        let artists = try query.items(in: unsortedLibrary(), level: 0, selection: [])
        // Four of them are called "Song".
        #expect(artists.first { $0.value == "Various" }?.itemCount == 6)
    }

    @Test func groupsByArtistWithCompilationsUnderVariousArtists() throws {
        let database = try compilationsLibrary()
        let query = groupedQuery(.artistAlbum)
        #expect(try query.items(in: database, level: 0, selection: []).map(\.value)
            == [BrowseItem.variousArtists, "Blur", "David Bowie", "Queen"])
        #expect(try query.items(in: database, level: 1, selection: ["Blur"]).map(\.value) == ["Parklife"])
    }

    @Test func groupsAsClementineDoesUnlessToldOtherwise() {
        #expect(LibraryGrouping.standard == .albumArtistAlbum)
    }

    @Test func groupsByYear() async throws {
        let library = try await SampleLibrary().store()
        let debussy = try await library.level(below: nil, grouping: .artistYear, sorting: .ascending).items[1]
        let years = try await library.level(below: debussy, grouping: .artistYear, sorting: .ascending)
        #expect(years.kind == .song)
        #expect(years.sections.map(\.item.value) == ["1905"])
        #expect(years.sections.map(\.item.kind) == [.year])
        #expect(years.items.first?.album == "Suite bergamasque")
    }

    @Test func searchesAsTheGlobalSearchDoes() async throws {
        let library = try await SampleLibrary().store()
        let clair = try await library.search("clai")
        #expect(clair.songs.map(\.value) == ["Clair de lune"])
        #expect(clair.top == clair.songs.first)
        #expect(clair.artists.isEmpty && clair.albums.isEmpty)

        // Every word is a prefix, not only the last.
        let spread = try await library.search("debu clai")
        #expect(spread.songs.map(\.value) == ["Clair de lune"])

        // Quotes and other punctuation aren't operators.
        let quoted = try await library.search("gymno\" (OR")
        #expect(quoted.isEmpty)
        let gymno = try await library.search("gymno\"")
        #expect(gymno.songs.map(\.value) == ["Gymnopédie No. 1"])
        #expect(gymno.albums.map(\.value) == ["Gymnopédies"])
        #expect(try await library.search("\"").isEmpty)
    }

    @Test func searchesOneField() async throws {
        let library = try await SampleLibrary().store()
        #expect(try await library.search("artist:satie").artists.map(\.value) == ["Erik Satie"])
        #expect(try await library.search("title:satie").isEmpty)
    }

    @Test func searchedArtistsOpenToTheirSongsUnderAlbums() async throws {
        let library = try await SampleLibrary().store()
        let found = try await library.search("debussy")
        #expect(found.artists.map(\.value) == ["Claude Debussy"])
        #expect(found.albums.map(\.value) == ["Suite bergamasque"])
        #expect(found.songs.isEmpty)
        #expect(found.top?.kind == .artist)

        let artist = try #require(found.artists.first)
        let songs = try await library.searchLevel(below: artist, sorting: .ascending)
        #expect(songs.sections.map(\.item.selection) == found.albums.map(\.selection))
        #expect(songs.items.map(\.value) == ["Prélude", "Menuet", "Clair de lune"])
        let urls = try await library.searchSongURLs(of: [artist], sorting: .ascending)
        #expect(urls.first == "file:///m/Debussy/01%20Pr%C3%A9lude.ogg")
        #expect(urls.count == 3)
    }

    @Test func findsTheSongsOfGroups() async throws {
        let library = try await SampleLibrary().store()
        let artists = try await library.level(below: nil, grouping: .artistAlbum, sorting: .ascending)
        let urls = try await library.songURLs(of: [artists.items[1], artists.items[2]], grouping: .artistAlbum, sorting: .ascending)
        #expect(urls.count == 4)
        #expect(urls.first == "file:///m/Debussy/01%20Pr%C3%A9lude.ogg")
    }

    @Test func forgetsAnotherClementinesLibrary() async throws {
        let library = try await SampleLibrary().store()
        let settings = Settings(suiteName: UUID().uuidString)
        #expect(await library.prepare(for: "10.0.0.1", settings: settings) == false)
        #expect(await library.exists == false)
    }

    @Test func downloadsTheLibraryFromClementine() async throws {
        let sample = try SampleLibrary()
        let data = try Data(contentsOf: sample.file)
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        clementine.respond { message, client in
            guard message.type == .getLibrary else { return }
            let chunkSize = 1000
            let count = (data.count + chunkSize - 1) / chunkSize
            for number in 1...count {
                let part = data[(number - 1) * chunkSize..<min(number * chunkSize, data.count)]
                try? await client.send(RemoteMessage(.libraryChunk) {
                    $0.responseLibraryChunk.chunkNumber = Int32(number)
                    $0.responseLibraryChunk.chunkCount = Int32(count)
                    $0.responseLibraryChunk.size = Int32(data.count)
                    $0.responseLibraryChunk.data = Data(part)
                })
            }
        }

        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let library = LibraryStore(directory: directory)
        let updates = ProgressLog()
        try await library.download(from: clementine.endpoint, authCode: 0) { updates.append($0) }

        let connect = try #require(clementine.received.first)
        #expect(connect.requestConnect.downloader)
        #expect(updates.values.last == .optimizing)
        #expect(updates.values.contains(.downloading(bytes: Int64(data.count), total: Int64(data.count))))
        let artists = try await library.level(below: nil, grouping: .artist, sorting: .ascending)
        #expect(artists.items.count == 3)
    }

    @Test func forbiddenDownloads() async throws {
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        clementine.respond { message, client in
            guard message.type == .getLibrary else { return }
            try? await client.send(RemoteMessage(.disconnect) { $0.responseDisconnect.reasonDisconnect = .downloadForbidden })
        }
        let library = LibraryStore(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        await #expect(throws: DownloadFailure.forbidden) {
            try await library.download(from: clementine.endpoint, authCode: 0) { _ in }
        }
    }

    @Test func keepsEncodedSpecialCharactersInSongURLsAndHandlesBoundsAndDescendingOrder() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let dbURL = directory.appending(path: "library.db")
        let database = try Database(path: dbURL.path)
        try database.execute("""
            CREATE TABLE songs (title TEXT, album TEXT, artist TEXT, albumartist TEXT, track INTEGER,
                disc INTEGER, year INTEGER, genre TEXT, filename BLOB, unavailable INTEGER DEFAULT 0,
                effective_compilation INTEGER DEFAULT 0);
            """)
        let encodedURL = "file:///m/100%25%20%231%3Fquery.ogg"
        try database.run(
            "INSERT INTO songs (title, album, artist, albumartist, track, disc, year, genre, filename) VALUES (?, ?, ?, '', ?, ?, 2020, 'Pop', ?)",
            [.text("First"), .text("Alpha"), .text("Artist"), .integer(1), .integer(1), .text(encodedURL)])
        try database.run(
            "INSERT INTO songs (title, album, artist, albumartist, track, disc, year, genre, filename) VALUES (?, ?, ?, '', ?, ?, 2020, 'Pop', ?)",
            [.text("Second"), .text("Beta"), .text("Artist"), .integer(2), .integer(1), .text("file:///m/2.ogg")])
        try LibraryStore.optimize(dbURL)

        let library = LibraryStore(directory: directory)
        let artist = try #require(try await library.level(below: nil, grouping: .artist, sorting: .ascending).items.first)
        let descendingSongs = try await library.level(below: artist, grouping: .artist, sorting: .descending)
        #expect(descendingSongs.items.map(\.value) == ["Second", "First"])
        #expect(descendingSongs.items.last?.url == encodedURL)

        // Drilling past the song level returns an empty level safely instead of crashing.
        let pastLeaf = try await library.level(below: descendingSongs.items[0], grouping: .artist, sorting: .ascending)
        #expect(pastLeaf.items.isEmpty)
    }

    @Test func timesOutAStalledLibraryDownload() async throws {
        let clementine = try await FakeClementine()
        defer { clementine.stop() }
        // Accept CONNECT + GET_LIBRARY and then stall forever.
        clementine.respond { _, _ in }

        let library = LibraryStore(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        await #expect(throws: DownloadFailure.connection) {
            try await library.download(from: clementine.endpoint, authCode: 0, receiveTimeout: .milliseconds(150)) { _ in }
        }
    }
}

final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [LibraryStore.Progress] = []

    func append(_ value: LibraryStore.Progress) {
        lock.withLock { log.append(value) }
    }

    var values: [LibraryStore.Progress] {
        lock.withLock { log }
    }
}
