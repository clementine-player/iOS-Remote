import Foundation

/// The app's settings and saved state, by their keys in UserDefaults. The keys are the Android
/// app's, except for settings the Android app doesn't have.
public enum SettingKey {
    // Appearance
    public static let appearance = "pref_appearance"
    // Player
    public static let volumeButtons = "pref_volumekey"
    public static let volumeStep = "pref_volume_inc"
    public static let showLastFM = "pref_show_lastfm"
    // Library
    public static let libraryGrouping = "pref_library_grouping"
    public static let librarySorting = "pref_library_sorting"
    /// What tapping a song does: a SongTap.
    public static let songTap = "pref_song_tap"
    // Downloads
    /// The switch for Wi-Fi only downloads that Download over replaced, read until it's set.
    public static let wifiOnly = "pref_dl_wifi_only"
    /// The networks songs download over: a DownloadNetwork.
    public static let downloadNetwork = "pref_dl_network"
    public static let replaceExisting = "pref_dl_override"
    public static let playlistFolder = "pref_dl_pl_save_own_dir"
    public static let artistFolder = "pref_dl_artist_dir"
    public static let albumFolder = "pref_dl_album_dir"
    /// Whether what's kept on the phone is updated in the background (BackgroundSync).
    public static let backgroundSync = "pref_background_sync"
    // Connection
    public static let autoConnect = "pref_autoconnect"
    public static let port = "pref_port"
    // Advanced
    public static let keepScreenOn = "pref_keep_screen_on"
    public static let renderer = "pref_renderer"
    /// Whether to ask to send a crash report after the app crashes (CrashReportStore).
    public static let crashReports = "pref_crash_reports"

    // Saved state
    public static let lastHost = "save_clementine_ip"
    public static let lastPort = "last_port"
    public static let lastServerName = "last_server_name"
    public static let knownHosts = "known_ips"
    public static let lastAuthCode = "last_auth_code"
    public static let libraryHost = "library_ip"
    public static let rendererID = "renderer_id"
    public static let syncServerID = "sync_server_id"
    /// The playlists songs tapped on this phone play from, by Clementine (PhonePlaylist).
    public static let phonePlaylists = "phone_playlists"
}

/// Reads the settings, with their defaults.
public struct Settings: Sendable {
    public static var defaults: [String: Any] { [
        SettingKey.appearance: Appearance.system.rawValue,
        SettingKey.volumeButtons: true,
        SettingKey.volumeStep: 10,
        SettingKey.showLastFM: true,
        SettingKey.libraryGrouping: LibraryGrouping.standard.rawValue,
        SettingKey.librarySorting: LibrarySorting.ascending.rawValue,
        SettingKey.songTap: SongTap.playFromHere.rawValue,
        SettingKey.wifiOnly: false,
        SettingKey.replaceExisting: false,
        SettingKey.playlistFolder: false,
        SettingKey.artistFolder: true,
        SettingKey.albumFolder: true,
        SettingKey.backgroundSync: true,
        SettingKey.autoConnect: true,
        SettingKey.port: Int(RemoteProtocol.defaultPort),
        SettingKey.keepScreenOn: false,
        SettingKey.renderer: true,
    ] }

    private let storeName: String?

    /// Settings in [store], the standard defaults when nil.
    public init(suiteName: String? = nil) {
        storeName = suiteName
        store.register(defaults: Self.defaults)
    }

    public var store: UserDefaults {
        storeName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
    }

    public var appearance: Appearance {
        Appearance(rawValue: store.string(forKey: SettingKey.appearance) ?? "") ?? .system
    }
    public var volumeButtons: Bool { store.bool(forKey: SettingKey.volumeButtons) }
    public var volumeStep: Int { max(1, min(20, store.integer(forKey: SettingKey.volumeStep))) }
    public var showLastFM: Bool { store.bool(forKey: SettingKey.showLastFM) }
    public var libraryGrouping: LibraryGrouping {
        LibraryGrouping(rawValue: store.string(forKey: SettingKey.libraryGrouping) ?? "") ?? .standard
    }
    public var librarySorting: LibrarySorting {
        LibrarySorting(rawValue: store.string(forKey: SettingKey.librarySorting) ?? "") ?? .ascending
    }
    public var songTap: SongTap {
        SongTap(rawValue: store.string(forKey: SettingKey.songTap) ?? "") ?? .playFromHere
    }
    public var downloadNetwork: DownloadNetwork {
        DownloadNetwork.chosen(
            store.string(forKey: SettingKey.downloadNetwork), wifiOnly: store.bool(forKey: SettingKey.wifiOnly))
    }
    public var replaceExisting: Bool { store.bool(forKey: SettingKey.replaceExisting) }
    public var playlistFolder: Bool { store.bool(forKey: SettingKey.playlistFolder) }
    public var artistFolder: Bool { store.bool(forKey: SettingKey.artistFolder) }
    public var albumFolder: Bool { store.bool(forKey: SettingKey.albumFolder) }
    public var backgroundSync: Bool { store.bool(forKey: SettingKey.backgroundSync) }
    public var autoConnect: Bool { store.bool(forKey: SettingKey.autoConnect) }
    public var port: UInt16 {
        let value = store.integer(forKey: SettingKey.port)
        // UserDefaults.integer returns 0 when unset or invalid; ignore out-of-range values.
        guard (1...65535).contains(value), let port = UInt16(exactly: value) else {
            return RemoteProtocol.defaultPort
        }
        return port
    }
    public var keepScreenOn: Bool { store.bool(forKey: SettingKey.keepScreenOn) }
    /// Whether Clementine may play on this phone (remote streaming).
    public var renderer: Bool { store.bool(forKey: SettingKey.renderer) }

    /// This install's renderer id, made the first time: stable, so Clementine recognises the
    /// phone when it reconnects.
    public var rendererID: String {
        if let id = store.string(forKey: SettingKey.rendererID), !id.isEmpty {
            return id
        }
        let id = UUID().uuidString.lowercased()
        store.set(id, forKey: SettingKey.rendererID)
        return id
    }

    public var lastHost: String {
        get { store.string(forKey: SettingKey.lastHost) ?? "" }
        nonmutating set { store.set(newValue, forKey: SettingKey.lastHost) }
    }
    /// The discovered port of the Clementine last connected to; nil when entered manually so
    /// Settings' default `port` is used without overwriting it.
    public var lastPort: UInt16? {
        let value = store.integer(forKey: SettingKey.lastPort)
        guard (1...65535).contains(value) else { return nil }
        return UInt16(exactly: value)
    }
    /// The network name of the Clementine last connected to, empty if it was reached by its
    /// address.
    public var lastServerName: String {
        get { store.string(forKey: SettingKey.lastServerName) ?? "" }
        nonmutating set { store.set(newValue, forKey: SettingKey.lastServerName) }
    }
    /// Addresses connected to before, most recent first.
    public var knownHosts: [String] {
        get { store.stringArray(forKey: SettingKey.knownHosts) ?? [] }
        nonmutating set { store.set(newValue, forKey: SettingKey.knownHosts) }
    }
    public var lastAuthCode: Int32 {
        get { Int32(truncatingIfNeeded: store.integer(forKey: SettingKey.lastAuthCode)) }
        nonmutating set { store.set(Int(newValue), forKey: SettingKey.lastAuthCode) }
    }
    /// The Clementine the library on the phone came from.
    public var libraryHost: String {
        get { store.string(forKey: SettingKey.libraryHost) ?? "" }
        nonmutating set { store.set(newValue, forKey: SettingKey.libraryHost) }
    }

    /// The server_id of the Clementine last connected that syncs, whose rules show offline.
    public var syncServerID: String {
        get { store.string(forKey: SettingKey.syncServerID) ?? "" }
        nonmutating set { store.set(newValue, forKey: SettingKey.syncServerID) }
    }

    /// The playlists songs tapped on this phone play from, by Clementine: see [PhonePlaylist].
    var phonePlaylists: [String: String] {
        get { store.dictionary(forKey: SettingKey.phonePlaylists) as? [String: String] ?? [:] }
        nonmutating set { store.set(newValue, forKey: SettingKey.phonePlaylists) }
    }

    /// Remembers an address connected to, Clementine's network name if found there, and its port
    /// when discovered on the network (without altering the user's global Settings `port`).
    public func remember(host: String, name: String? = nil, port: UInt16? = nil) {
        guard !host.isEmpty else { return }
        lastHost = host
        if let port, (1...65535).contains(Int(port)) {
            store.set(Int(port), forKey: SettingKey.lastPort)
        } else {
            store.removeObject(forKey: SettingKey.lastPort)
        }
        lastServerName = name ?? ""
        knownHosts = [host] + knownHosts.filter { $0 != host }
    }
}

/// Whether the app is light or dark.
public enum Appearance: String, Sendable, CaseIterable {
    /// Follows the system.
    case system = "system"
    case light = "light"
    case dark = "dark"
}

/// How the library's levels group songs.
public enum LibraryGrouping: String, Sendable, CaseIterable {
    case artist = "artist"
    case artistAlbum = "artist-album"
    case albumArtistAlbum = "albumartist-album"
    case artistYear = "artist-year"
    case album = "album"
    case genreAlbum = "genre-album"
    case genreArtistAlbum = "genre-artist-album"

    /// As Clementine groups its library unless told otherwise.
    public static let standard = LibraryGrouping.albumArtistAlbum

    /// The fields grouped by, top down, then the songs' titles.
    public var fields: [String] {
        switch self {
        case .artist: ["artist", "title"]
        case .artistAlbum: ["artist", "album", "title"]
        case .albumArtistAlbum: ["albumartist", "album", "title"]
        case .artistYear: ["artist", "year", "title"]
        case .album: ["album", "title"]
        case .genreAlbum: ["genre", "album", "title"]
        case .genreArtistAlbum: ["genre", "artist", "album", "title"]
        }
    }
}

/// What tapping a song in the library or search results does. The values are the Android app's.
public enum SongTap: String, Sendable, CaseIterable {
    /// Plays it and the songs after it, in this phone's own playlist ([PhonePlaylist]), in place
    /// of what was there.
    case playFromHere = "phone"
    /// Plays it and the songs after it, added to the current playlist.
    case playFromHereInPlaylist = "current"
    /// Adds it to the current playlist, and plays it if Clementine isn't playing, as
    /// double-clicking a song in Clementine does by default.
    case add = "add"

    /// Whether the songs after the one tapped go with it.
    public var takesSongsAfter: Bool { self != .add }

    /// What's done with the songs.
    public var action: AddAction {
        switch self {
        case .playFromHere: .replace
        case .playFromHereInPlaylist: .playNow
        case .add: .playIfStopped
        }
    }

    /// What's done with all the songs of a group, such as an album, when its Play is tapped.
    public var playAllAction: AddAction {
        self == .playFromHere ? .replace : .playNow
    }
}

/// The networks songs download over, chosen under Download over in Settings. The values are the
/// Android app's.
public enum DownloadNetwork: String, Sendable, CaseIterable {
    /// Networks that are neither expensive nor constrained: a Wi-Fi that's another phone's hotspot
    /// counts as mobile data, as iOS reports it.
    case wifiOnly = "wifi"
    /// Wi-Fi and mobile data, but not in Low Data Mode. The Android app leaves out roaming
    /// instead, which iOS doesn't tell apps about.
    case mobileData = "mobile"
    case any = "any"

    /// The choice [stored], or before there was one, the switch for Wi-Fi only.
    public static func chosen(_ stored: String?, wifiOnly: Bool) -> DownloadNetwork {
        stored.flatMap(DownloadNetwork.init(rawValue:)) ?? (wifiOnly ? .wifiOnly : .any)
    }

    /// Whether this allows a network that's [expensive], such as mobile data, or not, and
    /// [constrained], in Low Data Mode, or not.
    public func allows(expensive: Bool, constrained: Bool) -> Bool {
        switch self {
        case .wifiOnly: !expensive && !constrained
        case .mobileData: !constrained
        case .any: true
        }
    }
}

public enum LibrarySorting: String, Sendable, CaseIterable {
    case ascending = "ASC"
    case descending = "DESC"
}
