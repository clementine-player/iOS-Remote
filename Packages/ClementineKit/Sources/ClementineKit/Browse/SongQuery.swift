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
    /// For a group, how many items are below it.
    public var itemCount: Int?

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

    public init(opened: BrowseItem?, kind: ItemKind, items: [BrowseItem]) {
        self.opened = opened
        self.kind = kind
        self.items = items
    }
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
        if !isSongLevel {
            sql += ", COUNT(DISTINCT(\(self.sql(fields[level + 1]))))"
        }
        sql += " FROM \(table)"
        sql += whereClause(selection)
        // Names in order for the phone's language, whatever their case or accents (Database), then
        // by their bytes, so names differing only in case are always in the same order.
        // Various artists first, as Clementine lists them.
        let field = self.sql(fields[level])
        if isSongLevel {
            // Apply sorting.rawValue to every term; otherwise SQLite keeps album/disc ASC.
            sql += " ORDER BY album COLLATE LOCALIZED \(sorting.rawValue), album \(sorting.rawValue), "
                + "disc \(sorting.rawValue), track \(sorting.rawValue)"
        } else {
            sql += " GROUP BY \(field) ORDER BY (\(field)) IS char(1) DESC, "
                + "\(field) COLLATE LOCALIZED \(sorting.rawValue), \(field) \(sorting.rawValue)"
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
            if !isSongLevel {
                item.itemCount = row[fields.count + 4].flatMap { Int($0) } ?? 0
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

    /// The level below [opened], or the top level for nil.
    func level(below opened: BrowseItem?, in database: Database) throws -> BrowseLevel {
        let level = opened.map { $0.level + 1 } ?? 0
        guard level >= 0, level < query.fields.count else {
            return BrowseLevel(opened: opened, kind: .song, items: [])
        }
        let items = try query.items(in: database, level: level, selection: opened?.selection ?? [])
        return BrowseLevel(opened: opened, kind: query.kind(ofLevel: level), items: items)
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
