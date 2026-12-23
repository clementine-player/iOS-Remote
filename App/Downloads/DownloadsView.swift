import ClementineKit
import QuickLook
import SwiftUI

/// What's kept on this phone, when Clementine syncs songs to it (the screen is then On this
/// phone), songs downloading, those downloaded, and every song on the phone, downloaded now or
/// before. Songs play in the app, with testing features, where the songs on the phone are listed
/// by artist, as the library is.
struct DownloadsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(SettingKey.wifiOnly) private var wifiOnly = false
    @AppStorage(SettingKey.downloadNetwork) private var downloadNetwork: String?
    @State private var opened: DownloadsModel.Job?
    @State private var previewed: URL?
    @Environment(\.scenePhase) private var scenePhase
    @State private var isSettingsPresented = false

    private var downloads: DownloadsModel { model.downloads }
    private var syncer: Syncer { model.syncer }

    var body: some View {
        NavigationStack {
            List {
                if !syncer.kept.isEmpty {
                    Section {
                        ForEach(syncer.kept) { kept in
                            KeptRow(
                                kept: kept, running: syncer.status.running, canSync: model.session.syncing.available,
                                syncNow: { syncer.syncNow() }, remove: { syncer.remove(kept.id) })
                        }
                    } header: {
                        Text(String(localized: "Kept on this phone", comment: "Heading of the things you chose to keep on the phone."))
                            .textStyle(.labelLarge)
                            .foregroundStyle(Palette.onSurfaceVariant)
                            .accessibilityAddTraits(.isHeader)
                    }
                }
                if !downloads.active.isEmpty {
                    Section {
                        ForEach(downloads.active) { job in
                            JobRow(job: job) {
                                downloads.cancel(job.id)
                                model.toasts.show("Download canceled")
                            }
                        }
                    } header: {
                        SectionTitle("Downloading")
                    }
                }
                if !downloads.finished.isEmpty {
                    Section {
                        ForEach(downloads.finished) { job in
                            Button {
                                opened = job
                            } label: {
                                JobRow(job: job, cancel: nil)
                            }
                            .buttonStyle(.plain)
                            .listRowBackground(Palette.surface)
                            .swipeActions {
                                Button("Remove from list", systemImage: "xmark", role: .destructive) {
                                    downloads.remove(job.id)
                                }
                            }
                        }
                    } header: {
                        SectionTitle("Finished")
                    }
                }
                if DownloadNetwork.chosen(downloadNetwork, wifiOnly: wifiOnly) == .wifiOnly {
                    Section {
                        HStack(spacing: Metrics.space3) {
                            Image(systemName: "wifi")
                                .foregroundStyle(Palette.onSurfaceVariant)
                            Text("Downloads only run on Wi-Fi.")
                                .textStyle(.bodyMedium)
                                .foregroundStyle(Palette.onSurfaceVariant)
                            Spacer()
                            Button("Change") { isSettingsPresented = true }
                                .buttonStyle(.borderless)
                        }
                        .padding(Metrics.space3)
                        .background(Palette.surfaceContainerLow, in: .rect(cornerRadius: Metrics.shapeMedium))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Palette.surface)
                    }
                }
                if let songs = downloads.onPhone, !songs.isEmpty, TestingFeatures.enabled {
                    // Headed only when other sections show above it; else it's the screen's title.
                    if syncer.kept.isEmpty, downloads.active.isEmpty, downloads.finished.isEmpty {
                        PhoneArtistRows(songs: songs)
                    } else {
                        Section {
                            PhoneArtistRows(songs: songs)
                        } header: {
                            SectionTitle("On this phone")
                        }
                    }
                } else if let songs = downloads.onPhone, !songs.isEmpty {
                    Section {
                        ForEach(Array(songs.enumerated()), id: \.element.file) { index, song in
                            Button {
                                play(songs, from: index)
                            } label: {
                                MediaRow(title: song.title, meta: song.artist) {
                                    SongThumbnail(systemImage: "play.fill")
                                }
                            }
                            .buttonStyle(.plain)
                            .listRowBackground(Palette.surface)
                        }
                    } header: {
                        SectionTitle("On this phone")
                    }
                }
            }
            .listStyle(.plain)
            .surfaceBackground()
            .overlay {
                if downloads.isEmpty, syncer.kept.isEmpty {
                    ContentUnavailableView(
                        "No downloads", systemImage: "arrow.down.circle",
                        description: Text("Download songs, albums and playlists from the player, the queue and the library. They're saved in the Files app."))
                }
            }
            .navigationTitle(model.isOnThisPhone ? ThisDevice.label : String(localized: "Downloads"))
            .navigationSubtitle(downloads.freeSpace.map {
                UIDevice.current.userInterfaceIdiom == .pad
                    ? String(localized: "\(formatBytes($0)) free on this iPad", comment: "Navigation subtitle showing free storage space on the iPad.")
                    : String(localized: "\(formatBytes($0)) free on this phone")
            } ?? "")
            .connectionToolbar()
            .navigationDestination(for: KeptRoute.self) { route in
                KeptRuleView(ruleID: route.ruleID)
            }
            .navigationDestination(for: BrowseRoute.self) { route in
                PhoneBrowseView(route: route)
            }
            .task {
                downloads.readOnPhone()
                syncer.refresh()
            }
            .onChange(of: syncer.status.networkNotAllowed) { _, notAllowed in
                // Says why syncing didn't start, while this is shown.
                if notAllowed {
                    model.toasts.show(DownloadFailure.networkNotAllowed.message)
                }
            }
            .onChange(of: scenePhase) { _, phase in
                // Songs may have been deleted, or added, in the Files app meanwhile.
                if phase == .active {
                    downloads.readOnPhone()
                }
            }
            .quickLookPreview($previewed, in: downloads.onPhone?.map(\.file) ?? [])
            .sheet(item: $opened) { job in
                DownloadedSongs(job: job)
                    .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $isSettingsPresented) {
                NavigationStack {
                    SettingsView()
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done", systemImage: "checkmark") { isSettingsPresented = false }
                                    .filledButtonTint()
                            }
                        }
                }
            }
        }
    }

    /// Plays [songs] from the one at [index]: on this phone, with testing features, or else in
    /// Quick Look, until playing on this phone is released.
    private func play(_ songs: [DownloadedSong], from index: Int) {
        if TestingFeatures.enabled {
            model.playOnPhone(songs.map(KeptSong.init), from: index)
        } else {
            previewed = songs[index].file
        }
    }
}

/// The songs of something kept on this phone, opened from Downloads.
private struct KeptRoute: Hashable {
    let ruleID: Int64
}

/// A level of the songs on this phone, under the artists at the top, as the library has.
private enum BrowseRoute: Hashable {
    /// An artist's songs, under their albums, then those on no album.
    case artist(String)
}

/// The top level of the songs on this phone, as the library's: its artists to open, then the
/// songs by no artist, to play.
private struct PhoneArtistRows: View {
    let songs: [DownloadedSong]

    var body: some View {
        // Pre-group once per body pass to avoid scanning all albums and songs per artist row.
        let artists = DownloadedSong.artists(of: songs)
        let albumsByArtist = Dictionary(grouping: DownloadedSong.albums(of: songs), by: \.artist)
        let looseByArtist = Dictionary(grouping: songs.filter(\.album.isEmpty), by: \.artist)
        ForEach(Array(artists.enumerated()), id: \.element) { index, artist in
            // The songs the artist opens to: those on albums, and those on none.
            let count = (albumsByArtist[artist] ?? []).reduce(0) { $0 + $1.songs.count }
                + (looseByArtist[artist]?.count ?? 0)
            let ahead = Array(artists.dropFirst(index + 1).prefix(LibraryArtistImages.lookaheadCount))
            NavigationLink(value: BrowseRoute.artist(artist)) {
                MediaRow(title: artist, meta: String(localized: "\(count) songs")) {
                    ArtistAvatar(artist: artist, ahead: ahead)
                }
            }
            .buttonStyle(.plain)
            .listRowBackground(Palette.surface)
            .listRowSeparator(.hidden)
        }
        PhoneSongRows(songs: songs.filter(\.artist.isEmpty))
    }
}

/// A level of the songs on this phone, laid out as the library's: its name, what's in it, Play
/// and Shuffle, then the songs to play on the phone, under their albums.
private struct PhoneBrowseView: View {
    let route: BrowseRoute
    @Environment(AppModel.self) private var model

    private var songs: [DownloadedSong] { model.downloads.onPhone ?? [] }

    var body: some View {
        let albums = DownloadedSong.albums(of: songs)
        List {
            switch route {
            case .artist(let name):
                let own = albums.filter { $0.artist == name }
                // The albums' songs in their order, then those on no album.
                let loose = songs.filter { $0.artist == name && $0.album.isEmpty }
                let inOrder = own.flatMap(\.songs) + loose
                let sections = own + (loose.isEmpty ? [] : [PhoneAlbum(id: .init(title: "", artist: name), songs: loose)])
                PhoneBrowseHeader(title: name, songs: inOrder)
                ForEach(Array(sections.enumerated()), id: \.element.id) { index, album in
                    Section {
                        PhoneSongRows(
                            songs: album.songs, playing: inOrder,
                            from: sections[..<index].reduce(0) { $0 + $1.songs.count }, underAlbum: true)
                    } header: {
                        BrowseSectionHeader(title: album.title.isEmpty ? String(localized: "Unknown") : album.title) {
                            guard !album.title.isEmpty, let song = album.songs.first else { return nil }
                            return await AlbumCovers.cover(of: KeptSong(song))
                        } action: {
                            Menu("More options", systemImage: "ellipsis") {
                                PhonePlayButtons(songs: album.songs)
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .albumSongList()
        .surfaceBackground()
        .navigationTitle(Text(verbatim: ""))
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The header of what's open, as the library's: its name, how many songs, and Play and Shuffle.
private struct PhoneBrowseHeader: View {
    let title: String
    let songs: [DownloadedSong]
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.space3) {
            HStack(spacing: Metrics.space4) {
                if LibraryArtistImages.isEligible(title) {
                    ArtistAvatar(artist: title, size: 56)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .textStyle(.headlineSmall)
                        .foregroundStyle(Palette.onSurface)
                        .lineLimit(2)
                        .accessibilityAddTraits(.isHeader)
                    Text("\(songs.count) songs")
                        .textStyle(.bodyMedium)
                        .foregroundStyle(Palette.onSurfaceVariant)
                }
            }
            if !songs.isEmpty {
                HStack(spacing: Metrics.space2) {
                    PhonePlayButtons(songs: songs)
                }
                .controlSize(.regular)
            }
        }
        .padding(.vertical, Metrics.space2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .listRowBackground(Palette.surface)
        .listRowSeparator(.hidden)
    }
}

/// Play and Shuffle, for [songs] on this phone.
private struct PhonePlayButtons: View {
    let songs: [DownloadedSong]
    @Environment(AppModel.self) private var model

    var body: some View {
        Button {
            model.playOnPhone(songs.map(KeptSong.init), from: 0)
        } label: {
            Label("Play", systemImage: "play.fill")
        }
        .buttonStyle(.borderedProminent)
        Button {
            model.playOnPhone(songs.map(KeptSong.init), from: 0, shuffled: true)
        } label: {
            Label(
                String(
                    localized: "Shuffle",
                    comment: "Button: plays, on the phone, the songs of something kept on it, in random order."),
                systemImage: "shuffle")
        }
        .buttonStyle(.bordered)
    }
}

/// Songs on this phone, to play there from the one tapped: of [playing], from [offset] in it,
/// when they're part of a longer list. The song playing is marked.
private struct PhoneSongRows: View {
    let songs: [DownloadedSong]
    var playing: [DownloadedSong]?
    var offset = 0
    /// Whether they're under headers saying whose they are, and on what album.
    var underAlbum = false
    @Environment(AppModel.self) private var model

    init(songs: [DownloadedSong], playing: [DownloadedSong]? = nil, from offset: Int = 0, underAlbum: Bool = false) {
        self.underAlbum = underAlbum
        self.songs = songs
        self.playing = playing
        self.offset = offset
    }

    var body: some View {
        ForEach(Array(songs.enumerated()), id: \.element.file) { index, song in
            Button {
                model.playOnPhone((playing ?? songs).map(KeptSong.init), from: offset + index)
            } label: {
                let playing = model.phonePlayer.playing == song.file.absoluteString
                if underAlbum {
                    AlbumSongRow(title: song.title, playing: playing)
                } else {
                    MediaRow(title: song.title, meta: meta(song), playing: playing) {
                        SongThumbnail()
                    }
                }
            }
            .buttonStyle(.plain)
            .listRowBackground(Palette.surface)
            .listRowSeparator(.hidden)
            .listRowInsets(underAlbum ? AlbumSongRow.insets : nil)
        }
    }

    /// A song's artist and album, as the library shows them.
    private func meta(_ song: DownloadedSong) -> String {
        let unknown = String(localized: "Unknown")
        return "\(song.artist.isEmpty ? unknown : song.artist) / \(song.album.isEmpty ? unknown : song.album)"
    }
}

/// Something kept on this phone, saying how its last sync went, with a menu to sync now and to
/// stop keeping it, which asks first. Tapping it opens its songs.
private struct KeptRow: View {
    let kept: KeptRule
    let running: Bool
    let canSync: Bool
    let syncNow: () -> Void
    let remove: () -> Void
    @State private var isConfirmingRemove = false

    var body: some View {
        HStack(spacing: Metrics.space2) {
            NavigationLink(value: KeptRoute(ruleID: kept.id)) {
                HStack(spacing: Metrics.space4) {
                    if kept.rule.kind == .artist, LibraryArtistImages.isEligible(kept.rule.title) {
                        ArtistAvatar(artist: kept.rule.title, fallbackImage: kept.systemImage)
                    } else {
                        IconTile(systemImage: kept.systemImage)
                    }
                    VStack(alignment: .leading, spacing: Metrics.space1) {
                        Text(kept.rule.title)
                            .textStyle(.bodyLarge)
                            .foregroundStyle(Palette.onSurface)
                            .lineLimit(1)
                        Text(kept.details(running: running))
                            .textStyle(.bodyMedium)
                            .foregroundStyle(kept.isProblem ? Palette.error : Palette.onSurfaceVariant)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            Menu {
                if canSync {
                    Button(
                        String(localized: "Sync now", comment: "Menu item: syncs what's kept on the phone with Clementine now."),
                        systemImage: "arrow.triangle.2.circlepath", action: syncNow)
                }
                Button(
                    String(localized: "Remove from this phone…", comment: "Menu item on something kept on the phone; asks first."),
                    systemImage: "trash", role: .destructive
                ) {
                    isConfirmingRemove = true
                }
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .accessibilityLabel("More options")
            .buttonStyle(.borderless)
        }
        .listRowBackground(Palette.surface)
        .alert(
            String(
                localized: "Remove \(kept.rule.title)? Its songs are deleted from this phone, unless something else you keep has them.",
                comment: "Asks before removing something kept on the phone; the placeholder is its name."),
            isPresented: $isConfirmingRemove
        ) {
            Button(
                String(localized: "Remove", comment: "The button that removes something kept on the phone, after asking."),
                role: .destructive, action: remove)
            Button("Cancel", role: .cancel) {}
        }
    }
}

/// The songs of something kept on this phone, to play on the phone: Play plays them in order,
/// Shuffle at random, and a song plays them from it. The song playing is marked.
private struct KeptRuleView: View {
    // Include running so the song list also reloads when a sync completes with the same count.
    private struct ReloadKey: Equatable {
        let songs: Int?
        let running: Bool
    }

    let ruleID: Int64
    @Environment(AppModel.self) private var model
    @State private var songs: [KeptSong]?

    private var kept: KeptRule? {
        model.syncer.kept.first { $0.id == ruleID }
    }

    var body: some View {
        List {
            if let kept {
                VStack(alignment: .leading, spacing: Metrics.space3) {
                    Text(kept.details(running: model.syncer.status.running))
                        .textStyle(.bodyMedium)
                        .foregroundStyle(kept.isProblem ? Palette.error : Palette.onSurfaceVariant)
                    if let songs, !songs.isEmpty {
                        HStack(spacing: Metrics.space2) {
                            Button {
                                model.playOnPhone(songs, from: 0)
                            } label: {
                                Label("Play", systemImage: "play.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            Button {
                                model.playOnPhone(songs, from: 0, shuffled: true)
                            } label: {
                                Label(
                                    String(
                                        localized: "Shuffle",
                                        comment: "Button: plays, on the phone, the songs of something kept on it, in random order."),
                                    systemImage: "shuffle")
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
                .listRowSeparator(.hidden)
                .listRowBackground(Palette.surface)
            }
            ForEach(Array((songs ?? []).enumerated()), id: \.element.id) { index, song in
                Button {
                    model.playOnPhone(songs ?? [], from: index)
                } label: {
                    MediaRow(
                        title: song.title, meta: [song.artist, song.album].filter { !$0.isEmpty }.joined(separator: " · "),
                        trailing: song.length, playing: model.phonePlayer.playing == song.itemKey
                    ) {
                        SongThumbnail()
                    }
                }
                .buttonStyle(.plain)
                .listRowBackground(Palette.surface)
                .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .surfaceBackground()
        .overlay {
            if kept == nil {
                ContentUnavailableView("No songs", systemImage: "music.note")
            }
        }
        .navigationTitle(kept?.rule.title ?? "")
        .navigationBarTitleDisplayMode(.inline)
        // Read again as syncing progresses or completes.
        .task(id: ReloadKey(songs: kept?.songs, running: model.syncer.status.running)) {
            songs = await model.syncer.songs(ruleID)
        }
    }
}

extension KeptRule {
    var systemImage: String {
        switch rule.kind {
        case .album: "opticaldisc"
        case .artist: "music.mic"
        case .playlist, .smartPlaylist: "music.note.list"
        case .unspecified, .song, .internetNode: "music.note"
        }
    }

    var isProblem: Bool {
        switch result {
        case nil, .synced: false
        default: true
        }
    }

    /// How it stands: how far its download has got, why it didn't sync, or what it keeps and, for
    /// a rule that's updated, when it last was, as of `now`.
    func details(running: Bool, now: Date = Date()) -> String {
        if running, let downloading, !isProblem {
            return String(
                localized: "Downloading \(downloading.done) of \(downloading.total) songs…",
                comment: "Something kept on the phone, while its songs download from Clementine: how many have, of how many there are to download, such as \"Downloading 12 of 140 songs…\".")
        }
        switch result {
        case .needsSetup(let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty
                ? String(
                    localized: "Configure this in Clementine on your computer.",
                    comment: "Fallback status under a kept rule when Clementine needs setup without providing a custom message.")
                : trimmed
        case .gone:
            return String(
                localized: "No longer in Clementine",
                comment: "Something kept on the phone that Clementine doesn't have any more, such as a deleted playlist. Its songs stay on the phone.")
        case .failed:
            return String(
                localized: "Couldn't finish syncing. It tries again when you connect.",
                comment: "Something kept on the phone whose sync was cut short, such as by losing the connection.")
        case nil where songs == 0:
            return running
                ? String(localized: "Preparing…", comment: "Something kept on the phone, while Clementine makes the list of its songs.")
                : String(
                    localized: "Waiting for Clementine",
                    comment: "Something kept on the phone that hasn't synced yet, because Clementine isn't reachable.")
        default:
            let parts: [String?] = [
                rule.refreshPolicy == .never
                    ? String(
                        localized: "Kept as it is",
                        comment: "How often something kept on the phone is updated from Clementine, short: never, so it keeps the songs it has.")
                    : String(
                        localized: "Every time you connect",
                        comment: "How often something kept on the phone is updated from Clementine, short: each time the phone connects to it."),
                rule.refreshPolicy == .never ? nil : rule.lastSynced.map { updated($0, now: now) },
                String(
                    localized: "\(songs) songs, \(formatBytes(bytes))",
                    comment: "How much of something kept is on the phone: the number of songs, and their size, such as \"180 MB\"."),
            ]
            return parts.compactMap { $0 }.joined(separator: " · ")
        }
    }

    /// "Updated 2 hours ago", for a sync at `date` as of `now`.
    private func updated(_ date: Date, now: Date) -> String {
        if now.timeIntervalSince(date) < 60 {
            return String(
                localized: "Updated just now",
                comment: "When something kept on the phone was last updated from Clementine: less than a minute ago.")
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.dateTimeStyle = .named
        let ago = formatter.localizedString(for: date, relativeTo: now)
        return String(
            localized: "Updated \(ago)",
            comment: "When something kept on the phone was last updated from Clementine. The placeholder is a relative time, such as \"2 hours ago\" or \"yesterday\". iOS and Android write it in their own words, so the sentence must read right with it as it is.")
    }
}

private struct JobRow: View {
    let job: DownloadsModel.Job
    let cancel: (() -> Void)?

    var body: some View {
        HStack(spacing: Metrics.space4) {
            IconTile(systemImage: job.systemImage)
            VStack(alignment: .leading, spacing: Metrics.space1) {
                Text(job.title)
                    .textStyle(.bodyLarge)
                    .foregroundStyle(Palette.onSurface)
                    .lineLimit(1)
                Text(job.subtitle)
                    .textStyle(.bodyMedium)
                    .foregroundStyle(Palette.onSurfaceVariant)
                    // Once finished it may be an error, which should be read in full.
                    .lineLimit(job.isFinished ? nil : 1)
                if !job.isFinished {
                    // Show an indeterminate bar until chunk sizes are known, and clamp against
                    // server total-byte rounding.
                    if case .downloading = job.status.state {
                        ProgressView(value: min(max(job.status.progress, 0), 1))
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                    }
                }
                if !job.sizes.isEmpty {
                    Text(job.sizes)
                        .textStyle(.labelMedium)
                        .monospacedDigit()
                        .foregroundStyle(Palette.onSurfaceVariant)
                }
            }
            // Combine only the info stack so VoiceOver doesn't merge the cancel button into row
            // activation.
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            if let cancel {
                Button("Cancel download", systemImage: "xmark", action: cancel)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .frame(width: 44, height: 44)
            }
        }
        .contentShape(.rect)
        .listRowBackground(Palette.surface)
    }
}

/// The songs of a finished download: tap one to play it, or share them.
private struct DownloadedSongs: View {
    let job: DownloadsModel.Job
    @Environment(AppModel.self) private var model
    @State private var previewed: URL?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(Array(job.status.songs.enumerated()), id: \.element.file) { index, song in
                Button {
                    if TestingFeatures.enabled {
                        dismiss()
                        model.playOnPhone(job.status.songs.map(KeptSong.init), from: index)
                    } else {
                        previewed = song.file
                    }
                } label: {
                    MediaRow(title: song.title, meta: song.artist) {
                        SongThumbnail(systemImage: "play.fill")
                    }
                }
                .buttonStyle(.plain)
                .listRowBackground(Palette.surfaceContainerLow)
            }
            .scrollContentBackground(.hidden)
            .overlay {
                if job.status.songs.isEmpty {
                    ContentUnavailableView("No songs", systemImage: "music.note")
                }
            }
            .navigationTitle("Downloaded songs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                        .filledButtonTint()
                }
                ToolbarItem(placement: .topBarLeading) {
                    ShareLink(items: job.status.songs.map(\.file))
                        .disabled(job.status.songs.isEmpty)
                }
            }
            .quickLookPreview($previewed, in: job.status.songs.map(\.file))
        }
        .presentationBackground(Palette.surfaceContainerLow)
    }
}

/// Download the current song, its album, or the playlist.
struct DownloadMenu: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Section("Download") {
            Button("Song", systemImage: "music.note") { model.downloads.downloadCurrent(.currentItem) }
            Button("Album", systemImage: "opticaldisc") { model.downloads.downloadCurrent(.itemAlbum) }
            Button("Playlist", systemImage: "list.bullet") { model.downloads.downloadCurrent(.aplaylist) }
        }
    }
}
