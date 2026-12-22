import Foundation

/// The playlist in Clementine that songs tapped on this phone play from, remembered per Clementine.
/// Each tap replaces what's in it, so nothing else may be mistaken for it: Clementine can give a
/// closed playlist's id to the next one created, and another Clementine can answer at the same
/// address. So it's only this phone's while it has the name it was last known by. Renaming it is
/// followed while connected; renamed while the phone was away, it's left alone, and another is made.
@MainActor
public final class PhonePlaylist {
    private let settings: Settings
    /// The playlist's id, once it's been seen on this connection.
    private var seen: Int32?

    public init(settings: Settings) {
        self.settings = settings
    }

    /// Follows Clementine's messages, already applied to [session].
    public func handle(_ message: RemoteMessage, in session: RemoteSession) {
        switch message.type {
        case .info:
            // A new connection: what happened to the playlist meanwhile isn't known.
            seen = nil
        case .playlists:
            _ = current(in: session)
        default:
            break
        }
    }

    /// This phone's playlist in the Clementine [session] is connected to; nil if there's none, or
    /// it's been closed.
    public func current(in session: RemoteSession) -> Playlist? {
        let key = key(for: session)
        guard let saved = settings.phonePlaylists[key].flatMap(Saved.init) else { return nil }
        guard let playlist = session.playlists.first(where: { $0.id == saved.id }), !playlist.isClosed,
              playlist.name == saved.name || seen == saved.id else {
            seen = nil
            settings.phonePlaylists[key] = nil
            return nil
        }
        remember(playlist, in: session)
        return playlist
    }

    /// Makes [playlist], just created for it, this phone's.
    public func remember(_ playlist: Playlist, in session: RemoteSession) {
        seen = playlist.id
        settings.phonePlaylists[key(for: session)] = Saved(id: playlist.id, name: playlist.name).text
    }

    /// What the connected Clementine is remembered by: its own id, which outlives a change of
    /// address, or for one that doesn't say, its address.
    private func key(for session: RemoteSession) -> String {
        session.syncing.serverID.isEmpty ? session.endpoint?.host ?? "" : session.syncing.serverID
    }

    /// A playlist's id and name, as "id name".
    private struct Saved {
        let id: Int32
        let name: String

        init(id: Int32, name: String) {
            self.id = id
            self.name = name
        }

        init?(_ text: String) {
            let parts = text.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, let id = Int32(parts[0]) else { return nil }
            self.init(id: id, name: String(parts[1]))
        }

        var text: String { "\(id) \(name)" }
    }
}
