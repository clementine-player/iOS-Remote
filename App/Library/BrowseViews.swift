import ClementineKit
import SwiftUI

/// The rows of a level of the library or search results. Groups open the level below; songs
/// play, or are added to the playlist, as [SongTap] says. Touching and holding a row offers what
/// else can be done with it. In edit mode, rows are selected instead.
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
    /// Adds the songs of the items to a playlist, doing an action.
    let add: ([BrowseItem], PlaylistTarget, AddAction) -> Void

    @Environment(AppModel.self) private var model
    @AppStorage(SettingKey.songTap) private var songTap = SongTap.playFromHere

    var body: some View {
        if alphabetical, level.kind.isAlphabetical {
            ForEach(sections, id: \.letter) { section in
                Section {
                    rows(section.rows)
                } header: {
                    Text(section.letter)
                        .textStyle(.labelLarge)
                        .foregroundStyle(Palette.primary)
                }
                .sectionIndexLabel(section.letter)
            }
        } else {
            rows(Array(level.items.enumerated()))
        }
    }

    /// The items by their first letter, in letter order; "#" holds those that don't start with one.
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
        let folded = value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        guard let first = folded.first, first.isLetter else { return "#" }
        return String(first).uppercased()
    }

    private func rows(_ rows: [(offset: Int, element: BrowseItem)]) -> some View {
        ForEach(rows, id: \.offset) { index, item in
            Group {
                if isEditing {
                    // Let List handle edit-mode selection via .tag(index); a Button intercepts
                    // row taps.
                    BrowseRow(item: item, icon: icon(item), meta: meta(item))
                } else if item.kind == .song {
                    Button {
                        let songs = playsOn && songTap.takesSongsAfter ? Array(level.items[index...]) : [item]
                        let (target, action) = model.tapTarget(songTap.action)
                        add(songs, target, action)
                    } label: {
                        BrowseRow(item: item, icon: icon(item), meta: meta(item))
                    }
                    .accessibilityHint(songTap.hint(playsOn: playsOn))
                } else if let opens {
                    NavigationLink(value: opens(item)) {
                        BrowseRow(item: item, icon: icon(item), meta: meta(item))
                    }
                } else {
                    NavigationLink(value: item) {
                        BrowseRow(item: item, icon: icon(item), meta: meta(item))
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

/// An item of the library or search results. The song playing is marked, as in the queue.
struct BrowseRow: View {
    let item: BrowseItem
    var icon: UIImage?
    /// The second line, when not the usual.
    var meta: String?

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
                meta: meta ?? item.itemCount.map { String(localized: "\($0) items") } ?? "",
                playing: isPlaying
            ) {
                if let icon {
                    Image(uiImage: icon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 24, height: 24)
                        .frame(width: 40, height: 40)
                        .background(Palette.secondaryContainer, in: .circle)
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

/// The header of an opened group: its name, how many items, and what to do with all of it.
struct BrowseHeader: View {
    let item: BrowseItem
    let count: Int
    let add: (PlaylistTarget, AddAction) -> Void
    var download: (() -> Void)?

    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.space3) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.displayTitle)
                    .textStyle(.headlineSmall)
                    .foregroundStyle(Palette.onSurface)
                    .lineLimit(2)
                    .accessibilityAddTraits(.isHeader)
                Text("\(count) items")
                    .textStyle(.bodyMedium)
                    .foregroundStyle(Palette.onSurfaceVariant)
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

    var systemImage: String {
        switch self {
        case .artist: "person.fill"
        case .album, .year: "opticaldisc"
        case .source, .genre, .song: "music.note"
        }
    }
}
