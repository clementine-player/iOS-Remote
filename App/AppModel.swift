import AVFoundation
import BackgroundTasks
import ClementineKit
import SwiftUI

/// The app's shared state: the session with Clementine, and what the screens share.
@MainActor
@Observable
final class AppModel {
    /// The app's model, for Shortcuts actions that run in the app.
    static weak var shared: AppModel?

    enum Tab: Hashable {
        case queue, library, internet, search, downloads
    }

    let session: RemoteSession
    let settings = Settings()
    let toasts = ToastCenter()
    let network = NetworkMonitor()
    private let sharedState = SharedStateWriter()
    @ObservationIgnored private(set) var library: LibraryModel!
    @ObservationIgnored private(set) var search: SearchModel!
    @ObservationIgnored private(set) var downloads: DownloadsModel!
    /// This phone as somewhere Clementine can play (remote streaming).
    let renderer: Renderer
    /// Clementine's internet services.
    let internet: InternetBrowser
    /// The covers of the albums in Clementine's library.
    let covers: LibraryCovers
    /// The images of the artists in Clementine's library.
    let artistImages: LibraryArtistImages
    /// Syncs songs from Clementine to the phone, while connected to it.
    let syncer: Syncer
    /// Tells Clementine where to push to this phone.
    let pushes: PushRegistrar
    /// Plays the songs kept on this phone, without Clementine.
    let phonePlayer = PhonePlayer()
    @ObservationIgnored private var nowPlaying: NowPlaying?
    /// The Apple Watch app's way to Clementine.
    @ObservationIgnored private var watch: WatchLink?
    @ObservationIgnored private var scenePhase = ScenePhase.active
    /// The smart playlists being put on the playlist, by source id, with what was asked.
    @ObservationIgnored private var smartPlaylistAdds: [String: BrowseAddAction] = [:]
    /// The playlist songs tapped on this phone play from.
    @ObservationIgnored let phonePlaylist = PhonePlaylist(settings: Settings())
    /// How many times something has been tapped to play from it, so only the last plays.
    @ObservationIgnored var phoneTaps = 0
    @ObservationIgnored var creatingPhonePlaylist: Task<Playlist?, Never>?
    @ObservationIgnored private let routeObserver = RouteObserverBag()

    var selectedTab = Tab.queue
    /// The playlist picked in the queue, if any.
    var selectedPlaylistID: Int32?
    var isPlayerPresented = false
    /// The screen in select mode, if any, whose bar takes the mini player's place.
    var selectingScreen: UUID?
    var isConnectionSheetPresented = false
    var isOutputSheetPresented = false
    var isPlayFromSheetPresented = false

    /// Where the app plays from: Clementine, or the songs kept on this phone.
    enum PlayFrom {
        case clementine, phone
    }

    /// Where the app plays from: this phone from when it starts playing there until Play from
    /// switches back to Clementine, or Clementine starts playing.
    private(set) var playFrom = PlayFrom.clementine

    /// Why connecting failed, to explain on the connect screen.
    var connectProblem: ConnectProblem?

    /// A question or message about pairing, shown over the connect screen.
    var pairingPrompt: PairingPrompt?

    /// Whether pairing with a Clementine is under way.
    var isPairing: Bool { pairingTarget != nil }

    /// The Clementine currently being paired with, so the connect screen shows progress on its row.
    private(set) var pairingTarget: ConnectProgressTarget?

    /// Incremented whenever this model adds or forgets a pairing, so the connect screen refreshes
    /// its paired badges without reading the Keychain on every render.
    private(set) var pairingsVersion = 0

    /// The Clementine currently being connected to or paired with, if any.
    var connectProgress: ConnectProgressTarget? {
        if session.status.isConnecting, let endpoint = session.endpoint {
            let name = session.hostName.isEmpty ? nil : session.hostName
            return ConnectProgressTarget(
                endpoint: endpoint,
                name: name,
                stage: session.status == .downloadingData ? .downloadingData : .connecting)
        }
        return pairingTarget
    }

    /// The device secrets this phone holds, one per Clementine it paired with.
    let pairingStore = PairingStore()

    @ObservationIgnored private var pairingTask: Task<Void, Never>?

    /// Whether the app plays what's on this phone without Clementine, which it isn't connected to:
    /// chosen on the connect screen, or from the app's icon.
    var isWithoutClementine = false

    /// Whether connecting automatically is over for this launch: tried already, or something else
    /// done first.
    private(set) var isAutoConnectOver = false

    /// While connecting automatically, the Clementine being connected to, to look for on the
    /// network if its saved address doesn't work; and after losing the connection to a paired
    /// Clementine, that one, to connect to again if it turns up at another address.
    private var autoConnectTarget: AutoConnectTarget?

    init() {
        KeychainPairingStorage().moveToSharedGroup()
        let session = RemoteSession()
        self.session = session
        renderer = Renderer(
            playback: AVPlayback(
                // Use AppModel.shared because `self` isn't fully initialized yet (nowPlaying/watch
                // come later), and route session changes through the central coordinator.
                onActivateAudio: { AppModel.shared?.activatePlaybackSession(for: .clementine) },
                onDeactivateAudio: { AppModel.shared?.deactivateAudioSessionIfIdle() }),
            // Prefer the active TCP socket's resolved IP so AVPlayer HTTP requests hit the same
            // IP family; Clementine's MediaHttpServer rejects mismatched peer IPs with 403.
            server: { session.connectedEndpoint ?? session.endpoint }
        ) { session.send($0) }
        internet = InternetBrowser { session.send($0) }
        covers = LibraryCovers(folder: .cachesDirectory.appending(path: "covers")) { session.send($0) }
        artistImages = LibraryArtistImages(folder: .cachesDirectory.appending(path: "artist-images")) { session.send($0) }
        syncer = Syncer(
            session: session, store: TestingFeatures.enabled ? Self.openSyncStore() : nil, folder: Self.syncedFolder)
        pushes = PushRegistrar(session: session)
        // What's kept shows before connecting, for the Clementine last connected.
        syncer.refresh()
        library = LibraryModel(model: self)
        search = SearchModel(model: self)
        downloads = DownloadsModel(model: self)
        let nowPlaying = NowPlaying(model: self)
        self.nowPlaying = nowPlaying
        renderer.onUpdate = { nowPlaying.update() }
        phonePlayer.onUpdate = { nowPlaying.update() }
        phonePlayer.onActivateAudio = { [weak self] in self?.activatePlaybackSession(for: .phone) }
        syncer.networkAllows = { [network] in network.allows($0) }
        session.addObserver { [weak self, renderer, internet, covers, artistImages] message in
            renderer.handle(message)
            internet.handle(message)
            covers.handle(message)
            artistImages.handle(message)
            if let self {
                phonePlaylist.handle(message, in: self.session)
            }
            if message.type == .smartPlaylistAddResult {
                self?.smartPlaylistAdded(message.responseSmartPlaylistAdd)
            }
            // Clementine started playing, such as a song from the library: the app plays from it
            // again, pausing this phone, so the player controls what's playing.
            if message.type == .play {
                self?.play(from: .clementine)
            }
            // The cover comes with the song, which can arrive after the item it's for.
            if message.type == .currentMetainfo {
                nowPlaying.update()
            }
        }
        internet.onAdded = { [weak self] action, result in
            self?.showAdded(action, result: result)
        }
        watch = WatchLink(model: self)
        routeObserver.set(
            NotificationCenter.default.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: AVAudioSession.sharedInstance(),
                queue: .main
            ) { [weak self] notification in
                // Pause both remote streaming and local playback when headphones or Bluetooth
                // disconnect so audio doesn't continue out of the speaker.
                let reason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                    .flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
                guard reason == .oldDeviceUnavailable else { return }
                MainActor.assumeIsolated {
                    self?.handleRouteUnavailable()
                }
            }
        )
    }

    /// Whether Downloads is On this phone, with the music kept on the phone: when Clementine syncs
    /// songs to it, or something is kept already.
    var isOnThisPhone: Bool {
        session.syncing.supported || !syncer.kept.isEmpty
    }

    /// How many songs are on this phone to play without Clementine, downloaded or kept; 0 without
    /// testing features, until playing on this phone is released.
    var songsOnPhone: Int {
        guard TestingFeatures.enabled else { return 0 }
        return (downloads.onPhone?.count ?? 0) + syncer.kept.reduce(0) { $0 + $1.songs }
    }

    /// Plays what's on this phone without Clementine: stops connecting, if it is, and opens On
    /// this phone. Connected already, it opens On this phone, to play from it.
    func playWithoutClementine() {
        stopAutoConnecting()
        cancelPairing()
        connectProblem = nil
        selectedTab = .downloads
        isPlayerPresented = false
        guard !session.status.isActive else { return }
        if session.status.isConnecting {
            session.disconnect()
        }
        isWithoutClementine = true
    }

    /// Connects to the Clementine last connected to, from playing what's on this phone without it.
    func connectFromPhone() {
        isWithoutClementine = false
        let name = settings.lastServerName
        // Pass saved lastPort so non-default ports are preserved when reconnecting from offline mode.
        connect(host: settings.lastHost, port: settings.lastPort, name: name.isEmpty ? nil : name)
    }

    /// Offers Play on this phone on the app's icon while there's something to play.
    func updateShortcuts() {
        UIApplication.shared.shortcutItems = songsOnPhone > 0
            ? [UIApplicationShortcutItem(
                type: Self.playOnPhoneShortcut,
                localizedTitle: String(
                    localized: "Play on this phone",
                    comment: "A button in the dialog when connecting fails, and a shortcut on the app's icon: play the music saved on the phone instead of connecting."),
                localizedSubtitle: nil,
                icon: UIApplicationShortcutIcon(systemImageName: "iphone"))]
            : []
    }

    /// The app's icon's shortcut that plays what's on this phone.
    static let playOnPhoneShortcut = "playOnPhone"

    /// Keeps [rules] on this phone, and says so, naming what's kept: [title].
    func keep(_ rules: [SyncRule], title: String) {
        guard !rules.isEmpty else { return }
        syncer.keep(rules)
        toasts.show(LocalizedStringResource(
            "Keeping \(title) on this phone",
            comment: "Shown for a moment after choosing Keep on this phone; the placeholder is an album, an artist or a playlist."))
    }

    /// What the player and the mini player show and control: songs kept on this phone while the
    /// app plays from there, and they play or are paused there; otherwise Clementine.
    var playback: any PlayerSource {
        isPlayingFromPhone ? PhonePlayerSource(player: phonePlayer) : session
    }

    /// Whether the app plays from this phone, with a song playing or paused there.
    var isPlayingFromPhone: Bool {
        playFrom == .phone && phonePlayer.song != nil
    }

    /// Whether Play from has a choice: Clementine is connected, and a song plays or is paused on
    /// this phone.
    var canChoosePlayFrom: Bool {
        session.status == .connected && phonePlayer.song != nil
    }

    /// Plays [songs] kept on this phone from the one at [index], or all of them at random. Pauses
    /// Clementine, so only one plays.
    func playOnPhone(_ songs: [KeptSong], from index: Int, shuffled: Bool = false) {
        pauseClementine()
        playFrom = .phone
        phonePlayer.play(songs, from: index, shuffled: shuffled)
    }

    /// Switches where the app plays from, pausing the one it leaves; the other stays paused until
    /// it's played. This phone only when a song plays or is paused there.
    func play(from place: PlayFrom) {
        guard place != playFrom, place == .clementine || phonePlayer.song != nil else { return }
        switch place {
        case .phone: pauseClementine()
        case .clementine: phonePlayer.pause()
        }
        playFrom = place
        nowPlaying?.update()
    }

    private func pauseClementine() {
        if session.playState == .playing {
            session.pause()
        }
    }

    /// Coordinates the single shared `AVAudioSession` between remote streaming (`Renderer`),
    /// local phone playback (`PhonePlayer`), and physical volume-button interception.
    var volumeButtonsShouldBeActive: Bool {
        volumeButtonsShouldBeActive(enabled: settings.volumeButtons, scenePhase: scenePhase)
    }

    /// Takes `enabled` and `scenePhase` explicitly so `VolumeButtonsView` participates in SwiftUI
    /// updates, and yields hardware buttons to iOS whenever audio plays on this phone.
    func volumeButtonsShouldBeActive(enabled: Bool, scenePhase: ScenePhase) -> Bool {
        enabled && scenePhase == .active && session.status.isActive
            && !session.isPlayingHere && !isPlayingFromPhone
            && renderer.item == nil && !phonePlayer.isPlaying
    }

    func activatePlaybackSession(for source: PlayFrom) {
        // Pause the competing local audio owner before claiming the shared `.playback` session.
        if source == .clementine {
            if phonePlayer.isPlaying {
                phonePlayer.pause()
            }
            if playFrom != .clementine {
                playFrom = .clementine
                nowPlaying?.update()
            }
        } else if source == .phone {
            pauseClementine()
            renderer.pauseLocally()
        }
        let audio = AVAudioSession.sharedInstance()
        try? audio.setCategory(.playback, mode: .default, policy: .longFormAudio)
        try? audio.setActive(true)
    }

    func activateVolumeButtonSession() -> Bool {
        // Never downgrade an active `.playback` session to `.ambient`, which would let the mute
        // switch or screen lock silence audio playing on this phone.
        guard renderer.item == nil, !phonePlayer.isPlaying else { return false }
        let audio = AVAudioSession.sharedInstance()
        do {
            try audio.setCategory(.ambient, options: [.mixWithOthers])
            try audio.setActive(true)
            return true
        } catch {
            return false
        }
    }

    func deactivateAudioSessionIfIdle(includingVolumeButtons: Bool = false) {
        // Keep the session active if another owner (`PhonePlayer`, `Renderer`, or active
        // volume-button monitoring) still relies on it.
        guard renderer.item == nil, !phonePlayer.isPlaying else { return }
        if !includingVolumeButtons, volumeButtonsShouldBeActive {
            // Downgrade back to mixable .ambient when volume buttons remain the sole owner.
            _ = activateVolumeButtonSession()
            return
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    private func handleRouteUnavailable() {
        renderer.pauseLocally()
        phonePlayer.pause()
    }

    /// Where synced songs go: beside the downloaded ones, so the Files app shows them too.
    static let syncedFolder = URL.documentsDirectory.appending(path: "Clementine/Synced", directoryHint: .isDirectory)

    /// The synced songs and their rules, in the app's own files; nil if it can't be opened.
    private static func openSyncStore() -> SyncStore? {
        let folder = URL.applicationSupportDirectory
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try? SyncStore(url: folder.appending(path: "sync.sqlite"))
    }

    /// Says how putting internet service nodes on the playlist went, where the player doesn't show it.
    /// Puts [smartPlaylist] on the playlist playing, doing [action], as Clementine does with a smart
    /// playlist double-clicked in its library: a dynamic one makes the playlist dynamic. Clementine
    /// can't queue one, so that just adds it.
    func play(smartPlaylist: Pb_Remote_SmartPlaylist, action: AddAction) {
        let add: BrowseAddAction =
            switch action {
            case .playNow: .playNow
            case .playIfStopped: session.playState == .playing ? .append : .playNow
            case .playNext: .playNext
            case .replace: .replace
            case .append, .queue: .append
            }
        smartPlaylistAdds[smartPlaylist.id] = add
        session.send(Messages.addSmartPlaylist(smartPlaylist.id, action: add))
    }

    private func smartPlaylistAdded(_ response: Pb_Remote_ResponseSmartPlaylistAdd) {
        guard let action = smartPlaylistAdds.removeValue(forKey: response.smartPlaylistID) else { return }
        showAdded(action, result: response.result)
    }

    private func showAdded(_ action: BrowseAddAction, result: BrowseAddResult) {
        switch result {
        case .added:
            switch action {
            case .append, .unspecified:
                toasts.show("Added to the playlist")
            case .playNext:
                toasts.show("Playing next")
            case .playNow, .replace:
                break
            }
        case .gone:
            toasts.show("That's no longer in Clementine")
        case .notPlayable, .unspecified:
            toasts.show("Clementine can't add that to the playlist")
        }
    }

    /// What to offer Clementine when connecting, so it can play here; nil when that's turned off.
    private var rendererCapabilities: RendererCapabilities? {
        guard settings.renderer else { return nil }
        return Renderer.capabilities(id: settings.rendererID, name: UIDevice.current.name)
    }

    /// Connects to [host], remembering it and [name], Clementine's name on the network if it was
    /// found there.
    func connect(host: String, port: UInt16? = nil, name: String? = nil) {
        let host = host.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { return }
        settings.remember(host: host, name: name, port: port)
        stopAutoConnecting()
        connectProblem = nil
        session.connect(
            to: Endpoint(host: host, port: port ?? settings.port), name: name, authCode: settings.lastAuthCode,
            renderer: rendererCapabilities)
    }

    /// With "Connect automatically" on, connects to the Clementine last connected to, once per
    /// launch: at its saved address straight away, as that's quickest when the address hasn't
    /// changed. If it can't be reached there, it's looked for on the network instead
    /// ([autoConnect(among:)]): by the tag of its server id if this phone is paired with it, or
    /// by name if it was picked from the network.
    func autoConnect() {
        guard settings.autoConnect, !isAutoConnectOver, !settings.lastHost.isEmpty,
              session.status == .disconnected else { return }
        let name = settings.lastServerName.isEmpty ? nil : settings.lastServerName
        let host = settings.lastHost.trimmingCharacters(in: .whitespaces)
        let serverID = pairingStore.pairing(at: Endpoint(host: host, port: settings.lastPort ?? settings.port))?.serverID
        connect(host: host, port: settings.lastPort, name: name)
        if name != nil || serverID != nil {
            autoConnectTarget = AutoConnectTarget(name: name, serverID: serverID)
        }
    }

    /// While connecting automatically, connects to the Clementine being connected to if it's
    /// among [servers] at another address: once its saved address has failed, or straight away
    /// rather than waiting for the saved address to time out.
    func autoConnect(among servers: [DiscoveredServer]) {
        guard let target = autoConnectTarget, let server = servers.first(where: target.matches) else { return }
        switch session.status {
        case .disconnected:
            // Only when the saved address couldn't be reached, or what answered there couldn't
            // prove it's the paired Clementine, as when another computer took the address; or
            // the connection was lost. Not, say, for a wrong auth code.
            switch session.closeReason {
            case .couldNotConnect?, .identityChanged?, .lost?:
                break
            default:
                return
            }
        // Compare host and port so a server restarted on a new port at the same IP still triggers
        // reconnect.
        case .connecting where Endpoint(host: server.host, port: server.port) != session.endpoint:
            break
        default:
            return
        }
        connect(host: server.host, port: server.port, name: server.name)
    }

    /// The connection to Clementine was lost: if that was a paired Clementine, waits for it to
    /// turn up on the network at another address, as when its computer's address changed, and
    /// connects to it there. Not at the address just lost, so that a Clementine still there that
    /// closed the connection isn't connected to again.
    private func watchForNewAddress() {
        guard let endpoint = session.endpoint, let pairing = pairingStore.pairing(at: endpoint) else { return }
        autoConnectTarget = AutoConnectTarget(name: nil, serverID: pairing.serverID, notAt: endpoint)
    }

    /// Stops connecting automatically for this launch.
    func stopAutoConnecting() {
        isAutoConnectOver = true
        autoConnectTarget = nil
    }

    /// Connects again with a new auth code.
    func connect(authCode: Int32) {
        guard let endpoint = session.endpoint else { return }
        settings.lastAuthCode = authCode
        connectProblem = nil
        session.connect(to: endpoint, name: session.hostName, authCode: authCode, renderer: rendererCapabilities)
    }

    /// The session's status changed from [old].
    func statusChanged(from old: RemoteSession.Status) {
        let status = session.status
        if status == .connected, old != .connected {
            network.start()
        }
        // Clementine drops a renderer whose connection goes, and plays on its computer again.
        if status != .connected {
            renderer.reset()
        }
        if status == .disconnected || status == .suspended || status == .reconnecting {
            artistImages.disconnected()
        }
        if status == .downloadingData || status == .connected {
            // Reached Clementine: no need to look for it on the network.
            autoConnectTarget = nil
        }
        guard status == .disconnected, old != .disconnected else { return }
        isPlayerPresented = false
        isConnectionSheetPresented = false
        if autoConnectTarget != nil {
            switch session.closeReason {
            case .couldNotConnect?, .identityChanged?:
                // Not at its saved address, or another computer has it: wait for it to show up
                // on the network instead. If it's still published at that address, connecting
                // there again says what's wrong.
                return
            default:
                break
            }
        }
        autoConnectTarget = nil
        if case .lost? = session.closeReason {
            watchForNewAddress()
        }
        switch session.closeReason {
        case nil:
            break
        case .disconnected(.wrongAuthCode):
            connectProblem = .authCode
        case .disconnected(.notAuthenticated):
            // Clementine only allows paired devices, and this phone connected in the clear.
            // Open the pairing chooser directly, with no alert first.
            stopAutoConnecting()
            if let endpoint = session.endpoint {
                pairingPrompt = .choose(PairingTarget(endpoint: endpoint, name: session.hostName, again: false, needed: true))
            }
        case .disconnected(.notLocalNetwork):
            connectProblem = .notLocalNetwork
        case .disconnected(.deviceForgotten):
            deviceForgotten()
        case .identityChanged:
            // Said calmly, offering to pair again. Nothing is forgotten, and the clear is never
            // tried instead.
            if let endpoint = session.endpoint {
                pairingPrompt = .identityChanged(endpoint, name: session.hostName)
            }
        case .tooManyWrongAuthCodes(let retryAfter):
            connectProblem = .tooManyWrongAuthCodes(retryAfter: retryAfter)
        case .oldProtocol:
            connectProblem = .oldClementine
        case .disconnected:
            if old.isActive {
                toasts.show("Disconnected")
            }
        case .lost where old.isActive:
            connectProblem = .lost
        case .couldNotConnect, .lost, .invalidData:
            connectProblem = .unreachable(network.problem)
        case .localNetworkDenied:
            connectProblem = .localNetworkDenied
        case .requested:
            break
        }
    }

    /// A link the app was opened with: a pairing code scanned with the camera asks before pairing,
    /// as anything can show a code.
    func open(_ url: URL) {
        guard url.scheme?.lowercased() == PairingLink.scheme else { return }
        // The connect screen asks, so to there, from the Clementine connected to or the music on
        // this phone. Not connecting to the last Clementine while asking: this may be another.
        stopAutoConnecting()
        if session.status != .disconnected {
            session.disconnect()
        }
        isWithoutClementine = false
        guard let link = PairingLink(url: url) else {
            pairingPrompt = .failed(.badLink)
            return
        }
        offerToPair(link)
    }

    /// Opens the camera, to scan Clementine's pairing code, if this device can (`canScan`).
    /// When opened from the pairing chooser (or its word sheet), `returnTo` brings the user back
    /// to that chooser if they cancel.
    func scanCode(canScan: Bool, returnTo: PairingTarget? = nil) {
        pairingPrompt = canScan ? .scanning(returnTo: returnTo) : .failed(.noCamera)
    }

    /// The camera saw a QR code with `text`: if it's Clementine's pairing code, closes the camera
    /// and asks whether to pair. Returns whether it was one.
    func scanned(_ text: String) -> Bool {
        guard let url = URL(string: text), url.scheme?.lowercased() == PairingLink.scheme,
              let link = PairingLink(url: url) else { return false }
        // Not connecting to the last Clementine while asking: this may be another.
        stopAutoConnecting()
        offerToPair(link)
        return true
    }

    /// Asks whether to pair from `link`, a scanned code.
    private func offerToPair(_ link: PairingLink) {
        let replacing = pairingStore.pairing(for: link.serverID) != nil ? pairedName(link) : nil
        pairingPrompt = .fromLink(link, replacing: replacing)
    }

    /// What to call the Clementine `link` is for, which this phone is paired with: its network
    /// name if it was last connected to by that at one of the link's addresses, or else the first.
    private func pairedName(_ link: PairingLink) -> String {
        let name = settings.lastServerName
        if !name.isEmpty, link.hosts.contains(settings.lastHost) {
            return name
        }
        return link.hosts[0]
    }

    /// Clementine says it removed this phone from its paired devices. Only believed over this
    /// phone's own pairing, which only that Clementine can answer: then the secret is forgotten.
    private func deviceForgotten() {
        guard let endpoint = session.endpoint, let pairing = pairingStore.pairing(at: endpoint) else { return }
        pairingStore.forget(pairing.serverID)
        pairingsVersion += 1
        pairingPrompt = .removed(endpoint, name: session.hostName)
    }

    /// Pairs again with the Clementine `name` at `endpoint`, opening the pairing chooser.
    func pairAgain(at endpoint: Endpoint, name: String) {
        stopAutoConnecting()
        pairingPrompt = .choose(PairingTarget(endpoint: endpoint, name: name, again: true, needed: false))
    }

    /// Disconnects from the Clementine connected to, and opens the pairing chooser for it,
    /// from the connection sheet.
    func pairWithConnectedClementine() {
        guard let endpoint = session.endpoint else { return }
        let name = session.computerName
        stopAutoConnecting()
        session.disconnect()
        pairingPrompt = .choose(PairingTarget(endpoint: endpoint, name: name, again: false, needed: false))
    }

    /// Opens the eight-word entry sheet for `target`, from the pairing chooser.
    func pairByWords(target: PairingTarget) {
        stopAutoConnecting()
        pairingPrompt = .words(target)
    }

    /// Pairs over `code`, the words typed, with the Clementine at `endpoint`.
    func pair(code: String, at endpoint: Endpoint, name: String? = nil) {
        // Pairing again with the Clementine at that address replaces this phone's record there.
        let replaces = pairingStore.pairing(at: endpoint)?.deviceID
        pair(at: [endpoint.host], port: endpoint.port, name: name, psk: .pairing(canonicalCode: code), expectedServerID: nil,
             replacesDeviceID: replaces)
    }

    /// Pairs with the Clementine whose code was scanned, as `link` says.
    func pair(with link: PairingLink) {
        let psk = Psk(identity: RemoteKeys.linkIdentity, key: RemoteKeys.linkKey(linkSecret: link.linkSecret))
        let lastPort = settings.lastPort ?? settings.port
        let name = settings.lastServerName
        let isSameServer = pairingStore.pairing(for: link.serverID) != nil
        let knownName = (isSameServer && !name.isEmpty && link.port == lastPort && link.hosts.contains(settings.lastHost)) ? name : nil
        pair(at: link.hosts, port: link.port, name: knownName, psk: psk, expectedServerID: link.serverID,
             replacesDeviceID: pairingStore.pairing(for: link.serverID)?.deviceID)
    }

    /// Stops pairing: a handshake under way finishes, but what it says is ignored.
    func cancelPairing() {
        pairingTask?.cancel()
        pairingTask = nil
        pairingTarget = nil
    }

    /// Pairs over `psk` with the Clementine at the first of `hosts` that takes it, and then connects
    /// to it there.
    private func pair(
        at hosts: [String], port: UInt16, name: String?, psk: Psk, expectedServerID: String?, replacesDeviceID: String?
    ) {
        guard !hosts.isEmpty else { return }
        stopAutoConnecting()
        cancelPairing()
        connectProblem = nil
        pairingTarget = ConnectProgressTarget(
            endpoint: Endpoint(host: hosts[0], port: port), name: name, stage: .pairing)
        let clientName = UIDevice.current.name
        pairingTask = Task { [weak self] in
            let (host, result) = await PairingClient.pairAtFirst(hosts) { host in
                await PairingClient.pair(
                    endpoint: Endpoint(host: host, port: port), psk: psk, clientName: clientName,
                    expectedServerID: expectedServerID, replacesDeviceID: replacesDeviceID)
            }
            guard let self, !Task.isCancelled else { return }
            self.pairingTarget = nil
            self.pairingTask = nil
            self.paired(at: Endpoint(host: host, port: port), name: name, result: result)
        }
    }

    private func paired(at endpoint: Endpoint, name: String?, result: PairingResult) {
        switch result {
        case .paired(let pairing):
            pairingStore.put(pairing)
            pairingStore.rememberAddress(pairing.serverID, at: endpoint)
            pairingsVersion += 1
            connect(host: endpoint.host, port: endpoint.port, name: name)
        case .cantConnect:
            pairingPrompt = .failed(.cantConnect(host: endpoint.host))
        case .codeNotTaken:
            pairingPrompt = .failed(.codeNotTaken)
        case .refused:
            pairingPrompt = .failed(.refused)
        case .otherServer:
            pairingPrompt = .failed(.otherServer)
        }
    }

    /// Keeps the connection only while the app is in front, or while Clementine plays here:
    /// Clementine sends the music over it.
    func scenePhaseChanged(to phase: ScenePhase) {
        scenePhase = phase
        switch phase {
        case .background:
            if !session.isPlayingHere {
                session.suspend()
            }
            scheduleBackgroundSync()
        case .active:
            session.resume()
        default:
            break
        }
        updateIdleTimer()
    }

    /// Clementine started or stopped playing here. Once it stops, the app in the background lets
    /// the connection go, as it does when not playing.
    func playingHereChanged() {
        if scenePhase == .background, !session.isPlayingHere {
            session.suspend()
        }
    }

    /// The playlist picked in the queue, else the one playing, else the first.
    var selectedPlaylist: Playlist? {
        session.playlists.first { $0.id == selectedPlaylistID } ?? session.activePlaylist ?? session.playlists.first
    }

    /// Tells the widget and Shortcuts what's playing, and where.
    func updateSharedState() {
        sharedState.update(from: self)
    }

    func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = settings.keepScreenOn && session.status.isActive
    }
}

// MARK: Background sync

extension AppModel {
    /// The background task that updates what's kept on the phone: one of the
    /// BGTaskSchedulerPermittedIdentifiers in Info.plist.
    nonisolated static let backgroundSyncID = (Bundle.main.bundleIdentifier ?? "org.clementine-player.remote") + ".sync"

    /// Lets iOS start background syncs. iOS needs this before the app finishes launching.
    func registerBackgroundSync() {
        guard TestingFeatures.enabled else { return }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.backgroundSyncID, using: .main) { [weak self] task in
            // On the main queue, as asked, so only the main actor uses it.
            nonisolated(unsafe) let task = task
            MainActor.assumeIsolated {
                if let self {
                    self.runBackgroundSync(task)
                } else {
                    task.setTaskCompleted(success: false)
                }
            }
        }
    }

    /// Asks iOS to start a background sync, while the phone is on power, no sooner than
    /// [BackgroundSync.interval] from now; or not to, with Update kept music in the background off.
    func scheduleBackgroundSync() {
        guard TestingFeatures.enabled else { return }
        guard settings.backgroundSync else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundSyncID)
            return
        }
        let request = BGProcessingTaskRequest(identifier: Self.backgroundSyncID)
        request.requiresExternalPower = true
        request.requiresNetworkConnectivity = true
        request.earliestBeginDate = Date(timeIntervalSinceNow: BackgroundSync.interval)
        try? BGTaskScheduler.shared.submit(request)
    }

    /// Syncs for [task], over a network Download over allows, and asks for the next one.
    private func runBackgroundSync(_ task: BGTask) {
        scheduleBackgroundSync()
        let completion = BGTaskCompletion(task)
        let run = Task<Bool, Never> {
            // Check cancellation around the async path lookup so an already-expired task bails out
            // without opening a connection.
            guard !Task.isCancelled,
                  let path = await NetworkMonitor.currentPath(),
                  BackgroundSync.allows(
                      settings.downloadNetwork, expensive: path.expensive, constrained: path.constrained),
                  !Task.isCancelled
            else { return false }
            return await BackgroundSync.run(session: session, syncer: syncer, settings: settings, pushes: pushes, pairings: pairingStore) {
                UIApplication.shared.applicationState == .background
            }
        }
        // iOS ends the task: what's downloaded so far stays, and the next sync carries on.
        task.expirationHandler = { [syncer] in
            Task { @MainActor in
                syncer.stop()
                run.cancel()
                // Report completion immediately on expiration rather than waiting for `run` to
                // unwind so iOS doesn't terminate the process for missing the deadline.
                completion.complete(success: false)
            }
        }
        Task {
            let success = await run.value
            completion.complete(success: success)
        }
    }
}

/// Ensures `BGTask.setTaskCompleted(success:)` is invoked at most once across the competing
/// normal-finish and iOS-expiration paths.
private final class BGTaskCompletion: @unchecked Sendable {
    private let task: BGTask
    private let lock = NSLock()
    private var finished = false

    init(_ task: BGTask) {
        self.task = task
    }

    func complete(success: Bool) {
        lock.lock()
        let shouldComplete = !finished
        finished = true
        lock.unlock()
        if shouldComplete {
            task.setTaskCompleted(success: success)
        }
    }
}

/// Holds a NotificationCenter observer behind an NSLock so `AppModel.deinit` (nonisolated on a
/// `@MainActor` class) tears it down cleanly.
private final class RouteObserverBag: @unchecked Sendable {
    private let lock = NSLock()
    private var observer: NSObjectProtocol?

    func set(_ observer: NSObjectProtocol) {
        lock.lock()
        let previous = self.observer
        self.observer = observer
        lock.unlock()
        if let previous {
            NotificationCenter.default.removeObserver(previous)
        }
    }

    deinit {
        lock.lock()
        let observer = self.observer
        self.observer = nil
        lock.unlock()
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}

/// Why the app couldn't connect, or stopped being connected.
enum ConnectProblem: Equatable, Identifiable {
    /// Clementine wants an auth code, or a different one.
    case authCode
    case oldClementine
    case lost
    case unreachable(NetworkMonitor.Problem?)
    /// The address is on this network, and the local network permission was refused.
    case localNetworkDenied
    /// Clementine only accepts connections from its local network, and this phone isn't on it.
    case notLocalNetwork
    /// Too many wrong auth codes have come from this phone, so Clementine won't check one for
    /// this long, if it said.
    case tooManyWrongAuthCodes(retryAfter: Duration?)

    var id: String { String(describing: self) }
}

/// A known Clementine that the user is choosing how to pair with.
struct PairingTarget: Equatable, Sendable {
    let endpoint: Endpoint
    let name: String
    /// True when this phone was paired with this Clementine before.
    let again: Bool
    /// True when opened because Clementine refused an unpaired phone.
    let needed: Bool
}

/// A question or message about pairing, shown over the connect screen.
enum PairingPrompt: Equatable, Identifiable {
    /// A pairing code was scanned: pair with the Clementine it's from? With `replacing`, the name
    /// of that Clementine, this phone is paired with it already, and pairing again replaces that.
    case fromLink(PairingLink, replacing: String?)
    /// Choose how to pair with a known Clementine: scan its code or type the words.
    case choose(PairingTarget)
    /// Pair with the Clementine by typing the words it shows.
    case words(PairingTarget)
    /// The camera, scanning for Clementine's pairing code; returns to `returnTo` on cancel if
    /// opened from the pairing chooser.
    case scanning(returnTo: PairingTarget? = nil)
    case failed(PairingFailure)
    /// What answered at the endpoint as the paired Clementine `name` couldn't prove it's that
    /// Clementine, as after reinstalling it, or if it's something else pretending.
    case identityChanged(Endpoint, name: String)
    /// The Clementine `name` at the endpoint says this phone was removed from its paired devices.
    case removed(Endpoint, name: String)

    var id: String { String(describing: self) }

    enum PresentationKind: Equatable {
        case sheet, cover, alert
    }

    var presentationKind: PresentationKind {
        switch self {
        case .choose, .words: .sheet
        case .scanning: .cover
        case .fromLink, .failed, .identityChanged, .removed: .alert
        }
    }

    /// Whether this prompt came from an external pairing link and should close the address or
    /// settings sheet instead of waiting behind it.
    var supersedesLocalSheets: Bool {
        switch self {
        case .fromLink, .failed(.badLink): true
        default: false
        }
    }
}

/// Why pairing didn't work.
enum PairingFailure: Equatable {
    /// Nothing answered at `host`.
    case cantConnect(host: String)
    /// The words or the code were wrong, or used already.
    case codeNotTaken
    /// Clementine refused, as when its code has expired.
    case refused
    /// A different Clementine answered than the one whose code was scanned.
    case otherServer
    /// What was opened as a pairing code isn't one this app can use.
    case badLink
    /// This device has no camera to scan the code with.
    case noCamera
}

/// What the player shows and controls: Clementine, or the songs kept on this phone.
@MainActor
protocol PlayerSource {
    var song: Song? { get }
    var playState: PlayState { get }
    /// In seconds.
    var position: Int { get }
    var shuffleMode: ShuffleMode { get }
    var repeatMode: RepeatMode { get }
    /// Whether it's the songs kept on this phone, which have only what the phone can do.
    var isOnPhone: Bool { get }
    func playPause()
    func next()
    func previous()
    func seek(to seconds: Int)
    func stop()
    func cycleShuffle() -> ShuffleMode
    func cycleRepeat() -> RepeatMode
}

extension RemoteSession: PlayerSource {
    var isOnPhone: Bool { false }
}

/// The songs kept on this phone, as the player shows them.
struct PhonePlayerSource: PlayerSource {
    let player: PhonePlayer

    var song: Song? { player.playingSong }
    var playState: PlayState { player.isPlaying ? .playing : .paused }
    var position: Int { Int(player.position) }
    var shuffleMode: ShuffleMode { player.isShuffled ? .all : .off }
    var repeatMode: RepeatMode { player.repeatMode }
    var isOnPhone: Bool { true }
    func playPause() { player.togglePlayPause() }
    func next() { player.next() }
    func previous() { player.previous() }
    func seek(to seconds: Int) { player.seek(to: Double(seconds)) }
    func stop() { player.stop() }

    func cycleShuffle() -> ShuffleMode {
        player.toggleShuffle()
        return shuffleMode
    }

    func cycleRepeat() -> RepeatMode { player.cycleRepeat() }
}
