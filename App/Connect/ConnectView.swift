import ClementineKit
import SwiftUI

/// The connect screen: Clementine's hero, the Clementines found on the network, and an address
/// to connect to by hand. While connecting, it shows how far along it is. With songs on this
/// phone, it offers to play them instead.
struct ConnectView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var browser = ServiceBrowser()
    @State private var host = ""
    @State private var authCode = ""
    @State private var isSettingsPresented = false
    @FocusState private var isHostFocused: Bool

    var body: some View {
        GeometryReader { geometry in
            // The height with the space the keyboard takes too, so the layout stays put when it
            // opens: switching layouts would take the focus from the address, which closes the
            // keyboard again.
            let height = geometry.size.height + geometry.safeAreaInsets.bottom
            let landscape = geometry.size.width > height
            let fold = geometry.fold(
                layoutDirection: layoutDirection,
                size: CGSize(width: geometry.size.width, height: height))
            ScrollViewReader { scroller in
                Group {
                    if case .vertical(let leading, let width) = fold {
                        // Half-open like a book: the header on one side of the fold, the rest on
                        // the other.
                        HStack(spacing: 0) {
                            Header(iconSize: 168, fill: true, topInset: geometry.safeAreaInsets.top, onSettings: showSettings)
                                .frame(width: leading)
                                .frame(maxHeight: .infinity)
                                .ignoresSafeArea(edges: .top)
                            Spacer()
                                .frame(width: width)
                            ScrollView {
                                content
                            }
                            .frame(maxWidth: .infinity)
                            .scrollBounceBehavior(.basedOnSize)
                        }
                    } else if case .horizontal(let above, let foldHeight) = fold {
                        // Set down like a laptop: the header above the fold, the rest below it.
                        // Clementine is as large as the space above leaves room for.
                        VStack(spacing: 0) {
                            Header(
                                iconSize: min(168, max(48, above - Self.spaceAroundIcon)),
                                fill: true,
                                topInset: geometry.safeAreaInsets.top,
                                onSettings: showSettings)
                                .frame(height: geometry.safeAreaInsets.top + above)
                            Spacer()
                                .frame(height: foldHeight)
                            ScrollView {
                                content
                            }
                            .scrollBounceBehavior(.basedOnSize)
                        }
                        .ignoresSafeArea(edges: .top)
                    } else if landscape {
                        HStack(spacing: 0) {
                            Header(iconSize: 168, fill: true, topInset: geometry.safeAreaInsets.top, onSettings: showSettings)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            ScrollView {
                                content
                            }
                            .frame(maxWidth: .infinity)
                        }
                    } else {
                        ScrollView {
                            VStack(spacing: 0) {
                                Header(
                                    iconSize: min(168, max(96, height - 634)),
                                    fill: false,
                                    topInset: geometry.safeAreaInsets.top,
                                    onSettings: showSettings)
                                content
                            }
                        }
                        .ignoresSafeArea(edges: .top)
                        .scrollBounceBehavior(.basedOnSize)
                        .overlay(alignment: .top) {
                            // Behind the status bar, so the header doesn't scroll under the time.
                            Palette.brandGradient
                                .frame(height: geometry.safeAreaInsets.top)
                                .ignoresSafeArea(edges: .top)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .onChange(of: isHostFocused) { _, focused in
                    // Above the keyboard, which can cover it otherwise.
                    if focused {
                        withAnimation {
                            scroller.scrollTo(Self.addressID, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .background(Palette.surface)
        .onAppear(perform: appeared)
        .onDisappear { browser.stop() }
        .onChange(of: browser.servers) { _, servers in
            autoConnect(among: servers)
        }
        .onChange(of: model.session.status) { _, status in
            if status == .disconnected {
                autoConnect(among: browser.servers)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // iOS may have stopped the search while the app was in the background.
            if phase == .active {
                browser.start()
            }
        }
        .sheet(isPresented: $isSettingsPresented) {
            NavigationStack {
                SettingsView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done", systemImage: "checkmark") { isSettingsPresented = false }
                                .filledButtonTint()
                        }
                    }
            }
        }
        .alert(problemTitle, isPresented: problemPresented, presenting: model.connectProblem) { problem in
            if problem == .authCode {
                TextField("Auth code", text: $authCode)
                    .keyboardType(.numberPad)
                Button("Cancel", role: .cancel) {}
                Button("Connect") {
                    if let code = Int32(authCode.trimmingCharacters(in: .whitespaces)) {
                        model.connect(authCode: code)
                    } else {
                        model.toasts.show("That isn't a valid code")
                    }
                }
            } else if problem == .localNetworkDenied {
                Button("Cancel", role: .cancel) {}
                Button("Open Settings", action: openSettings)
            } else {
                Button("OK") {}
                if model.songsOnPhone > 0 {
                    Button(UIDevice.current.userInterfaceIdiom == .pad
                        ? String(
                            localized: "Play on this iPad",
                            comment: "A button in the dialog when connecting fails on iPad: play the music saved on the iPad instead of connecting.")
                        : String(
                            localized: "Play on this phone",
                            comment: "A button in the dialog when connecting fails, and a shortcut on the app's icon: play the music saved on the phone instead of connecting."),
                        action: model.playWithoutClementine)
                }
            }
        } message: { problem in
            Text(problemMessage(problem))
        }
        .sheet(isPresented: wordsPresented) {
            if case .words(let endpoint, let name, let again)? = model.pairingPrompt {
                PairByWordsSheet(name: name, again: again) { code in
                    model.pairingPrompt = nil
                    model.pair(code: code, at: endpoint)
                } scan: {
                    model.scanCode(canScan: PairingScanner.isAvailable)
                }
            }
        }
        .fullScreenCover(isPresented: scanningPresented) {
            PairingScanner(onScanned: model.scanned)
        }
        .onChange(of: model.connectProblem) { _, problem in
            // Clear any previously entered code so re-prompting doesn't prefill a rejected one.
            if problem == .authCode {
                authCode = ""
            }
        }
    }

    static let clementineVersion = "1.3"
    private static let addressID = "address"
    /// About what the header needs besides Clementine: the settings button, the name and the
    /// space around them.
    private static let spaceAroundIcon: CGFloat = 140

    private var content: some View {
        let session = model.session
        let connecting = session.status.isConnecting
        return VStack(alignment: .leading, spacing: Metrics.space4) {
            Text("Pick the Clementine you want to control. It needs to be on the same Wi-Fi as this phone.")
                .textStyle(.bodyLarge)
                .foregroundStyle(Palette.onSurfaceVariant)
                .padding(.horizontal, Metrics.space2)

            VStack(alignment: .leading, spacing: Metrics.space1) {
                HStack {
                    SectionTitle("On your network")
                    Spacer()
                    Button("Search again", systemImage: "arrow.clockwise") {
                        browser.start()
                    }
                    .labelStyle(.iconOnly)
                    .foregroundStyle(Palette.onSurfaceVariant)
                    .frame(minWidth: 44, minHeight: 44)
                    .disabled(connecting)
                }
                .padding(.leading, Metrics.space2)

                VStack(spacing: 0) {
                    if browser.servers.isEmpty, browser.isLocalNetworkDenied {
                        NotSearching()
                    } else if browser.servers.isEmpty {
                        Searching()
                    } else {
                        ForEach(browser.servers) { server in
                            ServerRow(server: server) {
                                host = server.host
                                model.connect(host: server.host, port: server.port, name: server.name)
                            }
                            .disabled(connecting)
                        }
                    }
                }
                .background(Palette.surfaceContainerLow, in: .rect(cornerRadius: Metrics.shapeMedium))
            }

            ScanHint(enabled: !connecting && !model.isPairing) {
                model.scanCode(canScan: PairingScanner.isAvailable)
            }

            VStack(alignment: .leading, spacing: Metrics.space2) {
                SectionTitle("Or enter its address")
                HStack(spacing: Metrics.space3) {
                    TextField("Address", text: $host, prompt: Text(verbatim: "192.168.1.20"))
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .focused($isHostFocused)
                        .onSubmit(connect)
                        .padding(.horizontal, Metrics.space4)
                        .frame(minHeight: 52)
                        .overlay {
                            RoundedRectangle(cornerRadius: 4)
                                .strokeBorder(isHostFocused ? Palette.primary : Palette.outline, lineWidth: isHostFocused ? 2 : 1)
                        }
                        .accessibilityIdentifier("address")
                        .disabled(connecting)
                    Button("Connect", action: connect)
                        .buttonStyle(.borderedProminent)
                        .filledButtonTint()
                        .controlSize(.large)
                        .disabled(host.trimmingCharacters(in: .whitespaces).isEmpty || connecting)
                        .accessibilityIdentifier("connect")
                }
                .id(Self.addressID)
                if isHostFocused, !connecting {
                    Suggestions(host: host, known: model.settings.knownHosts) { suggestion in
                        host = suggestion
                    }
                }
                Button(String(
                    localized: "Type the words",
                    comment: "Button on the connect screen: pair with the Clementine at the address typed in, by typing the words it shows.")) {
                    isHostFocused = false
                    model.pairByWords(host: host)
                }
                .disabled(host.trimmingCharacters(in: .whitespaces).isEmpty || connecting || model.isPairing)
                .accessibilityIdentifier("typeWords")
                if connecting {
                    Connecting(status: session.status) {
                        model.stopAutoConnecting()
                        model.session.disconnect()
                    }
                } else if model.isPairing {
                    PairingProgress(cancel: model.cancelPairing)
                }
            }
            .padding(.horizontal, Metrics.space2)
            .alert(pairingAlertTitle, isPresented: pairingAlertPresented, presenting: model.pairingPrompt) { prompt in
                pairingAlertButtons(prompt)
            } message: { prompt in
                Text(pairingAlertMessage(prompt))
            }

            if model.songsOnPhone > 0 {
                VStack(alignment: .leading, spacing: Metrics.space1) {
                    Text(String(
                        localized: "Or play what's on this phone",
                        comment: "On the connect screen, under \"Or enter its address\": instead of connecting, play the music saved on the phone."))
                        .textStyle(.labelLarge)
                        .foregroundStyle(Palette.onSurfaceVariant)
                        .accessibilityAddTraits(.isHeader)
                        .padding(.leading, Metrics.space2)
                        .padding(.vertical, Metrics.space2)
                    OnPhoneRow(songs: model.songsOnPhone, connecting: connecting, action: model.playWithoutClementine)
                        .background(Palette.surfaceContainerLow, in: .rect(cornerRadius: Metrics.shapeMedium))
                }
            }

            Text("Needs Clementine \(Self.clementineVersion) or later, with Tools → Preferences → Network Remote turned on.")
                .textStyle(.labelMedium)
                .fontWeight(.regular)
                .foregroundStyle(Palette.onSurfaceVariant)
                .padding(Metrics.space2)
        }
        .padding(.horizontal, Metrics.space4)
        .padding(.top, Metrics.space6)
        .padding(.bottom, Metrics.space6)
    }

    private func appeared() {
        browser.start()
        model.downloads.readOnPhone()
        if host.isEmpty {
            host = model.settings.lastHost
        }
        model.autoConnect()
    }

    /// While connecting automatically, connects to the last Clementine at its new address once
    /// it's found on the network, unless an address is being typed.
    private func autoConnect(among servers: [DiscoveredServer]) {
        guard !isHostFocused else { return }
        model.autoConnect(among: servers)
        if let endpoint = model.session.endpoint, model.session.status.isConnecting {
            host = endpoint.host
        }
    }

    private func connect() {
        isHostFocused = false
        model.connect(host: host)
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            openURL(url)
        }
    }

    private func showSettings() {
        model.stopAutoConnecting()
        isSettingsPresented = true
    }

    private var problemPresented: Binding<Bool> {
        Binding {
            model.connectProblem != nil
        } set: { presented in
            if !presented {
                model.connectProblem = nil
            }
        }
    }

    private var wordsPresented: Binding<Bool> {
        Binding {
            if case .words? = model.pairingPrompt { true } else { false }
        } set: { presented in
            if !presented, case .words? = model.pairingPrompt {
                model.pairingPrompt = nil
            }
        }
    }

    private var scanningPresented: Binding<Bool> {
        Binding {
            model.pairingPrompt == .scanning
        } set: { presented in
            if !presented, model.pairingPrompt == .scanning {
                model.pairingPrompt = nil
            }
        }
    }

    /// Pairing prompts other than the word entry, which is a sheet, and the camera, which covers
    /// the screen.
    private var pairingAlertPresented: Binding<Bool> {
        Binding {
            switch model.pairingPrompt {
            case nil, .words?, .scanning?: false
            default: true
            }
        } set: { presented in
            if !presented, !wordsPresented.wrappedValue, !scanningPresented.wrappedValue {
                model.pairingPrompt = nil
            }
        }
    }

    private var pairingAlertTitle: String {
        switch model.pairingPrompt {
        case .fromLink(let link, nil)?:
            String(
                localized: "Pair with Clementine at \(link.hosts[0])?",
                comment: "Title of the question asked after scanning Clementine's pairing code. The placeholder is the address, such as 192.168.1.20.")
        case .fromLink(_, let replacing?)?:
            String(
                localized: "Replace this device's pairing with \(replacing)?",
                comment: "Title of the question asked after scanning the pairing code of a Clementine this device is already paired with. The placeholder is the computer's name or address.")
        case .identityChanged(_, let name)?:
            String(
                localized: "\(name)'s identity has changed",
                comment: "Title of the message shown when what answered at a paired Clementine's address couldn't prove it's that Clementine. The placeholder is the computer's name or address.")
        case .removed(_, let name)?:
            String(
                localized: "Removed from \(name)",
                comment: "Title of the message shown when Clementine says this device was removed from its paired devices. The placeholder is the computer's name or address.")
        case .needed(_, let name)?:
            String(
                localized: "\(name) only allows paired devices",
                comment: "Title of the message shown when Clementine only takes paired devices, and this one isn't paired with it. The placeholder is the computer's name or address.")
        case .failed?, .words?, .scanning?, nil:
            String(localized: "Couldn't pair", comment: "Title of the message shown when pairing didn't work.")
        }
    }

    /// Asks before pairing from a scanned code; pairing again with a Clementine this phone is
    /// paired with already asks more warily, with Cancel the default.
    @ViewBuilder
    private func pairingAlertButtons(_ prompt: PairingPrompt) -> some View {
        switch prompt {
        case .fromLink(let link, nil):
            Button("Cancel", role: .cancel) {}
            Button(String(localized: "Pair", comment: "Button: pair with Clementine.")) {
                model.pair(with: link)
            }
        case .fromLink(let link, _):
            Button("Cancel", role: .cancel) {}
            Button(String(localized: "Replace", comment: "Button: pair again, replacing this device's pairing.")) {
                model.pair(with: link)
            }
        case .identityChanged(let endpoint, let name):
            // Not pairing again is the safer answer here, so it's the default.
            Button(notNow, role: .cancel) {}
            Button(pairAgain) { model.pairAgain(at: endpoint, name: name) }
        case .removed(let endpoint, let name):
            Button(notNow, role: .cancel) {}
            Button(pairAgain) { model.pairAgain(at: endpoint, name: name) }
                .keyboardShortcut(.defaultAction)
        case .needed(let endpoint, let name):
            Button(notNow, role: .cancel) {}
            Button(String(localized: "Pair", comment: "Button: pair with Clementine.")) {
                model.pair(at: endpoint, name: name)
            }
            .keyboardShortcut(.defaultAction)
        default:
            Button("OK") {}
        }
    }

    private var notNow: String {
        String(localized: "Not now", comment: "Button: close the message without pairing again.")
    }

    private var pairAgain: String {
        String(localized: "Pair again", comment: "Button: pair this device with Clementine again.")
    }

    private func pairingAlertMessage(_ prompt: PairingPrompt) -> String {
        switch prompt {
        case .fromLink(_, nil):
            String(
                localized: "You scanned a pairing code. Pair only if it came from Clementine on your own computer.",
                comment: "Text of the question asked after scanning Clementine's pairing code.")
        case .fromLink(_, let replacing?):
            String(
                localized: "This device is already paired with \(replacing). If you pair again from this code, the old pairing stops working.",
                comment: "Text of the question asked after scanning the pairing code of a Clementine this device is already paired with. The placeholder is the computer's name or address.")
                + "\n\n"
                + String(
                    localized: "Only do this if Clementine on \(replacing) asked you to pair again.",
                    comment: "Second paragraph of the same question. The placeholder is the computer's name or address.")
        case .failed(.cantConnect(let host)):
            String(
                localized: "Couldn't reach Clementine at \(host). Check that it's running, and that this device is on the same Wi-Fi.",
                comment: "Pairing didn't work: nothing answered. The placeholder is the address, such as 192.168.1.20.")
        case .failed(.codeNotTaken):
            String(
                localized: "Clementine didn't take that code. Check the words, or show a new code in its Network Remote settings: each code works once, for 10 minutes.",
                comment: "Pairing didn't work: the words or the code were wrong, or used already.")
        case .failed(.refused):
            String(
                localized: "Clementine refused to pair. Show a new code in its Network Remote settings, and try again.",
                comment: "Pairing didn't work: Clementine refused, as when its code has expired.")
        case .failed(.otherServer):
            String(
                localized: "A different Clementine answered, so nothing was paired. Scan the code again, with this device on the same Wi-Fi as the computer showing it.",
                comment: "Pairing didn't work: a different Clementine answered than the one whose code was scanned.")
        case .failed(.badLink):
            String(
                localized: "This isn't a pairing code this version of the app can use. Scan the code in Clementine's Network Remote settings again.",
                comment: "Something that isn't a pairing code Clementine made was opened as one.")
        case .failed(.noCamera):
            String(
                localized: "This device has no camera to scan the code with. Type the words instead.",
                comment: "No camera to scan Clementine's code with.")
        case .identityChanged(_, let name):
            String(
                localized: "This isn't the \(name) this device paired with. If you reinstalled Clementine on \(name), pair again.",
                comment: "Text of the same message. The placeholder is the computer's name or address.")
        case .removed(_, let name):
            String(
                localized: "This device was removed from \(name)'s paired devices. To use \(name) from this device again, pair it again.",
                comment: "Text of the same message. The placeholder is the computer's name or address.")
        case .needed(_, let name):
            String(
                localized: "To use \(name) from this device, pair with it. Clementine shows a code in its Network Remote settings, under Pair a device.",
                comment: "Text of the same message. The placeholder is the computer's name or address.")
        case .words, .scanning:
            ""
        }
    }

    private var problemTitle: LocalizedStringKey {
        switch model.connectProblem {
        case .authCode: "Auth code"
        case .oldClementine: "Clementine is too old"
        case .lost: "Lost the connection to Clementine"
        case .unreachable, nil: "Couldn't reach Clementine"
        case .localNetworkDenied: "Local Network is off"
        case .notLocalNetwork: "Clementine refused the connection"
        case .tooManyWrongAuthCodes: "Too many wrong auth codes"
        }
    }

    private func problemMessage(_ problem: ConnectProblem) -> LocalizedStringResource {
        switch problem {
        case .authCode:
            "Enter the auth code shown in Clementine's Network Remote settings."
        case .oldClementine:
            "Please update Clementine. You need Clementine \(Self.clementineVersion) or later."
        case .lost:
            "Clementine stopped answering. Check that it's still running, then connect again."
        case .unreachable(.notOnWiFi):
            "This phone isn't on Wi-Fi. Connect to the same network as Clementine. To reach Clementine over the internet, forward its port and turn off \"Use only local IP addresses\" in Clementine's settings."
        case .unreachable(.noPrivateAddress):
            "This phone doesn't have a local network address. Try turning off \"Use only local IP addresses\" in Clementine's settings."
        case .unreachable(nil):
            "Is Clementine running? Is it version \(Self.clementineVersion) or later, with the network remote turned on in its settings? Is the address right?"
        case .localNetworkDenied:
            "That address is on your network, and Clementine Remote needs Local Network access to reach it. Turn on Local Network in Settings."
        case .notLocalNetwork:
            "Clementine only accepts connections from its local network. To connect from elsewhere, turn off \"Only allow connections from the local network\" in its Network Remote settings."
        case .tooManyWrongAuthCodes(let retryAfter):
            LocalizedStringResource(
                "Clementine won't check another auth code from this phone for \(retryAfter.waitDescription). Then enter the code shown in its Network Remote settings.",
                comment: "The placeholder is how long Clementine said to wait before it checks another auth code from this phone: \"10 seconds\", \"1 minute\", \"3 minutes\", \"2 hours\", or \"a while\" if it didn't say. The iOS app shows the same sentence with the duration in iOS's own words, which can't take another grammatical form, so write the sentence so the duration reads right as it is.")
        }
    }
}

/// Clementine's mark and name on the brand gradient.
private struct Header: View {
    let iconSize: CGFloat
    let fill: Bool
    let topInset: CGFloat
    let onSettings: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button("Settings", systemImage: "gearshape.fill", action: onSettings)
                    .labelStyle(.iconOnly)
                    .font(.title3)
                    .foregroundStyle(Palette.onBrand)
                    .frame(width: 48, height: 48)
                    .accessibilityIdentifier("settings")
            }
            if fill {
                Spacer()
            }
            Image("ClementineMark")
                .resizable()
                .scaledToFit()
                .frame(width: iconSize, height: iconSize)
                .accessibilityHidden(true)
            Text("Clementine Remote")
                .textStyle(.display)
                .foregroundStyle(Palette.onBrand)
                .multilineTextAlignment(.center)
                .padding(.top, Metrics.space3)
                .accessibilityAddTraits(.isHeader)
            if fill {
                Spacer()
            }
        }
        .padding(.horizontal, Metrics.space2)
        .padding(.top, topInset + Metrics.space2)
        .padding(.bottom, 28)
        .frame(maxWidth: .infinity)
        .background(Palette.brandGradient)
    }
}

struct SectionTitle: View {
    let title: LocalizedStringKey

    init(_ title: LocalizedStringKey) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .textStyle(.labelLarge)
            .foregroundStyle(Palette.onSurfaceVariant)
            .accessibilityAddTraits(.isHeader)
    }
}

/// What's on this phone, to play without Clementine; while connecting, tapping it stops that.
private struct OnPhoneRow: View {
    let songs: Int
    let connecting: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Metrics.space4) {
                IconTile(systemImage: ThisDevice.systemImage)
                VStack(alignment: .leading, spacing: 2) {
                    Text(ThisDevice.label)
                        .textStyle(.bodyLarge)
                        .foregroundStyle(Palette.onSurface)
                    Text(connecting
                        ? String(
                            localized: "Stops connecting · \(songs) songs",
                            comment: "On the connect screen while it connects, under On this phone: tapping it stops connecting to Clementine. The placeholder is how many songs are saved on the phone.")
                        : String(localized: "\(songs) songs"))
                        .textStyle(.bodyMedium)
                        .foregroundStyle(Palette.onSurfaceVariant)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.forward")
                    .foregroundStyle(Palette.onSurfaceVariant)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, Metrics.space4)
            .padding(.vertical, Metrics.space3)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("playOnPhone")
    }
}

private struct ServerRow: View {
    let server: DiscoveredServer
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Metrics.space4) {
                IconTile(systemImage: "desktopcomputer")
                VStack(alignment: .leading, spacing: 2) {
                    Text(server.name)
                        .textStyle(.bodyLarge)
                        .foregroundStyle(Palette.onSurface)
                    Text("\(server.host) · port \(String(server.port))")
                        .textStyle(.bodyMedium)
                        .foregroundStyle(Palette.onSurfaceVariant)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Metrics.space4)
            .padding(.vertical, Metrics.space3)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("server-\(server.name)")
    }
}

private struct Searching: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.space1) {
            HStack(spacing: Metrics.space3) {
                ProgressView()
                    .controlSize(.small)
                Text("Looking for Clementine…")
                    .textStyle(.bodyLarge)
                    .foregroundStyle(Palette.onSurface)
            }
            Text("Not showing up? Check that its network remote is turned on, or enter its address below.")
                .textStyle(.bodyMedium)
                .foregroundStyle(Palette.onSurfaceVariant)
        }
        .padding(Metrics.space4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("searching")
    }
}

/// Shown instead of [Searching] when the local network permission was refused.
private struct NotSearching: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.space1) {
            HStack(spacing: Metrics.space3) {
                Image(systemName: "wifi.slash")
                    .foregroundStyle(Palette.onSurfaceVariant)
                    .accessibilityHidden(true)
                Text("Not looking on this network")
                    .textStyle(.bodyLarge)
                    .foregroundStyle(Palette.onSurface)
            }
            Text("Without Local Network access, Clementine Remote can't find Clementine on your network. Enter its address below, or turn on Local Network in Settings.")
                .textStyle(.bodyMedium)
                .foregroundStyle(Palette.onSurfaceVariant)
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    openURL(url)
                }
            }
            .frame(minHeight: 44)
        }
        .padding(Metrics.space4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("not-searching")
    }
}

/// Addresses connected to before that match what's typed.
private struct Suggestions: View {
    let host: String
    let known: [String]
    let pick: (String) -> Void

    var body: some View {
        let matches = known.filter { $0 != host && (host.isEmpty || $0.localizedCaseInsensitiveContains(host)) }
        if !matches.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(matches.prefix(5), id: \.self) { suggestion in
                    Button {
                        pick(suggestion)
                    } label: {
                        Label(suggestion, systemImage: "clock.arrow.circlepath")
                            .textStyle(.bodyLarge)
                            .foregroundStyle(Palette.onSurface)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .padding(.horizontal, Metrics.space3)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
            .background(Palette.surfaceContainerHigh, in: .rect(cornerRadius: Metrics.shapeSmall))
        }
    }
}

/// How to pair: scan Clementine's code, with the button that opens the camera to.
private struct ScanHint: View {
    let enabled: Bool
    let scan: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: Metrics.space4) {
            Image(systemName: "qrcode")
                .font(.title2)
                .foregroundStyle(Palette.onPrimaryContainer)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Metrics.space3) {
                Text(String(
                    localized: "Quickest and safest: scan the code in Clementine's Network Remote settings.",
                    comment: "On the connect screen, beside a QR code icon and above the button that opens the camera: how to pair."))
                    .textStyle(.bodyMedium)
                    .foregroundStyle(Palette.onPrimaryContainer)
                Button(String(
                    localized: "Scan the code",
                    comment: "Button on the connect screen: opens the camera, in the app, to scan Clementine's pairing code."),
                    action: scan)
                    .buttonStyle(.borderedProminent)
                    .filledButtonTint()
                    .disabled(!enabled)
                    .accessibilityIdentifier("scanCode")
            }
            Spacer(minLength: 0)
        }
        .padding(Metrics.space4)
        .background(Palette.primaryContainer, in: .rect(cornerRadius: Metrics.shapeMedium))
        .accessibilityIdentifier("scanHint")
    }
}

/// Pairing under way, which can be stopped.
private struct PairingProgress: View {
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.space2) {
            ProgressView()
                .progressViewStyle(.linear)
            HStack {
                Text(String(localized: "Pairing with Clementine", comment: "Shown while pairing with Clementine."))
                    .textStyle(.bodyMedium)
                    .foregroundStyle(Palette.onSurface)
                Spacer()
                Button("Cancel", action: cancel)
            }
        }
        .padding(.top, Metrics.space2)
        .accessibilityIdentifier("pairing")
    }
}

/// Pairing by hand: eight numbered boxes for the eight words Clementine shows, each ticked once it
/// holds one of them, with words to pick from for the box being typed in.
private struct PairByWordsSheet: View {
    let name: String
    let again: Bool
    let pair: (String) -> Void
    /// Opens the camera, to scan Clementine's code instead.
    let scan: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var entry = WordEntry()
    @FocusState private var focused: Int?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Metrics.space4) {
                    Text(again
                        ? String(
                            localized: "Type the words shown in Clementine's Network Remote settings, or scan its code with your camera.",
                            comment: "Text of the same sheet.")
                        : String(
                            localized: "Type the eight words shown in Clementine's Network Remote settings, under Pair a device.",
                            comment: "Text of the sheet where the pairing words are typed."))
                        .textStyle(.bodyMedium)
                        .foregroundStyle(Palette.onSurfaceVariant)
                    Text(String(localized: "Pairing code", comment: "Heading over the eight boxes the pairing words are typed into."))
                        .textStyle(.labelLarge)
                        .accessibilityAddTraits(.isHeader)
                    // Two to a row, numbered across, as Clementine lists them.
                    Grid(horizontalSpacing: Metrics.space3, verticalSpacing: Metrics.space2) {
                        ForEach(0..<entry.slots.count / 2, id: \.self) { row in
                            GridRow {
                                box(row * 2)
                                box(row * 2 + 1)
                            }
                        }
                    }
                    let suggestions = WordEntry.suggestions(for: entry.slots[entry.focus], in: WordEntry.sortedPairingWords)
                    if !suggestions.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: Metrics.space2) {
                                ForEach(suggestions, id: \.self) { word in
                                    Button(word) { entry.picked(word, at: entry.focus) }
                                        .buttonStyle(.bordered)
                                }
                            }
                        }
                        .accessibilityIdentifier("pairingSuggestions")
                    }
                    Text(String(
                        localized: "Each box takes one word. Press space to go to the next box, or paste all eight words.",
                        comment: "Under the boxes the pairing words are typed into."))
                        .textStyle(.labelMedium)
                        .foregroundStyle(Palette.onSurfaceVariant)
                    VStack(spacing: Metrics.space2) {
                        Button {
                            if let code = entry.code() {
                                pair(code)
                            }
                        } label: {
                            Text(String(localized: "Pair", comment: "Button: pair with Clementine."))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .filledButtonTint()
                        .controlSize(.large)
                        .disabled(entry.code() == nil)
                        .accessibilityIdentifier("pairWords")
                        Button(String(
                            localized: "Scan the code instead",
                            comment: "Button on the sheet where the pairing words are typed: opens the camera, to scan Clementine's code."),
                            action: scan)
                        .frame(maxWidth: .infinity)
                    }
                }
                .padding(Metrics.space6)
            }
            .navigationTitle(again
                ? String(
                    localized: "Pair with \(name) again",
                    comment: "Title of the sheet where the pairing words are typed, when this device was paired with that Clementine before. The placeholder is the computer's name or address.")
                : String(
                    localized: "Pair with \(name)",
                    comment: "Title of the sheet where the pairing words are typed. The placeholder is the computer's name or address."))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
        .onAppear { focused = entry.focus }
        .onChange(of: entry.focus) { _, focus in focused = focus }
        .onChange(of: focused) { _, box in
            if let box, box != entry.focus {
                entry.focus = box
            }
        }
    }

    /// One word of the pairing code, numbered; ticked once it's one of the words codes are made of.
    private func box(_ index: Int) -> some View {
        let word = entry.slots[index]
        let last = index == entry.slots.count - 1
        return HStack(spacing: Metrics.space2) {
            Text(verbatim: "\(index + 1)")
                .textStyle(.bodyLarge)
                .foregroundStyle(Palette.onSurfaceVariant)
                .accessibilityHidden(true)
            TextField(
                String(
                    localized: "Word \(index + 1)",
                    comment: "For screen readers: one of the eight boxes the pairing words are typed into. The placeholder is its number, from 1 to 8."),
                text: Binding { word } set: { entry.typed($0, at: index) },
                prompt: Text(verbatim: ""))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.asciiCapable)
                .submitLabel(last ? .go : .next)
                .focused($focused, equals: index)
                .onSubmit {
                    if last, let code = entry.code() {
                        pair(code)
                    } else if !last {
                        entry.focus = index + 1
                    }
                }
                .accessibilityIdentifier("pairingWord\(index)")
            if RemoteKeys.pairingWords.contains(word) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, Metrics.space3)
        .frame(minHeight: 52)
        .overlay {
            RoundedRectangle(cornerRadius: 4)
                .strokeBorder(focused == index ? Palette.primary : Palette.outline, lineWidth: focused == index ? 2 : 1)
        }
    }
}

private struct Connecting: View {
    let status: RemoteSession.Status
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.space2) {
            ProgressView()
                .progressViewStyle(.linear)
            HStack {
                Text(status == .downloadingData ? "Downloading data…" : "Connecting to Clementine…")
                    .textStyle(.bodyMedium)
                    .foregroundStyle(Palette.onSurface)
                Spacer()
                Button("Cancel", action: cancel)
                    .accessibilityIdentifier("cancel")
            }
        }
        .padding(.top, Metrics.space2)
        .accessibilityIdentifier("connecting")
    }
}
