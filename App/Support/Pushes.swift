import ClementineKit
import UIKit

/// Pushes from Clementine: silent ones, which wake the app to take the changes made in
/// Clementine's Devices tab to what's kept on this phone. The permission to show notifications
/// isn't needed for them.
extension AppModel {
    /// How long the app has for a push: iOS gives it about 30 seconds.
    private static let pushTime: Duration = .seconds(25)

    /// Asks iOS for this phone's push token, as Apple says to each time the app starts. With
    /// Update kept music in the background off, it asks for no more pushes instead: a Clementine
    /// the phone isn't connected to doesn't know yet that it's off.
    func registerForPushes() {
        guard TestingFeatures.enabled else { return }
        if settings.backgroundSync {
            UIApplication.shared.registerForRemoteNotifications()
        } else {
            UIApplication.shared.unregisterForRemoteNotifications()
        }
    }

    /// Update kept music in the background was turned on or off.
    func backgroundSyncChanged() {
        pushes.settingsChanged()
        registerForPushes()
    }

    /// iOS gave the app `token`. Clementine gets it when the phone connects.
    func pushTokenChanged(to token: Data) {
        pushes.tokenChanged(to: PushToken(token: token, service: Self.pushService))
    }

    /// A push woke the app, or came while it runs: whether it led to a sync.
    func pushed(_ payload: [AnyHashable: Any]) async -> Bool {
        guard let sealed = PushNudges.sealed(in: payload) else { return false }
        // The changes come over any network; songs only over one Download over allows.
        let path = await NetworkMonitor.currentPath()
        let downloads = path.map {
            BackgroundSync.allows(settings.downloadNetwork, expensive: $0.expensive, constrained: $0.constrained)
        } ?? false
        let run = Task {
            await BackgroundSync.wake(
                by: sealed, session: session, syncer: syncer, settings: settings, pushes: pushes, downloads: downloads)
        }
        let timer = Task {
            try await Task.sleep(for: Self.pushTime)
            run.cancel()
        }
        defer { timer.cancel() }
        return await run.value
    }

    /// Which of Apple's push services this build's token is for: the sandbox when it's signed for
    /// development, and production from TestFlight and the App Store.
    private static let pushService: Pb_Remote_PushService = {
        #if targetEnvironment(simulator)
        return .apnsSandbox
        #else
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let profile = try? Data(contentsOf: url)
        else { return .apnsProduction }
        return pushEnvironment(inProfile: profile) == "development" ? .apnsSandbox : .apnsProduction
        #endif
    }()

    /// The aps-environment in a provisioning profile, a property list inside a signed message.
    private static func pushEnvironment(inProfile profile: Data) -> String? {
        guard let start = profile.range(of: Data("<?xml".utf8)),
              let end = profile.range(of: Data("</plist>".utf8), in: start.lowerBound..<profile.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                  from: profile.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any]
        else { return nil }
        return entitlements["aps-environment"] as? String
    }
}
