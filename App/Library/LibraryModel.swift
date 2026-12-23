import ClementineKit
import OSLog
import SwiftUI

/// Clementine's library on the phone: whether it's there, downloading it, and browsing it.
@MainActor
@Observable
final class LibraryModel {
    enum Status: Equatable {
        case unknown
        /// Not on the phone yet.
        case missing
        /// Not on the phone, because downloading it failed.
        case failed(DownloadFailure)
        /// Downloading: the fraction done, when known. The library already on the phone, if any,
        /// can be browsed meanwhile.
        case downloading(Double?)
        /// Downloaded, and being indexed.
        case optimizing
        case ready
    }

    private static let log = Logger(subsystem: "org.clementine-player.remote", category: "Library")

    private(set) var status = Status.unknown
    /// Whether there's a library on the phone to browse, even while a newer one downloads.
    private(set) var isOnPhone = false
    /// Bumped when the library changes, so screens load it again.
    private(set) var revision = 0

    /// Searching the library, as the Search tab searches Clementine.
    let search: LibrarySearch

    private let store: LibraryStore
    private unowned let model: AppModel
    private var downloadTask: Task<Void, Never>?
    /// The Clementine [downloadTask] downloads from.
    private var downloadHost: String?
    /// When the app connected to the Clementine the library was last downloaded from without
    /// being asked, to do that once each time the app connects.
    private var updatedForConnection: Date?

    init(model: AppModel) {
        self.model = model
        let support = URL.applicationSupportDirectory
        store = LibraryStore(directory: support)
        search = LibrarySearch(store: store, model: model)
    }

    /// The Library tab opened: shows the connected Clementine's library, and downloads it if it
    /// isn't on the phone, or hasn't been downloaded since the app connected.
    func open() async {
        let host = model.session.endpoint?.host ?? ""
        if let downloadTask {
            guard downloadHost != host else { return }
            // Another Clementine's library is no use now.
            downloadTask.cancel()
            await downloadTask.value
        }
        let exists = await store.prepare(for: host, settings: model.settings)
        // Opened again meanwhile, which started downloading.
        guard downloadTask == nil else { return }
        if exists != isOnPhone || status == .unknown {
            isOnPhone = exists
            revision += 1
        }
        if exists {
            status = .ready
        } else if case .failed = status {
            // Still says why until it's tried again.
        } else {
            status = .missing
        }
        if model.session.status == .connected,
           !exists || updatedForConnection != model.session.connectedSince {
            updatedForConnection = model.session.connectedSince
            download()
        }
        await refreshBackgroundArtists()
    }

    func download() {
        // Use the active socket's resolved IP so library downloads hit the same IP family as the
        // session.
        guard downloadTask == nil, let endpoint = model.session.connectedEndpoint ?? model.session.endpoint else { return }
        if !model.network.allows(model.settings.downloadNetwork) {
            failed(.networkNotAllowed)
            return
        }
        status = .downloading(nil)
        downloadHost = model.session.endpoint?.host
        let authCode = model.session.authCode
        downloadTask = Task {
            // Progress arrives in order, and all of it before the result.
            let (updates, continuation) = AsyncStream.makeStream(of: LibraryStore.Progress.self)
            let shown = Task {
                for await progress in updates {
                    show(progress)
                }
            }
            var failure: DownloadFailure?
            do {
                try await store.download(from: endpoint, authCode: authCode) { continuation.yield($0) }
            } catch {
                failure = (error as? DownloadFailure) ?? .connection
            }
            continuation.finish()
            await shown.value
            if let failure {
                isOnPhone = await store.exists
                failed(failure)
            } else {
                isOnPhone = true
                status = .ready
                revision += 1
            }
            downloadTask = nil
            await refreshBackgroundArtists()
        }
    }

    private func refreshBackgroundArtists() async {
        guard isOnPhone else {
            model.artistImages.setBackgroundArtists([])
            return
        }
        let grouping = model.settings.libraryGrouping
        let artists = (try? await store.allArtists(grouping: grouping)) ?? []
        model.artistImages.setBackgroundArtists(artists)
    }

    /// Downloading failed: says so in place of the library, or over the one on the phone.
    private func failed(_ failure: DownloadFailure) {
        if failure == .cancelled {
            status = isOnPhone ? .ready : .missing
        } else if isOnPhone {
            status = .ready
            model.toasts.show("Couldn't download the library: \(String(localized: failure.message))")
        } else {
            status = .failed(failure)
        }
    }

    private func show(_ progress: LibraryStore.Progress) {
        guard downloadTask != nil else { return }
        switch progress {
        case .downloading(let bytes, let total):
            status = .downloading(total > 0 ? min(1, Double(bytes) / Double(total)) : nil)
        case .optimizing:
            status = .optimizing
        }
    }

    func level(below opened: BrowseItem?) async -> BrowseLevel? {
        guard isOnPhone else { return nil }
        let settings = model.settings
        do {
            return try await store.level(below: opened, grouping: settings.libraryGrouping, sorting: settings.librarySorting)
        } catch {
            Self.log.error("Couldn't read the library: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// Adds the songs of [items] to [target], by default the playlist selected in the queue,
    /// doing [action].
    func add(_ items: [BrowseItem], to target: PlaylistTarget = .selected, action: AddAction = .append) async {
        let settings = model.settings
        guard let urls = try? await store.songURLs(of: items, grouping: settings.libraryGrouping, sorting: settings.librarySorting),
              !urls.isEmpty, let playlist = await model.playlist(for: target) else { return }
        model.session.add(urls: urls, to: playlist.id, action: action)
        model.showAdded(urls.count, to: playlist, target: target)
    }

    /// The URLs of the songs [items] are or group.
    func songURLs(of items: [BrowseItem]) async -> [String] {
        let settings = model.settings
        return (try? await store.songURLs(of: items, grouping: settings.libraryGrouping, sorting: settings.librarySorting)) ?? []
    }

    /// Whether [item] can be kept on this phone, when Clementine syncs: an artist, album artist,
    /// or album, by name (excluding Various Artists compilations).
    func canKeep(_ item: BrowseItem) -> Bool {
        let fields = model.settings.libraryGrouping.fields
        // Various Artists is a synthetic grouping with no real artist value to keep by.
        return model.session.syncing.available && !item.value.isEmpty && !item.isVariousArtists
            && item.level < fields.count && SyncSources.keepableFields.contains(fields[item.level])
    }

    /// Keeps [item] on this phone ([canKeep]): its albums, or the artist's songs, updated from
    /// Clementine as [refreshPolicy] says.
    func keep(_ item: BrowseItem, refreshPolicy: RefreshPolicy = .never) async {
        guard canKeep(item) else { return }
        let serverID = model.session.syncing.serverID
        let grouping = model.settings.libraryGrouping
        let rules: [SyncRule]
        if grouping.fields[item.level] == "artist", !item.isVariousArtists {
            rules = [SyncSources.artistRule(serverID: serverID, artist: item.value, refreshPolicy: refreshPolicy)]
        } else {
            // One album (or album artist) can correspond to several albums in Clementine: keep each.
            rules = ((try? await store.albums(of: item, grouping: grouping)) ?? []).map {
                SyncSources.albumRule(
                    serverID: serverID, albumArtist: $0.albumArtist, album: $0.album, refreshPolicy: refreshPolicy)
            }
        }
        model.keep(rules, title: item.displayTitle)
    }

    /// Keeps the songs [smartPlaylist] makes on this phone, made again as [refreshPolicy] says.
    func keep(smartPlaylist: Pb_Remote_SmartPlaylist, refreshPolicy: RefreshPolicy = .onConnect) {
        guard model.session.syncing.available else { return }
        model.keep(
            [SyncSources.smartPlaylistRule(
                serverID: model.session.syncing.serverID, sourceID: smartPlaylist.id,
                name: smartPlaylist.name, refreshPolicy: refreshPolicy)],
            title: smartPlaylist.name)
    }
}

/// Searching the library on the phone. It matches as Clementine's global search does, and its
/// results are shown the same way, in sections.
@MainActor
@Observable
final class LibrarySearch: SearchResults {
    private(set) var sections = SearchSections()
    /// What the results are for; nil before searching.
    private(set) var searchedFor: String?
    private(set) var revision = 0
    let icons: [String: UIImage] = [:]

    private let store: LibraryStore
    private unowned let model: AppModel

    init(store: LibraryStore, model: AppModel) {
        self.store = store
        self.model = model
    }

    func search(_ text: String) async {
        let text = text.trimmingCharacters(in: .whitespaces)
        let found = text.isEmpty ? SearchSections() : ((try? await store.search(text)) ?? SearchSections())
        guard !Task.isCancelled else { return }
        sections = found
        searchedFor = text.isEmpty ? nil : text
        revision += 1
    }

    func level(below opened: BrowseItem) async -> BrowseLevel? {
        try? await store.searchLevel(below: opened, sorting: model.settings.librarySorting)
    }

    func add(_ items: [BrowseItem], to target: PlaylistTarget, action: AddAction) async {
        let urls = await songURLs(of: items)
        guard !urls.isEmpty, let playlist = await model.playlist(for: target) else { return }
        model.session.add(urls: urls, to: playlist.id, action: action)
        model.showAdded(urls.count, to: playlist, target: target)
    }

    var download: (([BrowseItem]) async -> Void)? {
        { [weak self] items in
            guard let self else { return }
            model.downloads.download(urls: await songURLs(of: items))
        }
    }

    private func songURLs(of items: [BrowseItem]) async -> [String] {
        (try? await store.searchSongURLs(of: items, sorting: model.settings.librarySorting)) ?? []
    }
}

extension DownloadFailure {
    var message: LocalizedStringResource {
        switch self {
        case .networkNotAllowed:
            LocalizedStringResource(
                "Downloads aren't allowed on this network",
                comment: "A download didn't start, because Download over, in Settings, doesn't allow the network the phone is on.")
        case .connection: "Couldn't connect to Clementine"
        case .forbidden: "Clementine doesn't allow downloads. Turn them on in its Network Remote settings."
        case .wrongAuthCode: "Enter the auth code shown in Clementine's Network Remote settings."
        case .notLocalNetwork: "Clementine only accepts connections from its local network."
        case .tooManyWrongAuthCodes(let retryAfter):
            LocalizedStringResource(
                "Too many wrong auth codes. Clementine won't check another from this phone for \(retryAfter.waitDescription).",
                comment: "The placeholder is how long Clementine said to wait before it checks another auth code from this phone: \"10 seconds\", \"1 minute\", \"3 minutes\", \"2 hours\", or \"a while\" if it didn't say. The iOS app shows the same sentence with the duration in iOS's own words, which can't take another grammatical form, so write the sentence so the duration reads right as it is.")
        case .insufficientSpace: "There isn't enough space on this phone"
        case .cantSave: "Couldn't save the file"
        case .corrupt: "The library Clementine sent is damaged"
        case .cancelled: "Download canceled"
        }
    }
}

extension Duration? {
    /// How long Clementine said to wait, or "a while" if it didn't.
    var waitDescription: String {
        self?.waitDescription() ?? String(localized: "a while", comment: "Shown instead of a duration when Clementine doesn't say how long to wait, in the sentences about too many wrong auth codes.")
    }
}
