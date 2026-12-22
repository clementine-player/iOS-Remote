import Foundation
import Testing
@testable import ClementineKit

@MainActor
struct PhonePlaylistTests {
    private let session = RemoteSession()
    private let settings = Settings(suiteName: UUID().uuidString)

    private func connect(_ phone: PhonePlaylist, serverID: String = "studio") {
        receive(RemoteMessage(.info) { $0.responseClementineInfo.serverID = serverID }, phone)
    }

    private func show(_ playlists: [(id: Int32, name: String)], _ phone: PhonePlaylist, closed: Set<Int32> = []) {
        receive(RemoteMessage(.playlists) {
            $0.responsePlaylists.playlist = playlists.map { entry in
                var playlist = Pb_Remote_Playlist()
                playlist.id = entry.id
                playlist.name = entry.name
                playlist.closed = closed.contains(entry.id)
                return playlist
            }
        }, phone)
    }

    private func receive(_ message: RemoteMessage, _ phone: PhonePlaylist) {
        session.apply(message)
        phone.handle(message, in: session)
    }

    /// A phone whose playlist is 5, "Phone", in the Clementine connected.
    private func remembered() -> PhonePlaylist {
        let phone = PhonePlaylist(settings: settings)
        connect(phone)
        show([(1, "Playlist 1"), (5, "Phone")], phone)
        phone.remember(Playlist(id: 5, name: "Phone"), in: session)
        return phone
    }

    @Test func isRememberedAfterTheAppRestarts() {
        _ = remembered()
        let phone = PhonePlaylist(settings: settings)
        connect(phone)
        show([(1, "Playlist 1"), (5, "Phone")], phone)
        #expect(phone.current(in: session)?.id == 5)
    }

    @Test func isntAnotherPhonesOfTheSameName() {
        let phone = PhonePlaylist(settings: settings)
        connect(phone)
        show([(5, "Phone")], phone)
        #expect(phone.current(in: session) == nil)
    }

    @Test func isntAnotherClementines() {
        let phone = remembered()
        connect(phone, serverID: "laptop")
        show([(5, "Phone")], phone)
        #expect(phone.current(in: session) == nil)
        connect(phone)
        show([(5, "Phone")], phone)
        #expect(phone.current(in: session)?.id == 5)
    }

    @Test func followsARenameWhileConnected() {
        let phone = remembered()
        show([(5, "Kitchen")], phone)
        #expect(phone.current(in: session)?.name == "Kitchen")
        connect(phone)
        show([(5, "Kitchen")], phone)
        #expect(phone.current(in: session)?.id == 5)
    }

    /// Clementine gives a closed playlist's id to the next one, which mustn't be emptied.
    @Test func isntAPlaylistThatTookItsIDWhileAway() {
        let phone = remembered()
        connect(phone)
        show([(5, "Wedding")], phone)
        #expect(phone.current(in: session) == nil)
    }

    @Test func isntAPlaylistThatTookItsIDWhileConnected() {
        let phone = remembered()
        show([(1, "Playlist 1")], phone)
        show([(1, "Playlist 1"), (5, "Wedding")], phone)
        #expect(phone.current(in: session) == nil)
    }

    @Test func isntAClosedPlaylist() {
        let phone = remembered()
        show([(5, "Phone")], phone, closed: [5])
        #expect(phone.current(in: session) == nil)
    }

    @Test func whatATapDoes() {
        #expect(settings.songTap == .playFromHere)
        #expect(SongTap.playFromHere.action == .replace)
        #expect(SongTap.playFromHereInPlaylist.action == .playNow)
        #expect(SongTap.add.action == .playIfStopped)
        #expect(SongTap.allCases.map(\.takesSongsAfter) == [true, true, false])
        // Play on an album always plays, but only empties the phone's own playlist.
        #expect(SongTap.allCases.map(\.playAllAction) == [.replace, .playNow, .playNow])

        settings.store.set("current", forKey: SettingKey.songTap)
        #expect(settings.songTap == .playFromHereInPlaylist)
        settings.store.set("nonsense", forKey: SettingKey.songTap)
        #expect(settings.songTap == .playFromHere)
    }
}
