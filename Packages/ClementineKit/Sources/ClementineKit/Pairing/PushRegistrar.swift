import Foundation

/// Where iOS says this phone's pushes go.
public struct PushToken: Sendable, Equatable {
    public let token: Data
    /// Apple's production or sandbox service, which the build decides.
    public let service: Pb_Remote_PushService

    public init(token: Data, service: Pb_Remote_PushService) {
        self.token = token
        self.service = service
    }
}

/// Tells each Clementine this phone is paired with where to push to it, so that it can wake the
/// phone for changes made in its Devices tab: each time the phone connects, and when the token
/// or Update kept music in the background changes. With the setting off, it says to stop, and the
/// app asks iOS to refuse the pushes of those that haven't heard.
@MainActor
public final class PushRegistrar {
    private let session: RemoteSession
    private let settings: Settings
    private let pairings: PairingStore
    /// Nil until iOS gives one.
    public private(set) var token: PushToken?
    /// Whether the setting was on when this last looked.
    private var wasEnabled: Bool

    /// Registers over `session`, the app's own. Other sessions call [register].
    public init(
        session: RemoteSession, settings: Settings = Settings(), pairings: PairingStore = PairingStore()
    ) {
        self.session = session
        self.settings = settings
        self.pairings = pairings
        wasEnabled = settings.backgroundSync
        session.addObserver { [weak self, weak session] message in
            guard message.type == .info, let session else { return }
            self?.register(with: session)
        }
    }

    /// iOS gave the app `token`, as it does each time the app starts.
    public func tokenChanged(to token: PushToken) {
        guard token != self.token else { return }
        self.token = token
        register(with: session)
    }

    /// The app's settings changed. With Update kept music in the background off, the app gives the
    /// token back to iOS, and gets one again when it's on.
    public func settingsChanged() {
        guard settings.backgroundSync != wasEnabled else { return }
        wasEnabled = settings.backgroundSync
        if !wasEnabled {
            token = nil
        }
        register(with: session)
    }

    /// Tells the Clementine `session` is connected to, if it takes registrations. Only inside TLS:
    /// the token is for that Clementine alone.
    public func register(with session: RemoteSession) {
        guard session.encryption == .encrypted, session.syncing.supported, session.syncing.sendsPushes else { return }
        var registration = Pb_Remote_RequestReportPushRegistration()
        if settings.backgroundSync {
            // Clementine keeps what the phone last said until there's a token.
            guard let token else { return }
            registration.service = token.service
            registration.token = token.token
        }
        let count = pairings.lastPushCount(for: session.syncing.serverID)
        if count > 0 {
            registration.lastCount = count
        }
        session.send(RemoteMessage(.reportPushRegistration) { $0.requestReportPushRegistration = registration })
    }
}
