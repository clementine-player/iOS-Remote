import Foundation

/// What the items of a level are.
public enum ItemKind: Sendable, Hashable {
    /// Where search results came from (the library, an internet service).
    case source
    case artist, album, genre, year
    case song
}

/// An item of the library or search results: a group of songs (an artist, an album…) or a song.
public struct BrowseItem: Sendable, Hashable {
    /// How deep it is: 0 for the top level.
    public var level: Int
    /// The values of the fields grouped by, down to this item's level.
    public var selection: [String]
    public var kind: ItemKind
    /// The song's URL, for a song; one of the group's songs' URLs otherwise.
    public var url: String
    public var artist: String
    public var album: String
    /// For a group, how many items it opens to.
    public var itemCount: Int?
    /// For a group, what the items it opens to are.
    public var itemKind: ItemKind?
    /// For a song, its number on its album, when known.
    public var track: Int?

    /// This item's own value, such as the artist's name; empty when unknown.
    public var value: String {
        selection.last ?? ""
    }

    /// The artist songs on compilations are grouped under, as Clementine groups them: shown as
    /// "Various artists", and listed first. It's char(1) in SQL.
    public static let variousArtists = "\u{1}"

    /// Whether this is the artist songs on compilations are grouped under.
    public var isVariousArtists: Bool {
        kind == .artist && value == Self.variousArtists
    }

    /// Whether this is [song], such as the one playing. Clementine writes a song's URL with fewer
    /// characters escaped than the library does. A cue sheet's tracks share their file's URL, so a
    /// file's title has to match too; a stream's title is that of whatever it's playing.
    public func matches(_ song: Song) -> Bool {
        guard kind == .song, !url.isEmpty, Self.unescaped(url) == Self.unescaped(song.url) else { return false }
        return !song.isLocal || value.isEmpty || value == song.title
    }

    private static func unescaped(_ url: String) -> String {
        url.removingPercentEncoding ?? url
    }
}

/// A level of items, below [opened] (the top level when nil).
public struct BrowseLevel: Sendable, Hashable {
    public var opened: BrowseItem?
    public var kind: ItemKind
    public var items: [BrowseItem]
    /// What the items are listed under, when they're an artist's songs: their albums (or years), in
    /// order. Together they hold every item.
    public var sections: [BrowseSection]

    public init(opened: BrowseItem?, kind: ItemKind, items: [BrowseItem], sections: [BrowseSection] = []) {
        self.opened = opened
        self.kind = kind
        self.items = items
        self.sections = sections
    }
}

/// Some of a level's items under what groups them, such as an artist's songs on one album.
public struct BrowseSection: Sendable, Hashable {
    /// The group, which can be added, downloaded or kept as when it's an item of its own.
    public var item: BrowseItem
    /// Where its items are in the level's.
    public var range: Range<Int>
}

/// Browses a table of songs level by level, grouping by one field per level: the Android app's
/// DynamicSongQuery. The last field is always the songs' titles.
struct SongQuery {
    /// The fields grouped by, top down, ending with "title".
    let fields: [String]
    let sorting: LibrarySorting
    let table: String
    /// A condition every row must meet, if any.
    var hiddenWhere = ""
    /// The SQL a field stands for, when it isn't the column of that name.
    var expressions: [String: String] = [:]

    private func sql(_ field: String) -> String {
        expressions[field] ?? field
    }

    var songLevel: Int { fields.count - 1 }

    func kind(ofLevel level: Int) -> ItemKind {
        guard level >= 0, level < fields.count else { return .song }
        if level == songLevel {
            return .song
        }
        switch fields[level] {
        case "search_provider": return .source
        case "album": return .album
        case "genre": return .genre
        case "year": return .year
        default: return .artist
        }
    }

    /// Whether [item] is an artist with a level between them and their songs, who opens to all
    /// their songs instead. Not Various artists, which holds every compilation: its albums have
    /// little to do with each other, and there can be very many.
    func opensToSongs(_ item: BrowseItem) -> Bool {
        kind(ofLevel: item.level) == .artist && !item.isVariousArtists && item.level + 1 < songLevel
    }

    /// The items of [level] within [selection].
    func items(in database: Database, level: Int, selection: [String]) throws -> [BrowseItem] {
        // Switching library groupings while drilled into a child level can temporarily pass an
        // out-of-bounds level or selection; return empty instead of trapping on fields[level].
        guard level >= 0, level < fields.count, selection.count <= fields.count else { return [] }
        let isSongLevel = level == songLevel
        var sql = "SELECT 0 AS _id"
        for field in fields {
            sql += ", \(self.sql(field))"
        }
        sql += ", CAST(filename AS TEXT), artist, album"
        // Fold child counts into the main query to avoid an N+1 query per artist/album row.
        sql += isSongLevel ? ", track" : ", COUNT(DISTINCT(\(self.sql(fields[level + 1])))), COUNT(*)"
        sql += " FROM \(table)"
        sql += whereClause(selection)
        // Names in the order Clementine lists them (SortName), for the phone's language, whatever
        // their case or accents (Database), then by their bytes, so names differing only in case
        // are always in the same order.
        let field = self.sql(fields[level])
        let order = sorting.rawValue
        if isSongLevel {
            // Apply the order to every term; otherwise SQLite keeps album/disc ASC. Clementine has
            // 0, -1 or nothing for songs without a number, and sorts those with the same one by URL.
            sql += " ORDER BY sort_name(album) COLLATE LOCALIZED \(order), album \(order), "
                + "MAX(IFNULL(disc, 0), 0) \(order), MAX(IFNULL(track, 0), 0) \(order), filename \(order)"
        } else if kind(ofLevel: level) == .year {
            sql += " GROUP BY \(field) ORDER BY \(field) \(order)"
        } else {
            sql += " GROUP BY \(field) ORDER BY "
            if sorting == .descending {
                // Various artists stays at the top.
                sql += "(\(field)) IS char(1) DESC, "
            }
            sql += "sort_name(\(field)) COLLATE LOCALIZED \(order), \(field) \(order)"
        }

        return try database.query(sql, selection).map { row in
            let values = (0..<fields.count).map { row[$0 + 1] ?? "" }
            let itemSelection = Array(values[0...level])
            var item = BrowseItem(
                level: level,
                selection: itemSelection,
                kind: kind(ofLevel: level),
                // Keep Clementine's QUrl::toEncoded() string verbatim so %23/#, %3F/?, and %
                // round-trip safely when sent back to the server.
                url: row[fields.count + 1] ?? "",
                artist: row[fields.count + 2] ?? "",
                album: row[fields.count + 3] ?? "")
            let number = row[fields.count + 4].flatMap { Int($0) } ?? 0
            if !isSongLevel {
                let itemKind = opensToSongs(item) ? .song : kind(ofLevel: level + 1)
                item.itemKind = itemKind
                // Songs are counted by row, as several can have the same title.
                item.itemCount = itemKind == .song ? row[fields.count + 5].flatMap { Int($0) } ?? 0 : number
            } else if number > 0 {
                // Clementine has 0 or -1 for songs without a number.
                item.track = number
            }
            return item
        }
    }

    /// How many distinct items are below [selection].
    func count(in database: Database, selection: [String]) throws -> Int {
        guard selection.count < fields.count else { return 0 }
        let sql = "SELECT COUNT(DISTINCT(\(self.sql(fields[selection.count])))) FROM \(table)" + whereClause(selection)
        let value = try database.query(sql, selection).first?.first ?? nil
        return value.flatMap { Int($0) } ?? 0
    }

    private func whereClause(_ selection: [String]) -> String {
        var conditions = selection.indices.map { "\(sql(fields[$0])) = ?" }
        if !hiddenWhere.isEmpty {
            conditions.append(hiddenWhere)
        }
        return conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")
    }
}

/// Opens levels of a [SongQuery] and finds the songs below items.
struct SongBrowser {
    let query: SongQuery

    /// The level below [opened], or the top level for nil. An artist opens to all their songs, in
    /// sections by the level between, such as their albums.
    func level(below opened: BrowseItem?, in database: Database) throws -> BrowseLevel {
        let level = opened.map { $0.level + 1 } ?? 0
        guard level >= 0, level < query.fields.count else {
            return BrowseLevel(opened: opened, kind: .song, items: [])
        }
        if let opened, query.opensToSongs(opened) {
            return try songsLevel(of: opened, in: database)
        }
        let items = try query.items(in: database, level: level, selection: opened?.selection ?? [])
        return BrowseLevel(opened: opened, kind: query.kind(ofLevel: level), items: items)
    }

    /// All the songs of [artist], in sections by the level below it.
    private func songsLevel(of artist: BrowseItem, in database: Database) throws -> BrowseLevel {
        let level = artist.level + 1
        let groups = try query.items(in: database, level: level, selection: artist.selection)
        var songs = Dictionary(
            grouping: try query.items(in: database, level: query.songLevel, selection: artist.selection),
            by: { $0.selection[level] })
        var items: [BrowseItem] = []
        var sections: [BrowseSection] = []
        for var group in groups {
            // Taken out, as a missing name and an empty one are two groups with the same name.
            guard let own = songs.removeValue(forKey: group.value) else { continue }
            if group.kind == .year {
                // All the year's songs are listed, not only those on the album it came with.
                group.album = ""
            }
            sections.append(BrowseSection(item: group, range: items.count..<items.count + own.count))
            items += own
        }
        return BrowseLevel(opened: artist, kind: .song, items: items, sections: sections)
    }

    /// The songs [items] are, or group.
    func songs(_ items: [BrowseItem], in database: Database) throws -> [BrowseItem] {
        try items.flatMap { item in
            item.level == query.songLevel
                ? [item]
                : try query.items(in: database, level: query.songLevel, selection: item.selection)
        }
    }
}
