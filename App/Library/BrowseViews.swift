import ClementineKit
import SwiftUI

/// The rows of a level of the library or search results. Groups open the level below; songs
/// play, or are added to the playlist, as [SongTap] says. Touching and holding a row offers what
/// else can be done with it. In edit mode, rows are selected instead. An artist's songs are under
/// headers for their albums.
struct BrowseRows: View {
    let level: BrowseLevel
    @Binding var selection: Set<Int>
    let isEditing: Bool
    /// A row's icon, when it has its own, such as a search provider's.
    var icon: (BrowseItem) -> UIImage? = { _ in nil }
    /// A row's second line, when not the usual.
    var meta: (BrowseItem) -> String? = { _ in nil }
    /// What a group opens, when not the level below it in the library.
    var opens: ((BrowseItem) -> SearchPage)?
    /// Splits artists, albums and genres into sections by their first letter, with an index.
    var alphabetical = false
    var descending = false
    /// Keeps an item on this phone, for the items it can.
    var keep: ((BrowseItem) -> Void)?
    var canKeep: (BrowseItem) -> Bool = { _ in false }
    /// Whether the songs follow each other, as an album's do, so tapping one can play those after
    /// it too. A search's matches don't.
    var playsOn = true
    /// Downloads the songs of an album or year the songs are under, when they can be.
    var download: ((BrowseItem) -> Void)?
    /// Adds the songs of the items to a playlist, doing an action.
    let add: ([BrowseItem], PlaylistTarget, AddAction) -> Void

    @Environment(AppModel.self) private var model
    @State private var covers = AlbumCovers()
    @AppStorage(SettingKey.songTap) private var songTap = SongTap.playFromHere

    var body: some View {
        if !level.sections.isEmpty {
            let items = Array(level.items.enumerated())
            ForEach(level.sections, id: \.range) { section in
                Section {
                    rows(Array(items[section.range]), in: section)
                } header: {
                    header(of: section)
                }
            }
        } else if alphabetical, level.kind.isAlphabetical {
            let grouped = sections
            let lookahead = level.kind == .artist ? artistLookahead(in: grouped.flatMap(\.rows)) : nil
            ForEach(grouped, id: \.letter) { section in
                Section {
                    rows(section.rows, lookahead: lookahead)
                } header: {
                    Text(section.letter)
                        .textStyle(.labelLarge)
                        .foregroundStyle(Palette.primary)
                }
                .sectionIndexLabel(section.letter)
            }
        } else {
            let indexed = Array(level.items.enumerated())
            let lookahead = level.kind == .artist ? artistLookahead(in: indexed) : nil
            rows(indexed, lookahead: lookahead)
        }
    }

    /// The items by the first letter they're sorted by, in letter order; "#" holds those that don't start with one.
    private var sections: [(letter: String, rows: [(offset: Int, element: BrowseItem)])] {
        let grouped = Dictionary(grouping: level.items.enumerated()) { Self.letter(of: $0.element.value) }
        let letters = grouped.keys.sorted { first, second in
            if first == "#" || second == "#" {
                return (first == "#") != descending
            }
            let order = first.localizedStandardCompare(second) == .orderedAscending
            return descending ? !order : order
        }
        return letters.map { ($0, grouped[$0] ?? []) }
    }

    static func letter(of value: String) -> String {
        let folded = SortName.key(for: value).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        guard let first = folded.first, first.isLetter else { return "#" }
        return String(first).uppercased()
    }

    private func header(of section: BrowseSection) -> some View {
        BrowseSectionHeader(title: section.item.displayTitle) {
            guard section.item.kind == .album else { return nil }
            return await covers.cover(
                of: section.item.value, by: [level.opened?.value ?? "", section.item.artist], in: model)
        } updates: {
            // Without a name, there's no album to have a cover.
            guard section.item.kind == .album, !section.item.value.isEmpty else { return nil }
            let after = level.sections.drop { $0.range.lowerBound <= section.range.lowerBound }.prefix(3)
            return model.covers.covers(of: songURL(section), ahead: after.map(songURL))
        } action: {
            if isEditing {
                let isSelected = selection.isSuperset(of: section.range)
                Button("Select", systemImage: isSelected ? "checkmark.circle.fill" : "circle") {
                    if isSelected {
                        selection.subtract(section.range)
                    } else {
                        selection.formUnion(section.range)
                    }
                }
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            } else {
                Menu("More options", systemImage: "ellipsis") {
                    BrowseAddActions(item: section.item) { add([section.item], $0, $1) }
                    let keep = canKeep(section.item) ? keep : nil
                    if download != nil || keep != nil {
                        Divider()
                    }
                    if let download {
                        Button("Download", systemImage: "arrow.down") { download(section.item) }
                    }
                    if let keep {
                        KeepButton { keep(section.item) }
                    }
                }
            }
        }
    }

    /// A song of [section], which stands for its album.
    private func songURL(_ section: BrowseSection) -> String {
        level.items[section.range.lowerBound].url
    }

    private struct ArtistLookahead {
        let orderedNames: [String]
        let positionByOffset: [Int: Int]

        func ahead(after offset: Int) -> [String] {
            guard let position = positionByOffset[offset] else { return [] }
            let start = position + 1
            guard start < orderedNames.count else { return [] }
            let end = min(start + LibraryArtistImages.lookaheadCount, orderedNames.count)
            return Array(orderedNames[start..<end])
        }
    }

    /// Maps each visible artist row's offset to the next artists in display order for prefetching.
    private func artistLookahead(in orderedRows: [(offset: Int, element: BrowseItem)]) -> ArtistLookahead? {
        guard level.kind == .artist else { return nil }
        var orderedNames: [String] = []
        var positionByOffset: [Int: Int] = [:]
        orderedNames.reserveCapacity(orderedRows.count)
        positionByOffset.reserveCapacity(orderedRows.count)
        for row in orderedRows {
            guard !row.element.isVariousArtists, LibraryArtistImages.isEligible(row.element.value) else { continue }
            positionByOffset[row.offset] = orderedNames.count
            orderedNames.append(row.element.value)
        }
        return ArtistLookahead(orderedNames: orderedNames, positionByOffset: positionByOffset)
    }

    /// A song's row under its album or year.
    @ViewBuilder
    private func row(_ item: BrowseItem, in section: BrowseSection?, ahead: [String] = []) -> some View {
        if let section {
            BrowseSongRow(item: item, section: section.item, artist: level.opened?.value ?? "")
        } else {
            BrowseRow(item: item, icon: icon(item), meta: meta(item), ahead: ahead)
        }
    }

    private func rows(
        _ rows: [(offset: Int, element: BrowseItem)],
        in section: BrowseSection? = nil,
        lookahead: ArtistLookahead? = nil
    ) -> some View {
        ForEach(rows, id: \.offset) { index, item in
            let ahead = lookahead?.ahead(after: index) ?? []
            Group {
                if isEditing {
                    // Let List handle edit-mode selection via .tag(index); a Button intercepts
                    // row taps.
                    row(item, in: section, ahead: ahead)
                } else if item.kind == .song {
                    Button {
                        let songs = playsOn && songTap.takesSongsAfter ? Array(level.items[index...]) : [item]
                        let (target, action) = model.tapTarget(songTap.action)
                        add(songs, target, action)
                    } label: {
                        row(item, in: section, ahead: ahead)
                    }
                    .accessibilityHint(songTap.hint(playsOn: playsOn))
                } else if let opens {
                    NavigationLink(value: opens(item)) {
                        BrowseRow(item: item, icon: icon(item), meta: meta(item), ahead: ahead)
                    }
                } else {
                    NavigationLink(value: item) {
                        BrowseRow(item: item, icon: icon(item), meta: meta(item), ahead: ahead)
                    }
                }
            }
            .buttonStyle(.plain)
            .contextMenu {
                if !isEditing {
                    BrowseAddActions(item: item) { add([item], $0, $1) }
                    if let keep, canKeep(item) {
                        Divider()
                        KeepButton { keep(item) }
                    }
                }
            }
            .listRowBackground(selection.contains(index) ? Palette.secondaryContainer : Palette.surface)
            .listRowSeparator(.hidden)
            .listRowInsets(section == nil ? nil : AlbumSongRow.insets)
            .tag(index)
        }
    }
}

extension SongTap {
    /// What VoiceOver says tapping a song does; [playsOn] if the songs after it can play too.
    func hint(playsOn: Bool) -> LocalizedStringKey {
        switch self {
        case .add: "Adds it to the playlist"
        case .playFromHere, .playFromHereInPlaylist: playsOn ? "Plays it and the songs after it" : "Plays it"
        }
    }
}

/// The covers of albums with songs on this phone, downloaded or kept, which show even if this
/// Clementine can't send its library's ([LibraryCovers]). What's on the phone is listed once, so
/// it's made for each page.
@MainActor
final class AlbumCovers {
    private struct Album: Hashable {
        var title: String
        var artist: String
    }

    private var songs: Task<[Album: KeptSong], Never>?

    /// The cover of the album [title] by any of [artists], if the phone has one of its songs.
    func cover(of title: String, by artists: [String], in model: AppModel) async -> UIImage? {
        guard !title.isEmpty else { return nil }
        let songs = songs ?? Task {
            let onPhone = await model.downloads.savedSongs().map(KeptSong.init) + model.syncer.allSongs()
            return Dictionary(
                onPhone.map { (Album(title: $0.album, artist: $0.artist), $0) }, uniquingKeysWith: { first, _ in first })
        }
        self.songs = songs
        let found = await songs.value
        for artist in artists {
            if let song = found[Album(title: title, artist: artist)] {
                return await Self.cover(of: song)
            }
        }
        return nil
    }

    /// The cover of [song], small, as a header shows it.
    static func cover(of song: KeptSong) async -> UIImage? {
        guard let data = await song.cover() else { return nil }
        return await thumbnail(data)
    }

    static func thumbnail(_ data: Data) async -> UIImage? {
        await UIImage(data: data)?.byPreparingThumbnail(ofSize: CGSize(width: 144, height: 144))
    }
}

/// The header of an album (or year) in an artist's songs, with its cover, if there is one, and a
/// button for all of it.
struct BrowseSectionHeader<Action: View>: View {
    let title: String
    /// Reads the cover on the phone.
    let cover: () async -> UIImage?
    /// The cover in Clementine's library, as it comes.
    var updates: () -> AsyncStream<Data>? = { nil }
    @ViewBuilder let action: Action
    @State private var phoneCover: UIImage?
    @State private var libraryCover: UIImage?

    var body: some View {
        HStack(spacing: Metrics.space3) {
            if let image = libraryCover ?? phoneCover {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 48, height: 48)
                    .clipShape(.rect(cornerRadius: Metrics.shapeSmall))
                    .accessibilityHidden(true)
            }
            Text(title)
                .textStyle(.titleMedium)
                .foregroundStyle(Palette.onSurface)
                .lineLimit(2)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            action
                .labelStyle(.iconOnly)
                .foregroundStyle(Palette.onSurfaceVariant)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
                // Which album it's for.
                .accessibilityHint(Text(verbatim: title))
        }
        .listRowInsets(EdgeInsets(top: Metrics.space2, leading: Metrics.space4, bottom: Metrics.space1, trailing: Metrics.space2))
        .task(id: title) { phoneCover = await cover() }
        .task(id: title) {
            libraryCover = nil
            guard let updates = updates() else { return }
            for await data in updates {
                libraryCover = await AlbumCovers.thumbnail(data)
            }
        }
    }
}

extension View {
    /// While [compact], lets the rows of a list be as small as an [AlbumSongRow], with little space
    /// between albums.
    func albumSongList(_ compact: Bool = true) -> some View {
        transformEnvironment(\.defaultMinListRowHeight) { if compact { $0 = AlbumSongRow.height } }
            .listSectionSpacing(compact ? .custom(0) : .default)
    }
}

/// A song under its album's header: small, as the header says the rest, but still tall enough to
/// tap. It has its number on the album, or a note where that isn't known.
struct AlbumSongRow: View {
    static let height: CGFloat = 40
    /// The rows touch, so a long album fits on the screen.
    static let insets = EdgeInsets(top: 0, leading: Metrics.space4, bottom: 0, trailing: Metrics.space4)

    let title: String
    var meta = ""
    var number: Int?
    var playing = false

    var body: some View {
        HStack(spacing: Metrics.space3) {
            Group {
                if playing {
                    Image(systemName: "waveform")
                        .foregroundStyle(Palette.primary)
                        .symbolEffect(.variableColor.iterative, options: .repeating)
                        .accessibilityLabel("Playing")
                } else if let number {
                    Text(verbatim: String(number))
                        .monospacedDigit()
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: "music.note")
                        .accessibilityHidden(true)
                }
            }
            .textStyle(.bodyMedium)
            .foregroundStyle(Palette.onSurfaceVariant)
            .frame(minWidth: 24)
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .textStyle(.bodyMedium)
                    .fontWeight(playing ? .medium : .regular)
                    .foregroundStyle(playing ? Palette.primary : Palette.onSurface)
                    .lineLimit(1)
                if !meta.isEmpty {
                    Text(meta)
                        .textStyle(.labelMedium)
                        .foregroundStyle(Palette.onSurfaceVariant)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: Self.height)
        .contentShape(.rect)
    }
}

/// A song under its album or year in an artist's songs: its number on the album, and only what
/// the headers don't say already.
private struct BrowseSongRow: View {
    let item: BrowseItem
    let section: BrowseItem
    /// The artist opened.
    let artist: String

    @Environment(RemoteSession.self) private var session

    var body: some View {
        // Numbers from several albums, in a year, would be in no order.
        AlbumSongRow(
            title: item.displayTitle, meta: meta, number: section.kind == .album ? item.track : nil,
            playing: session.song.map(item.matches) ?? false)
    }

    private var meta: String {
        var parts: [String] = []
        if item.artist != artist, !item.artist.isEmpty {
            parts.append(item.artist)
        }
        if section.kind != .album, !item.album.isEmpty {
            parts.append(item.album)
        }
        return parts.joined(separator: " / ")
    }
}

/// A circular artist photo from Clementine's library, falling back smoothly to an [IconTile]
/// (`person.fill` by default) when unavailable, for Various artists, or against older servers.
struct ArtistAvatar: View {
    let artist: String
    var isVariousArtists = false
    var ahead: [String] = []
    var size: CGFloat = 40
    var fallbackImage: String = ItemKind.artist.systemImage

    @Environment(AppModel.self) private var model
    @State private var loadedArtist: String?
    @State private var image: UIImage?

    private var displayed: UIImage? {
        if loadedArtist == artist, let image {
            return image
        }
        guard !isVariousArtists, model.artistImages.isSupported,
            let data = model.artistImages.cachedData(of: artist)
        else { return nil }
        return ArtCache.shared.cachedImage(for: data)
    }

    var body: some View {
        let avatar = displayed
        ZStack {
            IconTile(systemImage: fallbackImage, size: size)
            if let avatar {
                Image(uiImage: avatar)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(.circle)
                    .transition(.opacity)
            }
        }
        .frame(width: size, height: size)
        .animation(.easeInOut(duration: 0.25), value: avatar != nil)
        .accessibilityHidden(true)
        .task(id: TaskKey(artist: artist, isVariousArtists: isVariousArtists, connectionID: model.artistImages.connectionID)) {
            if loadedArtist != artist {
                image = nil
                loadedArtist = artist
            }
            guard !isVariousArtists, model.artistImages.isSupported,
                LibraryArtistImages.isEligible(artist)
            else {
                image = nil
                return
            }
            for await data in model.artistImages.images(of: artist, ahead: ahead) {
                if let data {
                    image = await Self.decode(data)
                } else {
                    image = nil
                }
            }
        }
    }

    private struct TaskKey: Equatable {
        let artist: String
        let isVariousArtists: Bool
        let connectionID: Int
    }

    private static func decode(_ data: Data) async -> UIImage? {
        if let cached = ArtCache.shared.cachedImage(for: data) {
            return cached
        }
        guard let decoded = await UIImage(data: data)?.byPreparingForDisplay() else { return nil }
        ArtCache.shared.store(decoded, for: data)
        return decoded
    }
}

/// An item of the library or search results. The song playing is marked, as in the queue.
struct BrowseRow: View {
    let item: BrowseItem
    var icon: UIImage?
    /// The second line, when not the usual.
    var meta: String?
    /// Upcoming artist names to prefetch alongside this row.
    var ahead: [String] = []

    @Environment(RemoteSession.self) private var session

    private var isPlaying: Bool {
        session.song.map(item.matches) ?? false
    }

    var body: some View {
        if item.kind == .song, icon == nil {
            MediaRow(title: item.displayTitle, meta: meta ?? item.songMeta, playing: isPlaying) {
                SongThumbnail()
            }
        } else {
            MediaRow(
                title: item.displayTitle,
                meta: meta ?? item.countMeta,
                playing: isPlaying
            ) {
                if let icon {
                    Image(uiImage: icon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 24, height: 24)
                        .frame(width: 40, height: 40)
                        .background(Palette.secondaryContainer, in: .circle)
                } else if item.kind == .artist {
                    ArtistAvatar(artist: item.value, isVariousArtists: item.isVariousArtists, ahead: ahead)
                } else {
                    IconTile(systemImage: item.kind.systemImage)
                }
            }
        }
    }
}

/// Keeps something on this phone.
struct KeepButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(
                String(localized: "Keep on this phone", comment: "Saves the music on the phone and keeps it up to date."),
                systemImage: "iphone")
        }
    }
}

/// Keep on this phone, in a sheet: how to keep [title] up to date, starting at the policy given,
/// then the button that keeps it ([keep]).
struct KeepSheet: View {
    /// The ways to keep something up to date that the sheet offers, for now.
    private static let choices: [RefreshPolicy] = [.never, .onConnect]

    let title: String
    let keep: (RefreshPolicy) -> Void
    @State private var chosen: RefreshPolicy
    @Environment(\.dismiss) private var dismiss

    init(title: String, refreshPolicy: RefreshPolicy, keep: @escaping (RefreshPolicy) -> Void) {
        self.title = title
        self.keep = keep
        _chosen = State(initialValue: refreshPolicy)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(selection: $chosen) {
                        ForEach(Self.choices, id: \.self) { policy in
                            choice(policy).tag(policy)
                        }
                    } label: {
                        Text("Update it", comment: "Heading in the Keep on this phone sheet, over how often what's kept is updated from Clementine.")
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    .accessibilityIdentifier("keepRefresh")
                } header: {
                    Text("Update it", comment: "Heading in the Keep on this phone sheet, over how often what's kept is updated from Clementine.")
                }
            }
            .navigationTitle(
                String(localized: "Keep on this phone", comment: "Saves the music on the phone and keeps it up to date."))
            .navigationSubtitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    keep(chosen)
                    dismiss()
                } label: {
                    Text("Keep on this phone", comment: "Saves the music on the phone and keeps it up to date.")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .filledButtonTint()
                .controlSize(.large)
                .padding(Metrics.space4)
                .accessibilityIdentifier("keepConfirm")
            }
        }
        .presentationDetents([.medium, .large])
    }

    @ViewBuilder
    private func choice(_ policy: RefreshPolicy) -> some View {
        if policy == .never {
            VStack(alignment: .leading) {
                Text("Never", comment: "A choice under Update it: what's kept is never updated from Clementine.")
                Text("Keep the songs it has now", comment: "Under Never, in the Keep on this phone sheet.")
                    .font(.subheadline)
                    .foregroundStyle(Palette.onSurfaceVariant)
            }
        } else {
            Text(
                "Every time I connect",
                comment: "A choice under Update it: what's kept is updated each time the phone connects to Clementine.")
        }
    }
}

/// What can be done with an item of the library or search results, as Clementine's own library
/// offers.
struct BrowseAddActions: View {
    let item: BrowseItem
    let add: (PlaylistTarget, AddAction) -> Void

    @Environment(RemoteSession.self) private var session

    var body: some View {
        Button("Play now", systemImage: "play.fill") { add(.selected, .playNow) }
        if session.canEnqueueNext {
            Button("Play next", systemImage: "text.line.first.and.arrowtriangle.forward") { add(.selected, .playNext) }
        }
        Button("Add to queue", systemImage: "text.line.last.and.arrowtriangle.forward") { add(.selected, .queue) }
        Divider()
        Button("Add to playlist", systemImage: "plus") { add(.selected, .append) }
        Button("Replace playlist", systemImage: "arrow.triangle.2.circlepath") { add(.selected, .replace) }
        Button("Open in new playlist", systemImage: "rectangle.stack.badge.plus") {
            add(.new(item.displayTitle), .append)
        }
    }
}

/// The header of an opened group: its name, what's in it, and what to do with all of it.
struct BrowseHeader: View {
    let item: BrowseItem
    /// What it opened to.
    let level: BrowseLevel
    let add: (PlaylistTarget, AddAction) -> Void
    var download: (() -> Void)?

    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.space3) {
            HStack(spacing: Metrics.space4) {
                if item.kind == .artist, !item.isVariousArtists, LibraryArtistImages.isEligible(item.value) {
                    ArtistAvatar(artist: item.value, size: 56)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.displayTitle)
                        .textStyle(.headlineSmall)
                        .foregroundStyle(Palette.onSurface)
                        .lineLimit(2)
                        .accessibilityAddTraits(.isHeader)
                    Text(level.kind.counted(level.items.count))
                        .textStyle(.bodyMedium)
                        .foregroundStyle(Palette.onSurfaceVariant)
                }
            }
            HStack(spacing: Metrics.space2) {
                Button("Play", systemImage: "play.fill") {
                    let (target, action) = model.tapTarget(model.settings.songTap.playAllAction)
                    add(target, action)
                }
                .labelStyle(FilledLabelStyle())
                .buttonStyle(.borderedProminent)
                .filledButtonTint()
                .accessibilityIdentifier("playAll")
                AddToPlaylistMenu(style: .header) { add($0, .append) }
                if let download {
                    Button("Download", systemImage: "arrow.down", action: download)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("downloadAll")
                }
            }
            .controlSize(.regular)
        }
        .padding(.vertical, Metrics.space2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .listRowBackground(Palette.surface)
        .listRowSeparator(.hidden)
    }
}

extension BrowseItem {
    /// The item's name, "Unknown" when there's none; years come with their album.
    var displayTitle: String {
        if value.isEmpty {
            return String(localized: "Unknown")
        }
        if isVariousArtists {
            return String(localized: "Various artists",
                          comment: "In the library, the artist that albums by several artists (compilations) are listed under, as Clementine lists them.")
        }
        if kind == .year, !album.isEmpty {
            return "\(value) - \(album)"
        }
        return value
    }

    /// A group's second line: how many songs, albums… it opens to.
    var countMeta: String {
        guard let itemCount, let itemKind else { return "" }
        return itemKind.counted(itemCount)
    }

    /// A song's artist and album.
    var songMeta: String {
        let unknown = String(localized: "Unknown")
        return "\(artist.isEmpty ? unknown : artist) / \(album.isEmpty ? unknown : album)"
    }
}

extension ItemKind {
    /// Whether items of this kind are named, and so listed by letter.
    var isAlphabetical: Bool {
        self == .artist || self == .album || self == .genre
    }

    /// [count] items of this kind, such as "3 albums".
    func counted(_ count: Int) -> String {
        switch self {
        case .song: String(localized: "\(count) songs")
        case .album: String(localized: "\(count) albums")
        case .artist:
            String(localized: "\(count) artists",
                   comment: "In the library, how many artists a genre has. The placeholder is the number.")
        case .year:
            String(localized: "\(count) years",
                   comment: "In the library grouped by artist and year, how many different years the albums under Various artists are from. The placeholder is the number.")
        case .genre, .source: String(localized: "\(count) items")
        }
    }

    var systemImage: String {
        switch self {
        case .artist: "person.fill"
        case .album, .year: "opticaldisc"
        case .source, .genre, .song: "music.note"
        }
    }
}
