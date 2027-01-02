import Foundation

/// Updates what's kept on the phone in the background, with Update kept music in the background
/// on. The app runs [run] from a background processing task about every 6 hours, which iOS starts
/// while the phone is on power, usually overnight. A run connects to the last Clementine that
/// synced, at its last address or, if it's paired and not there, wherever it's found on the
/// network now; syncs its rules and disconnects. It also runs [wake] for each push
/// from a paired Clementine with changes for the phone.
@MainActor
public enum BackgroundSync {
    /// How soon after one run the next may start.
    public static let interval: TimeInterval = 6 * 60 * 60
    /// How long a run waits for Clementine to say what it is.
    static let connectTimeout: Duration = .seconds(15)
    /// As above, for each address a run for a push tries: iOS gives it about 30 seconds in all.
    static let pushConnectTimeout: Duration = .seconds(5)
    /// How long a run for a push waits for the changes it's about.
    static let editsTimeout: Duration = .seconds(5)
    /// How long a run looks on the network for a paired Clementine that isn't where it was.
    static let searchTimeout: Duration = .seconds(3)

    /// Whether a run may use a network that's [expensive], such as mobile data, and
    /// [constrained], in Low Data Mode: what [network], chosen under Download over, allows, but
    /// never in Low Data Mode, which asks apps to hold back work that can wait.
    public nonisolated static func allows(_ network: DownloadNetwork, expensive: Bool, constrained: Bool) -> Bool {
        !constrained && network.allows(expensive: expensive, constrained: constrained)
    }

    /// Whether any of [rules] would sync: those updated each time, and those yet to get their
    /// songs.
    static func hasRulesToSync(_ rules: [SyncRule]) -> Bool {
        rules.contains { $0.refreshPolicy != .never || $0.lastSynced == nil }
    }

    /// Syncs in the background using [syncer]: if [session] is already connected, it syncs over it;
    /// otherwise it opens a dedicated short-lived session to the last Clementine that synced (never
    /// mutating the app's suspended or disconnected session) and runs it sequentially through
    /// [syncer] so at most one sync accesses the store and folder at once.
    @discardableResult
    public static func run(
        session: RemoteSession, syncer: Syncer, settings: Settings, pushes: PushRegistrar? = nil,
        pairings: PairingStore = PairingStore(), inBackground: () -> Bool = { true }
    ) async -> Bool {
        guard TestingFeatures.enabled, settings.backgroundSync else { return false }
        switch session.status {
        case .connected:
            // Cancelling BackgroundSync (e.g. BGProcessingTask expiration) must stop the active
            // sync itself, not just abandon waiting on syncer.finish().
            await withTaskCancellationHandler {
                syncer.syncNow()
                await syncer.finish()
            } onCancel: {
                Task { @MainActor in syncer.stop() }
            }
            return true
        case .connecting, .downloadingData, .reconnecting:
            // Its connection syncs once Clementine says what it is.
            return false
        case .disconnected, .suspended:
            break
        }

        let serverID = settings.syncServerID
        // Use the live session endpoint if known, falling back to the last connected server's
        // port (then settings.port) so servers on non-default ports still sync in the background.
        let endpoint = session.endpoint ?? Endpoint(host: settings.lastHost, port: settings.lastPort ?? settings.port)
        guard !serverID.isEmpty, !endpoint.host.isEmpty, let store = syncer.store,
              let rules = try? await store.rules(serverID: serverID), hasRulesToSync(rules)
        else { return false }

        var backgroundSession = await connect(
            to: endpoint, serverID: serverID, settings: settings, timeout: connectTimeout)
        if backgroundSession == nil {
            // Its address may have changed.
            for found in await findOnNetwork(serverID: serverID, pairings: pairings) where found != endpoint {
                guard !Task.isCancelled else { return false }
                backgroundSession = await connect(to: found, serverID: serverID, settings: settings, timeout: connectTimeout)
                if backgroundSession != nil { break }
            }
        }
        guard let backgroundSession, backgroundSession.syncing.available else { return false }
        pushes?.register(with: backgroundSession)
        // If the user brought the app back to the foreground while connecting, let the foreground
        // connection handle syncing unless it's still disconnected/suspended.
        guard inBackground() || session.status == .disconnected || session.status == .suspended else {
            backgroundSession.disconnect()
            return false
        }
        syncer.onlyServerID = serverID
        defer { syncer.onlyServerID = nil }
        await syncer.runExternalSync(using: backgroundSession)
        await backgroundSession.finishAndDisconnect()
        return true
    }

    /// Runs for a push from Clementine, sealed in `sealed`: takes the changes to what's kept that
    /// are waiting there, answers them, and then syncs if `downloads`, as when Download over allows
    /// the network. iOS gives a push about 30 seconds, so the caller cancels this before then:
    /// what's downloaded so far stays, and the next sync carries on.
    ///
    /// It connects to the Clementine that sent the push, wherever it last answered, or else
    /// wherever it's found on the network now, which may not be the last one that synced. False if the push isn't one to act on, or Clementine isn't
    /// reachable: it pushes again later.
    @discardableResult
    public static func wake(
        by sealed: Data, session: RemoteSession, syncer: Syncer, settings: Settings,
        pushes: PushRegistrar? = nil, pairings: PairingStore = PairingStore(), downloads: Bool
    ) async -> Bool {
        guard TestingFeatures.enabled, settings.backgroundSync, syncer.store != nil,
              let nudge = PushNudges.take(sealed, in: pairings)
        else { return false }
        // Connected to it already, the app takes the changes as they're made.
        if session.status == .connected || session.status == .downloadingData,
           session.syncing.serverID == nudge.serverID {
            return true
        }
        let last = Endpoint(
            host: settings.lastHost.trimmingCharacters(in: .whitespaces).lowercased(),
            port: settings.lastPort ?? settings.port)
        let known = pairings.endpoints(for: nudge.serverID)
        // Where the app last connected first, as the others may be from other networks.
        var reached = await connect(
            toFirstOf: known.filter({ $0 == last }) + known.filter({ $0 != last }), serverID: nudge.serverID,
            settings: settings)
        if reached == nil, !Task.isCancelled {
            // Its address may have changed.
            let found = await findOnNetwork(serverID: nudge.serverID, pairings: pairings)
            reached = await connect(toFirstOf: found.filter { !known.contains($0) }, serverID: nudge.serverID, settings: settings)
        }
        guard let backgroundSession = reached else { return false }
        pushes?.register(with: backgroundSession)
        await syncer.runExternalSync(using: backgroundSession, waitingForEdits: editsTimeout, downloads: downloads)
        await backgroundSession.finishAndDisconnect()
        return true
    }

    /// A session with the Clementine `serverID` at the first of `endpoints` it answers at, for a
    /// push.
    private static func connect(toFirstOf endpoints: [Endpoint], serverID: String, settings: Settings) async -> RemoteSession? {
        for endpoint in endpoints {
            guard !Task.isCancelled else { return nil }
            if let session = await connect(to: endpoint, serverID: serverID, settings: settings, timeout: pushConnectTimeout) {
                return session
            }
        }
        return nil
    }

    /// Where the paired Clementine `serverID` is published on the network now, looking for up to
    /// [searchTimeout], as when its computer's address changed: known by the tag of its server id.
    /// Finding it notes each address as its own, so that connecting there goes inside TLS, where
    /// the handshake is what's trusted. Nothing if this phone isn't paired with it.
    static func findOnNetwork(serverID: String, pairings: PairingStore) async -> [Endpoint] {
        guard pairings.pairing(for: serverID) != nil else { return [] }
        let tag = RemoteKeys.zeroconfTag(serverID: serverID)
        let browser = ServiceBrowser()
        browser.start()
        defer { browser.stop() }
        let deadline = ContinuousClock.now + searchTimeout
        while ContinuousClock.now < deadline, !Task.isCancelled {
            let found = browser.servers.filter { $0.tag == tag }
            if !found.isEmpty {
                return found.map { Endpoint(host: $0.host, port: $0.port) }
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return []
    }

    /// A session of a background sync's own, so that looking for Clementine away from its network
    /// never clears or alerts on the app's: connected to the Clementine `serverID` at `endpoint`,
    /// which can sync. Nil if it isn't there, doesn't say what it is within `timeout`, or another is.
    private static func connect(
        to endpoint: Endpoint, serverID: String, settings: Settings, timeout: Duration
    ) async -> RemoteSession? {
        let session = RemoteSession()
        let heard = Heard()
        let observer = session.addObserver { message in
            if message.type == .info {
                heard.info = true
            }
        }
        defer { session.removeObserver(observer) }
        session.connect(to: endpoint, authCode: settings.lastAuthCode, sendPlaylistSongs: false)

        let deadline = ContinuousClock.now + timeout
        while !heard.info, session.status != .disconnected,
              ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard heard.info, session.syncing.supported, session.syncing.serverID == serverID, !Task.isCancelled else {
            session.disconnect()
            return nil
        }
        return session
    }
}

/// Whether Clementine has said what it is.
@MainActor
private final class Heard {
    var info = false
}
