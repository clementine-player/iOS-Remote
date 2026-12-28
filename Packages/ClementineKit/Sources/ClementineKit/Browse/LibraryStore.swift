import Foundation
import OSLog

/// Why downloading the library or songs failed.
public enum DownloadFailure: Error, Sendable, Equatable {
    /// Download over, in Settings, doesn't allow the network the phone is on.
    case networkNotAllowed
    /// Couldn't connect, or the connection dropped.
    case connection
    /// Clementine doesn't allow downloads.
    case forbidden
    /// Clementine didn't accept the auth code.
    case wrongAuthCode
    /// Clementine only accepts connections from its local network, and this phone isn't on it.
    case notLocalNetwork
    /// Too many wrong auth codes have come from this phone, so Clementine won't check one for
    /// this long, if it said.
    case tooManyWrongAuthCodes(retryAfter: Duration?)
    /// Not enough space on the phone.
    case insufficientSpace
    /// Couldn't write the file.
    case cantSave
    /// The library that arrived isn't a usable database.
    case corrupt
    case cancelled

    private static let log = Logger(subsystem: "org.clementine-player.remote", category: "Downloads")

    /// Why Clementine closed the connection, as a failure.
    init(_ disconnect: Pb_Remote_ResponseDisconnect) {
        let reason = disconnect.hasReasonDisconnect ? disconnect.reasonDisconnect : nil
        Self.log.error("Clementine closed the download: \(reason.map { String(describing: $0) } ?? "no reason", privacy: .public)")
        switch reason {
        case .downloadForbidden: self = .forbidden
        case .wrongAuthCode, .notAuthenticated: self = .wrongAuthCode
        case .notLocalNetwork: self = .notLocalNetwork
        case .tooManyWrongAuthCodes: self = .tooManyWrongAuthCodes(retryAfter: disconnect.retryAfter)
        case .serverShutdown, .pairingRefused, .deviceForgotten, nil: self = .connection
        }
    }
}

/// Clementine's library, copied to the phone: an SQLite database Clementine sends as it is, then
/// indexed for searching.
public actor LibraryStore {
    public enum Progress: Sendable, Equatable {
        /// Bytes received of the total, when known.
        case downloading(bytes: Int64, total: Int64)
        /// Downloaded; indexing it.
        case optimizing
    }

    public let fileURL: URL
    private var database: Database?

    /// A library kept in [directory].
    public init(directory: URL) {
        fileURL = directory.appending(path: "library.db")
    }

    public var exists: Bool {
        FileManager.default.fileExists(atPath: fileURL.path)
    }

    /// Keeps the library only if it came from [host], and returns whether there is one. A library
    /// from another Clementine is no use: its songs' URLs are on another computer.
    public func prepare(for host: String, settings: Settings) -> Bool {
        if settings.libraryHost != host {
            settings.libraryHost = host
            delete()
        }
        return exists
    }

    public func delete() {
        database = nil
        columns = nil
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// The level below [opened] (the top level for nil), grouped by [grouping].
    public func level(below opened: BrowseItem?, grouping: LibraryGrouping, sorting: LibrarySorting) throws -> BrowseLevel {
        try browser(grouping, sorting).level(below: opened, in: open())
    }

    /// The URLs of the songs [items] are or group.
    public func songURLs(of items: [BrowseItem], grouping: LibraryGrouping, sorting: LibrarySorting) throws -> [String] {
        try browser(grouping, sorting).songs(items, in: open()).map(\.url).filter { !$0.isEmpty }
    }

    private func browser(_ grouping: LibraryGrouping, _ sorting: LibrarySorting) -> SongBrowser {
        SongBrowser(query: SongQuery(
            fields: grouping.fields, sorting: sorting, table: "songs", expressions: Self.groupExpressions))
    }

    /// As Clementine groups its library: songs it finds are on compilations (a various artists
    /// album) are under [BrowseItem.variousArtists], not their artist, and an album artist is the
    /// artist where a song has none.
    static let groupExpressions = [
        "artist": "CASE WHEN effective_compilation = 1 THEN char(1) ELSE artist END",
        "albumartist": "CASE WHEN effective_compilation = 1 THEN char(1) WHEN albumartist <> '' THEN albumartist ELSE artist END",
    ]

    /// All distinct non-empty artist names shown by the library's Artists list for [grouping]
    /// (effective album artist by default, or track artist for artist-based groupings), excluding
    /// compilations' synthetic Various artists group, in the order it lists them.
    public func allArtists(grouping: LibraryGrouping = .standard) throws -> [String] {
        let expression = grouping.fields.contains("artist") ? "artist" : Self.groupArtist
        return try open().query("""
            SELECT DISTINCT \(expression) AS name
            FROM songs
            WHERE effective_compilation = 0 AND name <> ''
            ORDER BY sort_name(name) COLLATE LOCALIZED ASC, name ASC
            """).compactMap { $0.first ?? nil }
    }

    /// The albums of the songs [item] groups, by album artist (the artist where there's none), as
    /// Clementine files them for syncing: one album here can be several there.
    public func albums(of item: BrowseItem, grouping: LibraryGrouping) throws -> [(albumArtist: String, album: String)] {
        let fields = grouping.fields.prefix(item.level + 1)
        guard fields.count == item.selection.count else { return [] }
        let conditions = fields.map { " AND \(Self.groupExpressions[$0] ?? $0) = ?" }.joined()
        return try open().query("""
            SELECT DISTINCT \(Self.groupArtist) AS album_artist, album FROM songs
            WHERE album <> '' AND album_artist <> ''\(conditions)
            ORDER BY album_artist, album
            """, item.selection).map { ($0[0] ?? "", $0[1] ?? "") }
    }

    // MARK: - Searching

    /// Songs are grouped by their album artist, else their artist, as Clementine groups albums.
    private static let groupArtist = "IFNULL(NULLIF(albumartist, ''), artist)"

    /// The songs matching [text] as Clementine's global search matches them (each word starts a
    /// word of some field), in sections as its results are shown. Artists and albums of the
    /// sections open with [searchLevel(below:sorting:)], not the library's grouping.
    public func search(_ text: String) throws -> SearchSections {
        let database = try open()
        let match = try fullTextQuery(text, columns: fullTextColumns(database))
        guard !match.isEmpty else { return SearchSections() }
        let rows = try database.query("""
            SELECT \(Self.groupArtist), album, title, artist, CAST(filename AS TEXT)
            FROM songs_fts WHERE songs_fts MATCH ?
            """, [match])
        return SearchSections(query: text, songs: rows.map { row in
            let values = row.map { $0 ?? "" }
            // Keep Clementine's percent-encoded filename verbatim; decoding %23 or %3F breaks
            // server-side QUrl parsing when tracks with #, ?, or % are queued or downloaded.
            return SearchCandidate(
                item: BrowseItem(
                    level: 2, selection: Array(values[0...2]), kind: .song, url: values[4],
                    artist: values[3], album: values[1]),
                artist: values[3])
        })
    }

    /// The level below [opened], an artist or album of [search(_:)].
    public func searchLevel(below opened: BrowseItem, sorting: LibrarySorting) throws -> BrowseLevel {
        try searchBrowser(sorting).level(below: opened, in: open())
    }

    /// The URLs of the songs [items] of [search(_:)] are or group.
    public func searchSongURLs(of items: [BrowseItem], sorting: LibrarySorting) throws -> [String] {
        try searchBrowser(sorting).songs(items, in: open()).map(\.url).filter { !$0.isEmpty }
    }

    private func searchBrowser(_ sorting: LibrarySorting) -> SongBrowser {
        SongBrowser(query: SongQuery(fields: [Self.groupArtist, "album", "title"], sorting: sorting, table: "songs"))
    }

    /// [text] as a full-text query, as Clementine makes one: every word must start a word of some
    /// field, or of the field it's prefixed with ("artist:satie"). Words are quoted, so none is an
    /// operator such as OR.
    func fullTextQuery(_ text: String, columns: Set<String>) -> String {
        text.split(whereSeparator: \.isWhitespace).flatMap { token -> [String] in
            var token = Substring(token)
            var column = ""
            if let colon = token.firstIndex(of: ":") {
                let name = token[..<colon].lowercased()
                if columns.contains(name) {
                    column = name + ":"
                }
                token = token[token.index(after: colon)...]
            }
            // A field's word can't be quoted, but after it, isn't an operator either.
            return token.split { !$0.isLetter && !$0.isNumber }.map { column.isEmpty ? "\"\($0)*\"" : "\(column)\($0)*" }
        }.joined(separator: " ")
    }

    private var columns: Set<String>?

    private func fullTextColumns(_ database: Database) throws -> Set<String> {
        if let columns {
            return columns
        }
        let columns = Set(try database.query("PRAGMA table_info(songs_fts)").compactMap { $0[1]?.lowercased() })
        self.columns = columns
        return columns
    }

    private func open() throws -> Database {
        if let database {
            return database
        }
        Self.excludeFromBackup(fileURL)
        let database = try Database(path: fileURL.path, readOnly: true)
        try database.distrust()
        self.database = database
        return database
    }

    /// Excludes the large, re-downloadable library database from iCloud backup.
    private static func excludeFromBackup(_ url: URL) {
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? target.setResourceValues(values)
    }

    /// Downloads the library from Clementine, replacing the one on the phone.
    public func download(
        from endpoint: Endpoint, authCode: Int32, receiveTimeout: Duration = .seconds(30),
        progress: @escaping @Sendable (Progress) -> Void
    ) async throws(DownloadFailure) {
        let partial = fileURL.deletingLastPathComponent().appending(path: "library.db.part")
        try? FileManager.default.createDirectory(at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: partial)
        defer { try? FileManager.default.removeItem(at: partial) }

        let channel = MessageChannel(endpoint: endpoint, psk: PairedConnections.psk(for: endpoint))
        do {
            try await channel.open()
            try await channel.send(Messages.connect(authCode: authCode, sendPlaylistSongs: false, downloader: true))
            try await channel.send(RemoteMessage(.getLibrary))
        } catch {
            channel.cancel()
            throw Task.isCancelled ? .cancelled : .connection
        }
        defer { channel.cancel() }

        var file: FileHandle?
        defer { try? file?.close() }
        var size: Int64 = 0
        var received: Int64 = 0
        while true {
            let message: RemoteMessage
            do {
                message = try await channel.receive(timeout: receiveTimeout)
            } catch {
                throw Task.isCancelled ? .cancelled : .connection
            }
            if message.type == .disconnect {
                throw DownloadFailure(message.responseDisconnect)
            }
            guard message.type == .libraryChunk else { continue }
            let chunk = message.responseLibraryChunk
            if file == nil {
                size = Int64(chunk.size)
                // Twice the size: indexing needs as much again.
                if let free = Self.freeSpace(at: partial), free < size * 2 {
                    throw .insufficientSpace
                }
                guard FileManager.default.createFile(atPath: partial.path, contents: nil),
                      let handle = try? FileHandle(forWritingTo: partial) else { throw .cantSave }
                file = handle
            }
            // No more than it first said, which there was space for.
            guard received + Int64(chunk.data.count) <= size else { throw .corrupt }
            do {
                try file?.write(contentsOf: chunk.data)
            } catch {
                throw .cantSave
            }
            received += Int64(chunk.data.count)
            progress(.downloading(bytes: received, total: size))
            if chunk.chunkNumber == chunk.chunkCount {
                break
            }
        }
        try? file?.close()
        file = nil
        try? await channel.send(RemoteMessage(.disconnect))

        progress(.optimizing)
        if Task.isCancelled {
            throw .cancelled
        }
        // Run synchronous SQLite integrity check and FTS indexing off the actor so callers
        // aren't blocked and cancellation stops the build before swapping the live file.
        let optimizeTask = Task.detached(priority: .userInitiated) {
            try Self.optimize(partial)
        }
        do {
            try await withTaskCancellationHandler {
                try await optimizeTask.value
            } onCancel: {
                optimizeTask.cancel()
            }
        } catch {
            throw Task.isCancelled ? .cancelled : .corrupt
        }
        if Task.isCancelled {
            throw .cancelled
        }
        database = nil
        columns = nil
        do {
            _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: partial)
        } catch {
            try? FileManager.default.removeItem(at: fileURL)
            do {
                try FileManager.default.moveItem(at: partial, to: fileURL)
            } catch {
                throw .cantSave
            }
        }
        Self.excludeFromBackup(fileURL)
    }

    /// Drops unavailable songs, and adds the full-text index and the indices browsing uses.
    static func optimize(_ url: URL) throws {
        let database = try Database(path: url.path)
        try database.distrust()
        guard try database.query("PRAGMA integrity_check(1)").first?.first == "ok" else {
            throw DatabaseError(message: "The library is damaged")
        }
        // Clementine's has none: one would run as songs are removed below.
        guard try database.query("SELECT 1 FROM sqlite_master WHERE type = 'trigger' LIMIT 1").isEmpty else {
            throw DatabaseError(message: "The library has a trigger")
        }
        try database.execute("DELETE FROM songs WHERE unavailable <> 0")
        // Clementine sends the names, so quoted, or one could end the statement and run another.
        let columns = try database.query("PRAGMA table_info(songs)").compactMap { $0[1] }.map {
            "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        try database.execute("""
            DROP TABLE IF EXISTS songs_fts;
            CREATE VIRTUAL TABLE songs_fts USING fts3(\(columns.joined(separator: ", ")));
            INSERT INTO songs_fts SELECT * FROM songs;
            CREATE INDEX IF NOT EXISTS songs_artist ON songs (artist);
            CREATE INDEX IF NOT EXISTS songs_album ON songs (artist, album);
            CREATE INDEX IF NOT EXISTS songs_title ON songs (artist, album, title);
            """)
    }

    public static func freeSpace(at url: URL) -> Int64? {
        // URL.resourceValues fails on paths that don't exist yet (e.g. before the first
        // download creates its folder), so walk up to the nearest existing ancestor.
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path) {
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { break }
            probe = parent
        }
        let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }
}
