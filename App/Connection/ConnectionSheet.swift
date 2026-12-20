import ClementineKit
import SwiftUI

/// The Clementine being controlled: where it is, since when, its version and traffic, and the
/// ways out: another Clementine, the settings, or disconnecting.
struct ConnectionSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(RemoteSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var traffic = ""
    @State private var rate = TrafficRate()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: Metrics.space4) {
                        IconTile(systemImage: "desktopcomputer", size: 56)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Clementine on \(session.computerName)")
                                .textStyle(.titleLarge)
                                .foregroundStyle(Palette.onSurface)
                                .lineLimit(2)
                            Label(
                                session.status == .connected ? "Connected" : "Reconnecting…",
                                systemImage: session.status == .connected ? "checkmark.circle.fill" : "wifi.exclamationmark")
                                .textStyle(.labelLarge)
                                .foregroundStyle(session.status == .connected ? Palette.primary : Palette.error)
                        }
                    }
                    .listRowBackground(Color.clear)
                }

                if let encryption = session.encryption, encryption == .encrypted || TestingFeatures.enabled {
                    Section {
                        EncryptionRow(encryption: encryption, computerName: session.computerName)
                        if encryption == .pairingOffered {
                            Button(String(localized: "Pair", comment: "Button: pair with Clementine.")) {
                                model.pairWithConnectedClementine()
                            }
                            .accessibilityIdentifier("pair")
                        }
                    }
                }

                Section {
                    // Prefer the active socket's resolved IP over the configured hostname.
                    if let endpoint = session.connectedEndpoint ?? session.endpoint {
                        LabeledContent("Address", value: "\(endpoint.host) · port \(String(endpoint.port))")
                    }
                    if !session.clementineVersion.isEmpty {
                        LabeledContent("Version", value: session.clementineVersion)
                    }
                    if let since = session.connectedSince {
                        TimelineView(.periodic(from: since, by: 1)) { context in
                            LabeledContent {
                                Text(uptime(since: since, now: context.date))
                            } label: {
                                Text("Connected for", comment: "Label for how long the phone has been connected to Clementine, shown next to it as a duration such as 01:23:45.")
                            }
                        }
                    }
                    LabeledContent("Data sent / received", value: traffic)
                }

                Section {
                    Button("Switch Clementine", systemImage: "desktopcomputer") {
                        model.session.disconnect()
                    }
                    NavigationLink {
                        SettingsView()
                    } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                    Button("Disconnect", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                        model.session.disconnect()
                    }
                    .accessibilityIdentifier("disconnect")
                }
            }
            .scrollContentBackground(.hidden)
            .navigationTitle("Clementine")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                        .filledButtonTint()
                }
            }
            .task {
                while !Task.isCancelled {
                    updateTraffic()
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }
        }
    }

    private func uptime(since: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(since)))
        return String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }

    private func updateTraffic() {
        let bytes = session.byteCounts()
        let totals = "\(formatBytes(Int64(bytes.sent))) / \(formatBytes(Int64(bytes.received)))"
        // Over the last few seconds, so it settles soon after streaming stops.
        if let perSecond = rate.add(bytes.sent + bytes.received) {
            traffic = "\(totals) (\(formatBytes(Int64(perSecond)))/s)"
        } else {
            traffic = totals
        }
    }
}

/// Whether the connection is encrypted: a padlock and what it means.
private struct EncryptionRow: View {
    let encryption: RemoteSession.Encryption
    let computerName: String

    var body: some View {
        let encrypted = encryption == .encrypted
        HStack(alignment: .firstTextBaseline, spacing: Metrics.space3) {
            Image(systemName: encrypted ? "lock.fill" : "lock.open")
                .foregroundStyle(encrypted ? Palette.primary : Palette.onSurfaceVariant)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(encrypted
                    ? String(
                        localized: "Encrypted",
                        comment: "Shown with a padlock on the connection sheet when the connection to Clementine is encrypted.")
                    : String(
                        localized: "Not encrypted",
                        comment: "Shown with an open padlock on the connection sheet when the connection to Clementine isn't encrypted."))
                    .foregroundStyle(Palette.onSurface)
                Text(caption)
                    .font(.subheadline)
                    .foregroundStyle(Palette.onSurfaceVariant)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("encryption")
    }

    private var caption: String {
        switch encryption {
        case .encrypted:
            String(
                localized: "Paired with \(computerName). Nothing else on your network can read or change what's sent.",
                comment: "Under \"Encrypted\" on the connection sheet. The placeholder is the computer's name or address.")
        case .pairingOffered:
            String(
                localized: "Others on your network can see what's sent. Pair with \(computerName) to encrypt it.",
                comment: "Under \"Not encrypted\" on the connection sheet, when Clementine can encrypt once this device pairs with it. The placeholder is the computer's name or address.")
        case .notOffered:
            String(
                localized: "This version of Clementine can't encrypt the connection. Update Clementine on \(computerName) to encrypt it.",
                comment: "Under \"Not encrypted\" on the connection sheet, when Clementine can't encrypt. The placeholder is the computer's name or address.")
        }
    }
}
