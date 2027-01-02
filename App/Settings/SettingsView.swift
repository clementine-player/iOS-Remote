import ClementineKit
import SwiftUI

/// The app's settings, from the connect screen or the connection sheet.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(SettingKey.appearance) private var appearance = Appearance.system.rawValue
    @AppStorage(SettingKey.volumeButtons) private var volumeButtons = true
    @AppStorage(SettingKey.volumeStep) private var volumeStep = 10
    @AppStorage(SettingKey.showLastFM) private var showLastFM = true
    @AppStorage(SettingKey.libraryGrouping) private var grouping = LibraryGrouping.standard.rawValue
    @AppStorage(SettingKey.librarySorting) private var sorting = LibrarySorting.ascending.rawValue
    @AppStorage(SettingKey.songTap) private var songTap = SongTap.playFromHere
    @AppStorage(SettingKey.wifiOnly) private var wifiOnly = false
    @AppStorage(SettingKey.downloadNetwork) private var downloadNetwork: String?
    @AppStorage(SettingKey.backgroundSync) private var backgroundSync = true
    @AppStorage(SettingKey.replaceExisting) private var replaceExisting = false
    @AppStorage(SettingKey.playlistFolder) private var playlistFolder = false
    @AppStorage(SettingKey.artistFolder) private var artistFolder = true
    @AppStorage(SettingKey.albumFolder) private var albumFolder = true
    @AppStorage(SettingKey.autoConnect) private var autoConnect = true
    @AppStorage(SettingKey.port) private var port = Int(RemoteProtocol.defaultPort)
    @State private var portText = ""
    @FocusState private var portFocused: Bool
    @AppStorage(SettingKey.keepScreenOn) private var keepScreenOn = false
    @AppStorage(SettingKey.renderer) private var renderer = true
    @AppStorage(SettingKey.crashReports) private var crashReports = true

    /// Download over: the choice made, or the Wi-Fi only switch before there was one.
    private var networkChoice: Binding<DownloadNetwork> {
        Binding {
            DownloadNetwork.chosen(downloadNetwork, wifiOnly: wifiOnly)
        } set: {
            downloadNetwork = $0.rawValue
        }
    }

    var body: some View {
        Form {
            Section {
                Picker("Appearance", selection: $appearance) {
                    ForEach(Appearance.allCases, id: \.rawValue) { appearance in
                        Text(appearance.title).tag(appearance.rawValue)
                    }
                }
            }

            Section("Player") {
                Toggle(isOn: $volumeButtons) {
                    Text("Volume buttons control Clementine")
                    Text("The phone's volume buttons change Clementine's volume while the app is open.")
                }
                Picker("Volume step", selection: $volumeStep) {
                    ForEach(1...20, id: \.self) { step in
                        Text("\(step)%").tag(step)
                    }
                }
                Toggle(isOn: $showLastFM) {
                    Text("Last.fm")
                    Text("Show a button to love songs.", comment: "Settings toggle subtitle under Last.fm.")
                }
            }

            Section("Library") {
                NavigationLink {
                    SongTapView(songTap: $songTap)
                } label: {
                    VStack(alignment: .leading) {
                        Text(SongTap.settingTitle)
                        Text(songTap.title)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("songTap")
                Picker("Grouping", selection: $grouping) {
                    ForEach(LibraryGrouping.allCases, id: \.rawValue) { grouping in
                        Text(grouping.title).tag(grouping.rawValue)
                    }
                }
                Picker("Sorting", selection: $sorting) {
                    Text("Ascending").tag(LibrarySorting.ascending.rawValue)
                    Text("Descending").tag(LibrarySorting.descending.rawValue)
                }
            }

            Section {
                Picker(selection: networkChoice) {
                    ForEach(DownloadNetwork.allCases, id: \.self) { network in
                        Text(network.title).tag(network)
                    }
                } label: {
                    Text(
                        "Download over",
                        comment: "A setting: which networks songs download over, for downloads and for what's kept on this phone. Its choices follow.")
                }
                if TestingFeatures.enabled {
                    Toggle(isOn: $backgroundSync) {
                        Text(
                            "Update kept music in the background",
                            comment: "A switch, under Download over: lets the phone update what's kept on it from Clementine by itself.")
                        Text(
                            "While the phone is charging, on a network Download over allows, music set to Every time I connect is updated from the last Clementine you connected to, if it's on. Changes made to it in Clementine come sooner, charging or not.",
                            comment: "Under the switch above. \"Every time I connect\" is the choice in the Keep on this phone sheet.")
                    }
                    .onChange(of: backgroundSync) { model.backgroundSyncChanged() }
                }
                Toggle(isOn: $replaceExisting) {
                    Text("Replace existing files")
                    Text("Downloads songs again when they differ from those on this phone.")
                }
                Toggle(isOn: $playlistFolder) {
                    Text("Playlist folder")
                    Text("Save a playlist's songs in a folder named after it.")
                }
                Toggle(isOn: $artistFolder) {
                    Text("Artist folders")
                    Text("Save each song in a folder named after its artist.")
                }
                Toggle(isOn: $albumFolder) {
                    Text("Album folders")
                    Text("Inside the artist's folder, save each song in a folder named after its album.")
                }
                .disabled(!artistFolder)
            } header: {
                Text("Downloads")
            } footer: {
                Text("Songs are saved in Clementine Remote's folder, in the Files app.")
            }

            Section("Connection") {
                Toggle(isOn: $autoConnect) {
                    Text("Connect automatically")
                    Text("Connect to the last Clementine when the app starts.")
                }
                Toggle(isOn: $renderer) {
                    Text("Let Clementine play on this phone")
                    Text("Clementine can send its music here, when it plays on other devices. Takes effect the next time the app connects.")
                }
                LabeledContent("Port") {
                    // Edit a draft string instead of binding directly to @AppStorage so clearing or
                    // typing intermediate digits doesn't snap back to 5500 mid-edit; commit on blur
                    // or via the keyboard Done button since .numberPad has no Return key.
                    TextField("Port", text: $portText)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .focused($portFocused)
                        .onSubmit { commitPort() }
                        .onAppear { portText = String(validatedPort(port)) }
                        .onChange(of: port) { _, value in
                            // Avoid overwriting what the user is currently typing.
                            if !portFocused {
                                portText = String(validatedPort(value))
                            }
                        }
                        .onChange(of: portFocused) { _, focused in
                            if !focused {
                                commitPort()
                            }
                        }
                }
            }
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    if portFocused {
                        Spacer()
                        Button("Done") {
                            commitPort()
                            portFocused = false
                        }
                    }
                }
            }

            Section("Advanced") {
                Toggle(isOn: $keepScreenOn) {
                    Text("Keep the screen on")
                    Text("While connected to Clementine.")
                }
                if CrashReporting.isAvailable {
                    Toggle(isOn: $crashReports) {
                        Text(
                            "Offer to send crash reports",
                            comment: "A switch in Settings. The same in the Android app.")
                        Text(
                            "The next time the app starts after a crash, ask whether to send a report so the problem can be fixed. Takes effect when the app restarts.",
                            comment: "Under the switch above. The same in the Android app.")
                    }
                    .onChange(of: crashReports) { _, on in
                        if !on {
                            // As the privacy policy says: reports not sent yet go with it.
                            CrashReportStore.standard.removeAll()
                        }
                    }
                    if TestingFeatures.enabled {
                        // Only for trying crash reports out, so not translated.
                        Button(role: .destructive) {
                            CrashReporting.shared?.crash()
                        } label: {
                            Text(verbatim: "Crash the app")
                        }
                    }
                }
            }

            Section("About") {
                NavigationLink("About Clementine Remote") {
                    AboutView()
                }
                Link(destination: URL(string: "https://www.clementine-player.org/")!) {
                    LabeledContent("Clementine", value: "clementine-player.org")
                }
            }
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(Palette.surface)
    }

    private func validatedPort(_ value: Int) -> Int {
        (1...65535).contains(value) ? value : Int(RemoteProtocol.defaultPort)
    }

    private func commitPort() {
        let trimmed = portText.trimmingCharacters(in: .whitespaces)
        if let parsed = Int(trimmed), (1...65535).contains(parsed) {
            port = parsed
            portText = String(parsed)
        } else {
            let valid = validatedPort(port)
            port = valid
            portText = String(valid)
        }
    }
}

extension Appearance {
    var title: LocalizedStringResource {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var interfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
    }
}

/// What tapping a song does: each choice with what it means.
private struct SongTapView: View {
    @Binding var songTap: SongTap
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            Picker(selection: $songTap) {
                ForEach(SongTap.allCases, id: \.self) { tap in
                    VStack(alignment: .leading) {
                        Text(tap.title)
                        Text(tap.explanation)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .tag(tap)
                }
            } label: {
                Text(SongTap.settingTitle)
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
        .onChange(of: songTap) { dismiss() }
        .navigationTitle(Text(SongTap.settingTitle))
        .navigationBarTitleDisplayMode(.inline)
        .surfaceBackground()
    }
}

extension SongTap {
    static var settingTitle: LocalizedStringResource {
        LocalizedStringResource(
            "When I tap a song",
            comment: "A setting: what tapping a song in the library or search results does. Its choices follow. The same in the Android app.")
    }

    var title: LocalizedStringResource {
        switch self {
        case .playFromHere:
            LocalizedStringResource(
                "Play from here",
                comment: "A choice under When I tap a song: plays the song and the ones after it. The same in the Android app.")
        case .playFromHereInPlaylist:
            LocalizedStringResource(
                "Play from here in the current playlist",
                comment: "A choice under When I tap a song: adds the song and the ones after it to the current playlist, and plays it. The same in the Android app.")
        case .add:
            LocalizedStringResource(
                "Add to the current playlist",
                comment: "A choice under When I tap a song: adds just that song to the current playlist. The same in the Android app.")
        }
    }

    var explanation: LocalizedStringResource {
        switch self {
        case .playFromHere:
            LocalizedStringResource(
                "Plays the song and the ones after it, in a playlist just for this phone. Each tap replaces what's in that playlist.",
                comment: "Under Play from here, in Settings. The same in the Android app.")
        case .playFromHereInPlaylist:
            LocalizedStringResource(
                "Adds the song and the ones after it to the current playlist, and plays it.",
                comment: "Under Play from here in the current playlist, in Settings. The same in the Android app.")
        case .add:
            LocalizedStringResource(
                "Adds just that song, and plays it if nothing is playing.",
                comment: "Under Add to the current playlist, in Settings. The same in the Android app.")
        }
    }
}

extension DownloadNetwork {
    var title: LocalizedStringResource {
        switch self {
        case .wifiOnly:
            LocalizedStringResource(
                "Wi-Fi only",
                comment: "A choice under Download over. A metered Wi-Fi, such as another phone's hotspot, counts as mobile data.")
        case .mobileData:
            LocalizedStringResource(
                "Wi-Fi and mobile data, not in Low Data Mode",
                comment: "A choice under Download over: Wi-Fi, and mobile data unless Low Data Mode is on.")
        case .any: LocalizedStringResource("Any network", comment: "A choice under Download over.")
        }
    }
}

extension LibraryGrouping {
    var title: LocalizedStringResource {
        switch self {
        case .artist: "Artist"
        case .artistAlbum: "Artist / Album"
        case .albumArtistAlbum: "Album artist / Album"
        case .artistYear: "Artist / Year"
        case .album: "Album"
        case .genreAlbum: "Genre / Album"
        case .genreArtistAlbum: "Genre / Artist / Album"
        }
    }
}

struct AboutView: View {
    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? ""
        let build = info?["CFBundleVersion"] as? String ?? ""
        return "\(short) (\(build))"
    }

    var body: some View {
        List {
            Section {
                VStack(spacing: Metrics.space3) {
                    Image("ClementineMark")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 96, height: 96)
                        .accessibilityHidden(true)
                    Text("Clementine Remote")
                        .textStyle(.titleLarge)
                    Text("Version \(version)")
                        .textStyle(.bodyMedium)
                        .foregroundStyle(Palette.onSurfaceVariant)
                    Text(
                        "Clementine Remote controls the Clementine music player on your computer. It only talks to your own Clementine, on your own network, and sends a crash report only if you say so.",
                        comment: "In About, under the app's name and version.")
                        .textStyle(.bodyMedium)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(Palette.onSurfaceVariant)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, Metrics.space2)
            }

            Section("Authors") {
                Text(verbatim: "Andreas Muttscheller")
                Text("David Sansome (Clementine)")
                Text("John Maguire (Clementine)")
                Text("Arnaud Bienner (Clementine)")
                Text("Thanks to all the [contributors](https://github.com/clementine-player/Android-Remote/graphs/contributors) and [translators](https://app.transifex.com/davidsansome/clementine-remot/)!")
            }

            Section {
                Link(destination: URL(string: "https://www.gnu.org/licenses/gpl-3.0.html")!) {
                    LabeledContent("Licence", value: "GNU GPL v3")
                }
                NavigationLink("Open-source software") {
                    List {
                        Section {
                            Text(verbatim: "SwiftProtobuf")
                                .textStyle(.bodyLarge)
                            Text("Copyright Apple Inc. and the SwiftProtobuf project authors. Licensed under the Apache License, Version 2.0.")
                                .textStyle(.bodyMedium)
                                .foregroundStyle(Palette.onSurfaceVariant)
                        }
                        Section {
                            Text(verbatim: "Sentry")
                                .textStyle(.bodyLarge)
                            Text(
                                "Copyright Sentry. Licensed under the MIT License.",
                                comment: "In Open-source software, under Sentry: the library that catches crashes for crash reports.")
                                .textStyle(.bodyMedium)
                                .foregroundStyle(Palette.onSurfaceVariant)
                        }
                        Section {
                            Text(verbatim: "OpenSSL")
                                .textStyle(.bodyLarge)
                            Text(
                                "Copyright The OpenSSL Project Authors. Licensed under the Apache License, Version 2.0.",
                                comment: "In Open-source software, under OpenSSL: the library that encrypts the connection to Clementine.")
                                .textStyle(.bodyMedium)
                                .foregroundStyle(Palette.onSurfaceVariant)
                        }
                        Section {
                            Text(verbatim: "EFF short wordlist")
                                .textStyle(.bodyLarge)
                            Text(
                                "The words in pairing codes are the Electronic Frontier Foundation's short wordlist 1, without \"yo-yo\". Licensed under the Creative Commons Attribution 3.0 United States License.",
                                comment: "In Open-source software, under EFF short wordlist: the list of English words that codes for pairing a phone with Clementine are made of.")
                                .textStyle(.bodyMedium)
                                .foregroundStyle(Palette.onSurfaceVariant)
                        }
                        Section {
                            Text("Clementine's remote control protocol")
                                .textStyle(.bodyLarge)
                            Text("Copyright David Sansome and Andreas Muttscheller. Licensed under the Apache License, Version 2.0.")
                                .textStyle(.bodyMedium)
                                .foregroundStyle(Palette.onSurfaceVariant)
                        }
                    }
                    .navigationTitle("Open-source software")
                }
            } footer: {
                Text("This program is distributed in the hope that it will be useful, but without any warranty.")
            }
        }
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
    }
}
