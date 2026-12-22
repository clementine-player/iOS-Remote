import ClementineKit
import SwiftUI

/// Where to add songs.
enum PlaylistTarget: Equatable {
    /// The playlist selected in the queue.
    case selected
    /// This phone's own playlist, which songs tapped play from: see [PhonePlaylist].
    case phone
    case existing(Playlist)
    /// A playlist to create, with this name.
    case new(String)
}

extension AppModel {
    /// The playlist [target] means, creating it first if it's new. Nil if it couldn't be created.
    func playlist(for target: PlaylistTarget) async -> Playlist? {
        switch target {
        case .selected:
            return selectedPlaylist
        case .phone:
            return await phonePlaylistToPlay()
        case .existing(let playlist):
            return playlist
        case .new(let name):
            guard let created = await session.createPlaylist(named: name) else {
                toasts.show("Couldn't create the playlist. Creating playlists needs Clementine 1.4 or later.")
                return nil
            }
            return created
        }
    }

    /// The playlist a tap on this phone plays from, creating it the first time. A Clementine that
    /// can't create playlists plays from the selected one. Nil if it couldn't be created, or if
    /// something else was tapped while it was: only the last tap plays.
    private func phonePlaylistToPlay() async -> Playlist? {
        phoneTaps += 1
        let tap = phoneTaps
        var playlist = phonePlaylist.current(in: session)
        if playlist == nil {
            guard session.canCreatePlaylists else { return nil }
            let creating = creatingPhonePlaylist ?? Task {
                defer { creatingPhonePlaylist = nil }
                let name = String(
                    localized: "Phone",
                    comment: "The name of the playlist the app creates in Clementine, which songs tapped on the phone play from.")
                let created = await self.playlist(for: .new(name))
                if let created {
                    phonePlaylist.remember(created, in: session)
                }
                return created
            }
            creatingPhonePlaylist = creating
            playlist = await creating.value
        }
        guard tap == phoneTaps, session.status.isActive, let playlist else { return nil }
        // The queue shows what's playing, rather than a playlist picked before.
        selectedPlaylistID = nil
        return playlist
    }

    /// Where tapping a song, or Play, puts the songs. Clementine before 1.4 can't create this
    /// phone's playlist, so they go on the selected one, without emptying it.
    func tapTarget(_ action: AddAction) -> (target: PlaylistTarget, action: AddAction) {
        guard settings.songTap == .playFromHere else { return (.selected, action) }
        return session.canCreatePlaylists ? (.phone, action) : (.selected, .playNow)
    }

    /// Says that [count] songs were added to [playlist], unless they're playing from this phone's
    /// playlist, which the player shows.
    func showAdded(_ count: Int, to playlist: Playlist, target: PlaylistTarget) {
        guard target != .phone else { return }
        toasts.show("\(count) songs added to \(playlist.name)")
    }
}

/// "Add to playlist": a tap adds to the playlist selected in the queue; the menu picks another, or a new one.
struct AddToPlaylistMenu: View {
    enum Style {
        /// A button in an opened group's header.
        case header
        /// An icon, in a toolbar.
        case icon
    }

    var style = Style.icon
    let add: (PlaylistTarget) -> Void

    @Environment(AppModel.self) private var model
    @Environment(RemoteSession.self) private var session
    @State private var isNaming = false

    var body: some View {
        Menu {
            let selected = model.selectedPlaylist
            if let selected {
                Button(selected.name, systemImage: "checkmark") { add(.selected) }
            }
            ForEach(session.playlists.filter { $0.id != selected?.id }) { playlist in
                if playlist.id == session.activePlaylistID {
                    Button("\(playlist.name) (playing)", systemImage: "waveform") { add(.existing(playlist)) }
                } else {
                    Button(playlist.name, systemImage: "list.bullet") { add(.existing(playlist)) }
                }
            }
            Divider()
            Button("New playlist…", systemImage: "plus") { isNaming = true }
        } label: {
            Label("Add to playlist", systemImage: "plus")
        } primaryAction: {
            add(.selected)
        }
        .modifier(AddButtonStyle(style: style))
        .accessibilityHint("Adds to the playlist selected in the queue. Touch and hold to pick another.")
        .newPlaylistAlert(isPresented: $isNaming) { name in
            add(.new(name))
        }
    }
}

private struct AddButtonStyle: ViewModifier {
    let style: AddToPlaylistMenu.Style

    func body(content: Content) -> some View {
        switch style {
        case .header:
            content
                .buttonStyle(.bordered)
                .accessibilityIdentifier("addAll")
        case .icon:
            content
        }
    }
}

private struct NewPlaylistAlert: ViewModifier {
    @Binding var isPresented: Bool
    let create: (String) -> Void
    @State private var name = ""

    func body(content: Content) -> some View {
        content.alert("New playlist", isPresented: $isPresented) {
            TextField("Name", text: $name)
            Button("Cancel", role: .cancel) { name = "" }
            Button("Create") {
                let trimmed = name.trimmingCharacters(in: .whitespaces)
                name = ""
                if !trimmed.isEmpty {
                    create(trimmed)
                }
            }
        } message: {
            Text("Clementine creates the playlist and shows it.")
        }
    }
}

extension View {
    /// Asks for a new playlist's name, then calls [create] with it.
    func newPlaylistAlert(isPresented: Binding<Bool>, create: @escaping (String) -> Void) -> some View {
        modifier(NewPlaylistAlert(isPresented: isPresented, create: create))
    }
}
