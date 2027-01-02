import ClementineKit
import SwiftUI

/// The connect screen: Clementine's hero, the Clementines found on the network, and quieter ways to
/// connect when a computer isn't listed. Progress shows on the computer's own row. With songs on
/// this phone, it offers to play them instead.
struct ConnectView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @State private var browser = ServiceBrowser()
    @State private var host = ""
    @State private var authCode = ""
    @State private var isSettingsPresented = false
    @State private var isAddressSheetPresented = false
    @State private var pairedStatus: [DiscoveredServer: Bool] = [:]
    /// The pairing modal currently presented on screen. Updated through `syncPresentation()` so a
    /// new sheet, full-screen cover or alert waits for any dismissing one to finish first.
    @State private var presentedPrompt: PairingPrompt?
    /// Keeps the pairing sheet's content populated while its slide-down animation finishes.
    @State private var sheetContent: PairingPrompt?
    /// Measured content height of the pairing chooser, so its detent fits its content.
    @State private var chooserHeight: CGFloat = 0
    @State private var pairingSheetDetent: PresentationDetent = .medium
    /// True while a pairing sheet, full-screen cover, or alert is still animating out.
    @State private var isDismissingPairingModal = false
    @State private var pendingPresentationTask: Task<Void, Never>?

    var body: some View {
        GeometryReader { geometry in
            let height = geometry.size.height + geometry.safeAreaInsets.bottom
            let landscape = geometry.size.width > height
            let fold = geometry.fold(
                layoutDirection: layoutDirection,
                size: CGSize(width: geometry.size.width, height: height))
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
                                iconSize: min(120, max(96, height - Self.portraitSpaceBelowIcon)),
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
        }
        .background(Palette.surface)
        .onAppear(perform: appeared)
        .onDisappear {
            pendingPresentationTask?.cancel()
            pendingPresentationTask = nil
            isDismissingPairingModal = false
            browser.stop()
        }
        .onChange(of: browser.servers) { _, servers in
            refreshPairedStatus()
            autoConnect(among: servers)
        }
        .onChange(of: model.pairingsVersion) { _, _ in
            refreshPairedStatus()
        }
        .onChange(of: model.session.status) { _, status in
            if status == .disconnected {
                autoConnect(among: browser.servers)
            }
        }
        .onChange(of: model.connectProgress) { old, new in
            announceProgressChange(from: old, to: new)
        }
        .onChange(of: model.pairingPrompt) { _, _ in
            syncPresentation()
        }
        .onChange(of: scenePhase) { _, phase in
            // iOS may have stopped the search while the app was in the background.
            if phase == .active {
                browser.start()
                refreshPairedStatus()
            }
        }
        .sheet(isPresented: settingsSheetPresented, onDismiss: handleLocalSheetDismiss) {
            NavigationStack {
                SettingsView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done", systemImage: "checkmark") {
                                isDismissingPairingModal = true
                                isSettingsPresented = false
                            }
                            .filledButtonTint()
                        }
                    }
            }
        }
        .sheet(isPresented: addressSheetPresented, onDismiss: handleLocalSheetDismiss) {
            EnterAddressSheet(
                initialHost: host,
                knownHosts: model.settings.knownHosts
            ) { entered in
                host = entered
                isDismissingPairingModal = true
                isAddressSheetPresented = false
                model.connect(host: entered)
            }
            .presentationBackground(Palette.surface)
            .presentationCornerRadius(Metrics.radiusXL)
        }
        .sheet(isPresented: pairingSheetPresented, onDismiss: handlePairingSheetDismiss) {
            Group {
                switch sheetContent ?? presentedPrompt {
                case .choose(let target)?:
                    PairChooserSheet(
                        target: target,
                        contentHeight: $chooserHeight,
                        onScan: {
                            model.scanCode(canScan: PairingScanner.isAvailable, returnTo: target)
                        },
                        onWords: {
                            model.pairByWords(target: target)
                        },
                        onCancel: {
                            model.pairingPrompt = nil
                        })
                case .words(let target)?:
                    PairByWordsSheet(
                        name: target.name,
                        again: target.again,
                        pair: { code in
                            model.pairingPrompt = nil
                            model.pair(code: code, at: target.endpoint, name: target.name)
                        },
                        scan: {
                            model.scanCode(canScan: PairingScanner.isAvailable, returnTo: target)
                        },
                        cancel: {
                            model.pairingPrompt = .choose(target)
                        })
                default:
                    EmptyView()
                }
            }
            .presentationBackground(Palette.surface)
            .presentationCornerRadius(Metrics.radiusXL)
            .presentationDetents(pairingSheetDetents, selection: $pairingSheetDetent)
            .onChange(of: chooserHeight) { _, newHeight in
                guard newHeight > 0, isShowingPairChooser, pairingSheetDetent != .large else { return }
                pairingSheetDetent = .height(newHeight)
            }
        }
        .fullScreenCover(isPresented: scanningPresented, onDismiss: handleScannerDismiss) {
            PairingScanner(onScanned: model.scanned)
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
        .alert(pairingAlertTitle, isPresented: pairingAlertPresented, presenting: presentedPrompt) { prompt in
            pairingAlertButtons(prompt)
        } message: { prompt in
            Text(pairingAlertMessage(prompt))
        }
        .onChange(of: model.connectProblem) { _, problem in
            // Clear any previously entered code so re-prompting doesn't prefill a rejected one.
            if problem == .authCode {
                authCode = ""
            }
        }
    }

    static let clementineVersion = "1.3"
    /// About what the rest of the screen needs in portrait besides the Clementine mark, so the
    /// mark shrinks on short screens.
    private static let portraitSpaceBelowIcon: CGFloat = 540
    /// About what the header needs besides Clementine: the settings button, the name and the
    /// space around them.
    private static let spaceAroundIcon: CGFloat = 140

    private var mainCardColor: Color {
        colorScheme == .dark ? Palette.surfaceContainerHigh : Palette.surfaceContainer
    }

    private var hairlineHeight: CGFloat {
        1 / max(displayScale, 1)
    }

    private var content: some View {
        let progress = model.connectProgress
        let busy = progress != nil
        let rows = ConnectList.rows(
            servers: browser.servers,
            paired: pairedStatus,
            progress: progress)

        return VStack(alignment: .leading, spacing: 28) {
            // Section 1: On your network
            VStack(alignment: .leading, spacing: Metrics.space2) {
                HStack {
                    Text("On your network")
                        .textStyle(.titleLarge)
                        .fontWeight(.bold)
                        .foregroundStyle(Palette.onSurface)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("Search again", systemImage: "arrow.clockwise") {
                        browser.start()
                    }
                    .labelStyle(.iconOnly)
                    .foregroundStyle(Palette.onSurfaceVariant)
                    .frame(minWidth: 44, minHeight: 44)
                    .disabled(busy)
                    .opacity(busy ? 0.45 : 1)
                    .accessibilityIdentifier("searchAgain")
                }
                .padding(.leading, Metrics.space2)

                VStack(spacing: 0) {
                    if !rows.isEmpty {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                            if index > 0 {
                                Palette.outlineVariant
                                    .frame(height: hairlineHeight)
                                    .accessibilityHidden(true)
                            }
                            ServerRow(
                                row: row,
                                dimmed: busy && !row.isBusy,
                                onSelect: {
                                    host = row.host
                                    model.connect(host: row.host, port: row.port, name: row.name)
                                },
                                onCancel: cancelProgress)
                        }
                    } else if browser.isLocalNetworkDenied {
                        NotSearching(openSettings: openSettings)
                    } else {
                        Searching()
                    }
                }
                .background(mainCardColor, in: .rect(cornerRadius: 20))
                .clipShape(.rect(cornerRadius: 20))
            }

            // Section 2: Not listed?
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle(verbatim: String(
                    localized: "Not listed?",
                    comment: "Section heading on the connect screen, above other ways to connect when a computer isn't shown under \"On your network\"."))
                    .padding(.horizontal, Metrics.space2)

                VStack(spacing: 0) {
                    SmallActionRow(
                        systemImage: "qrcode",
                        title: String(
                            localized: "Scan the code",
                            comment: "Row on the connect screen and in the pairing sheet: opens the camera, in the app, to scan Clementine's pairing code."),
                        detail: String(
                            localized: "Shown on your computer",
                            comment: "Detail line under \"Scan the code\" on the connect screen."),
                        dimmed: busy
                    ) {
                        model.scanCode(canScan: PairingScanner.isAvailable)
                    }
                    .accessibilityIdentifier("scanCode")

                    Palette.outlineVariant
                        .frame(height: hairlineHeight)
                        .accessibilityHidden(true)

                    SmallActionRow(
                        systemImage: "globe",
                        title: String(
                            localized: "Enter the address",
                            comment: "Row on the connect screen, and title of the sheet it opens, to connect by typing a computer's IP address or host name."),
                        detail: String(
                            localized: "Such as 192.168.1.20",
                            comment: "Detail line under \"Enter the address\" on the connect screen, giving an example IP address."),
                        dimmed: busy
                    ) {
                        if host.isEmpty {
                            host = model.settings.lastHost
                        }
                        isAddressSheetPresented = true
                    }
                    .accessibilityIdentifier("enterAddress")
                }
                .background(Palette.surfaceContainerLow, in: .rect(cornerRadius: Metrics.shapeMedium))
                .clipShape(.rect(cornerRadius: Metrics.shapeMedium))
            }

            // Optional Section 3: Or play what's on this phone
            if model.songsOnPhone > 0 {
                VStack(alignment: .leading, spacing: 10) {
                    SectionTitle(verbatim: String(
                        localized: "Or play what's on this phone",
                        comment: "On the connect screen, under \"Not listed?\": instead of connecting, play the music saved on the phone."))
                        .padding(.horizontal, Metrics.space2)

                    SmallActionRow(
                        systemImage: ThisDevice.systemImage,
                        title: ThisDevice.label,
                        detail: busy
                            ? String(
                                localized: "Stops connecting · \(model.songsOnPhone) songs",
                                comment: "On the connect screen while it connects, under On this phone: tapping it stops connecting to Clementine. The placeholder is how many songs are saved on the phone.")
                            : String(localized: "\(model.songsOnPhone) songs"),
                        dimmed: false,
                        action: model.playWithoutClementine)
                        .background(Palette.surfaceContainerLow, in: .rect(cornerRadius: Metrics.shapeMedium))
                        .clipShape(.rect(cornerRadius: Metrics.shapeMedium))
                        .accessibilityIdentifier("playOnPhone")
                }
            }

            // Footer
            Text("Needs Clementine \(Self.clementineVersion) or later, with Tools → Preferences → Network Remote turned on.")
                .textStyle(.labelMedium)
                .fontWeight(.regular)
                .foregroundStyle(Palette.onSurfaceVariant)
                .padding(.horizontal, Metrics.space2)
        }
        .padding(.horizontal, Metrics.space4)
        .padding(.top, Metrics.space4)
        .padding(.bottom, Metrics.space6)
    }

    private func appeared() {
        browser.start()
        refreshPairedStatus()
        model.downloads.readOnPhone()
        if host.isEmpty {
            host = model.settings.lastHost
        }
        model.autoConnect()
        syncPresentation()
    }

    private func refreshPairedStatus() {
        pairedStatus = ConnectList.pairedStatus(for: browser.servers, in: model.pairingStore)
    }

    /// While connecting automatically, connects to the last Clementine at its new address once
    /// it's found on the network, unless the user is editing an address in the sheet.
    private func autoConnect(among servers: [DiscoveredServer]) {
        guard !isAddressSheetPresented else { return }
        model.autoConnect(among: servers)
        if let endpoint = model.session.endpoint, model.session.status.isConnecting {
            host = endpoint.host
        }
    }

    private func cancelProgress() {
        model.cancelPairing()
        model.stopAutoConnecting()
        if model.session.status.isConnecting {
            model.session.disconnect()
        }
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

    private func announceProgressChange(from old: ConnectProgressTarget?, to new: ConnectProgressTarget?) {
        guard let new, old?.stage != new.stage || old?.endpoint != new.endpoint else { return }
        let matched = browser.servers.first {
            ConnectServerRow.normalizedHost($0.host) == ConnectServerRow.normalizedHost(new.endpoint.host)
                && $0.port == new.endpoint.port
        }
        let name = matched?.name ?? new.name.flatMap { $0.isEmpty ? nil : $0 } ?? new.endpoint.host
        let stageText = Self.stageText(for: new.stage)
        guard !stageText.isEmpty else { return }
        AccessibilityNotification.Announcement("\(name), \(stageText)").post()
    }

    static func stageText(for stage: ConnectServerRow.Stage) -> String {
        switch stage {
        case .idle:
            ""
        case .connecting:
            String(
                localized: "Connecting…",
                comment: "On the connect screen, on a computer's row while connecting to it.")
        case .downloadingData:
            String(localized: "Downloading data…")
        case .pairing:
            String(
                localized: "Pairing…",
                comment: "On the connect screen, on a computer's row while pairing with it.")
        }
    }

    // MARK: - Serialized modal presentation

    private var isShowingPairChooser: Bool {
        if case .choose? = sheetContent ?? presentedPrompt { return true }
        return false
    }

    private var chooserDetent: PresentationDetent {
        chooserHeight > 0 ? .height(chooserHeight) : .medium
    }

    private var pairingSheetDetents: Set<PresentationDetent> {
        isShowingPairChooser ? [chooserDetent, .large] : [.large]
    }

    /// Keeps `presentedPrompt` in sync with `model.pairingPrompt` without starting a sheet,
    /// full-screen cover or alert while another modal is still dismissing.
    private func syncPresentation() {
        guard !isDismissingPairingModal else { return }

        // Wait until Settings or Enter the address closes before presenting a pairing modal.
        // If an external pairing link arrived, close whichever local sheet is open and let its
        // onDismiss present the prompt once the dismissal animation completes.
        if isSettingsPresented || isAddressSheetPresented {
            if let current = presentedPrompt {
                beginDismiss(of: current)
            }
            if model.pairingPrompt?.supersedesLocalSheets == true {
                isDismissingPairingModal = true
                isAddressSheetPresented = false
                isSettingsPresented = false
            }
            return
        }

        let desired = model.pairingPrompt
        if presentedPrompt == desired {
            return
        }

        if presentedPrompt == nil {
            if desired?.presentationKind == .sheet {
                updatePairingSheetContent(desired)
            }
            presentedPrompt = desired
            return
        }

        if let current = presentedPrompt, let desired,
           current.presentationKind == .sheet, desired.presentationKind == .sheet
        {
            // Both chooser and word entry live in the same sheet, so switch in place.
            updatePairingSheetContent(desired)
            presentedPrompt = desired
            return
        }

        if let current = presentedPrompt {
            beginDismiss(of: current)
        }
    }

    private func updatePairingSheetContent(_ desired: PairingPrompt?) {
        sheetContent = desired
        switch desired {
        case .choose?:
            pairingSheetDetent = chooserDetent
        case .words?:
            pairingSheetDetent = .large
        default:
            break
        }
    }

    private func handleLocalSheetDismiss() {
        isDismissingPairingModal = false
        syncPresentation()
    }

    private func beginDismiss(of current: PairingPrompt) {
        let wasAlert = current.presentationKind == .alert
        presentedPrompt = nil
        isDismissingPairingModal = true
        if wasAlert {
            // SwiftUI alerts have no `onDismiss`; wait briefly for UIAlertController to finish
            // dismissing before presenting any replacement modal.
            pendingPresentationTask?.cancel()
            pendingPresentationTask = Task {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                isDismissingPairingModal = false
                syncPresentation()
            }
        }
    }

    private func handlePairingSheetDismiss() {
        sheetContent = nil
        isDismissingPairingModal = false
        syncPresentation()
    }

    private var settingsSheetPresented: Binding<Bool> {
        Binding {
            isSettingsPresented
        } set: { presented in
            if !presented, isSettingsPresented {
                isDismissingPairingModal = true
            }
            isSettingsPresented = presented
        }
    }

    private var addressSheetPresented: Binding<Bool> {
        Binding {
            isAddressSheetPresented
        } set: { presented in
            if !presented, isAddressSheetPresented {
                isDismissingPairingModal = true
            }
            isAddressSheetPresented = presented
        }
    }

    private func handleScannerDismiss() {
        isDismissingPairingModal = false
        syncPresentation()
    }

    private var problemPresented: Binding<Bool> {
        Binding {
            model.connectProblem != nil
                && !isAddressSheetPresented
                && !isSettingsPresented
                && !isDismissingPairingModal
                && presentedPrompt == nil
        } set: { presented in
            if !presented {
                model.connectProblem = nil
            }
        }
    }

    private var pairingSheetPresented: Binding<Bool> {
        Binding {
            presentedPrompt?.presentationKind == .sheet
        } set: { presented in
            if !presented, let current = presentedPrompt, current.presentationKind == .sheet {
                // Translate interactive dismissals (Cancel or swipe-down) once here.
                if case .words(let target) = current, model.pairingPrompt == .words(target) {
                    model.pairingPrompt = .choose(target)
                } else if case .choose(let target) = current, model.pairingPrompt == .choose(target) {
                    model.pairingPrompt = nil
                }
                presentedPrompt = nil
                isDismissingPairingModal = true
            }
        }
    }

    private var scanningPresented: Binding<Bool> {
        Binding {
            presentedPrompt?.presentationKind == .cover
        } set: { presented in
            if !presented, case .scanning(let returnTo)? = presentedPrompt {
                if model.pairingPrompt == .scanning(returnTo: returnTo) {
                    model.pairingPrompt = returnTo.map { .choose($0) }
                }
                presentedPrompt = nil
                isDismissingPairingModal = true
            }
        }
    }

    private var pairingAlertPresented: Binding<Bool> {
        Binding {
            presentedPrompt?.presentationKind == .alert
        } set: { presented in
            if !presented, let current = presentedPrompt, current.presentationKind == .alert {
                if model.pairingPrompt == current {
                    model.pairingPrompt = nil
                }
                beginDismiss(of: current)
            }
        }
    }

    private var pairingAlertTitle: String {
        switch presentedPrompt {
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
        case .failed?, .choose?, .words?, .scanning?, nil:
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
                localized: "This device has no camera to scan the code with. To type the words instead, pick your computer or enter the address.",
                comment: "No camera to scan Clementine's code with.")
        case .identityChanged(_, let name):
            String(
                localized: "This isn't the \(name) this device paired with. If you reinstalled Clementine on \(name), pair again.",
                comment: "Text of the same message. The placeholder is the computer's name or address.")
        case .removed(_, let name):
            String(
                localized: "This device was removed from \(name)'s paired devices. To use \(name) from this device again, pair it again.",
                comment: "Text of the same message. The placeholder is the computer's name or address.")
        case .choose, .words, .scanning:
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
    private let text: Text

    init(_ title: LocalizedStringKey) {
        self.text = Text(title)
    }

    init(verbatim title: String) {
        self.text = Text(verbatim: title)
    }

    var body: some View {
        text
            .textStyle(.labelLarge)
            .foregroundStyle(Palette.onSurfaceVariant)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A large row in "On your network": shows a computer, its paired status, or live progress with a
/// separate Cancel button.
private struct ServerRow: View {
    let row: ConnectServerRow
    let dimmed: Bool
    let onSelect: () -> Void
    let onCancel: () -> Void
    @ScaledMetric(relativeTo: .headline) private var titleSize: CGFloat = 18

    var body: some View {
        if row.isBusy {
            HStack(spacing: Metrics.space4) {
                HStack(spacing: Metrics.space4) {
                    leadingIcon
                    titleAndDetail
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("server-\(row.name)")
                Spacer(minLength: 0)
                HStack(spacing: Metrics.space2) {
                    ProgressView()
                        .tint(Palette.primary)
                        .frame(width: 20, height: 20)
                        .accessibilityHidden(true)
                    Button(action: onCancel) {
                        Text("Cancel")
                            .textStyle(.labelLarge)
                            .foregroundStyle(Palette.primary)
                            .padding(.horizontal, Metrics.space2)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("cancel")
                }
            }
            .padding(.horizontal, Metrics.space4)
            .padding(.vertical, Metrics.space3)
            .frame(minHeight: 80)
        } else {
            Button(action: onSelect) {
                HStack(spacing: Metrics.space4) {
                    leadingIcon
                    titleAndDetail
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.forward")
                        .font(.system(size: 18))
                        .foregroundStyle(Palette.onSurfaceVariant)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, Metrics.space4)
                .padding(.vertical, Metrics.space3)
                .frame(minHeight: 80)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(dimmed)
            .opacity(dimmed ? 0.45 : 1)
            .accessibilityIdentifier("server-\(row.name)")
        }
    }

    private var leadingIcon: some View {
        Image(systemName: "desktopcomputer")
            .font(.system(size: 24))
            .foregroundStyle(Palette.onPrimaryContainer)
            .frame(width: 48, height: 48)
            .background(Palette.primaryContainer, in: .circle)
            .accessibilityHidden(true)
    }

    private var titleAndDetail: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(row.name)
                .font(.system(size: titleSize, weight: .semibold))
                .foregroundStyle(Palette.onSurface)
                .lineLimit(1)
                .truncationMode(.tail)
            if row.isBusy {
                Text(ConnectView.stageText(for: row.stage))
                    .textStyle(.bodyMedium)
                    .foregroundStyle(Palette.onSurfaceVariant)
            } else if row.isPaired {
                HStack(spacing: Metrics.space1) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(Palette.primary)
                        .accessibilityHidden(true)
                    Text(String(
                        localized: "Paired · \(addressDetail)",
                        comment: "On the connect screen, on a computer's row when this device is paired with it. The placeholder is the computer's address (and port, if not the default)."))
                        .textStyle(.bodyMedium)
                        .foregroundStyle(Palette.onSurfaceVariant)
                }
            } else {
                Text(addressDetail)
                    .textStyle(.bodyMedium)
                    .foregroundStyle(Palette.onSurfaceVariant)
            }
        }
    }

    private var addressDetail: String {
        if row.port == RemoteProtocol.defaultPort {
            return row.host
        }
        return String(localized: "\(row.host) · port \(String(row.port))")
    }
}

/// A quieter row used in "Not listed?", "Or play what's on this phone", "Used before" and the
/// pairing sheet.
private struct SmallActionRow: View {
    let systemImage: String
    let title: String
    var detail: String? = nil
    var dimmed = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Metrics.space4) {
                Image(systemName: systemImage)
                    .font(.system(size: 20))
                    .foregroundStyle(Palette.onSurface)
                    .frame(width: 40, height: 40)
                    .background(Palette.secondaryContainer, in: .circle)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .textStyle(.bodyLarge)
                        .foregroundStyle(Palette.onSurface)
                    if let detail, !detail.isEmpty {
                        Text(detail)
                            .textStyle(.bodyMedium)
                            .foregroundStyle(Palette.onSurfaceVariant)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.forward")
                    .font(.system(size: 18))
                    .foregroundStyle(Palette.onSurfaceVariant)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, Metrics.space4)
            .padding(.vertical, Metrics.space3)
            .frame(minHeight: 68)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(dimmed)
        .opacity(dimmed ? 0.45 : 1)
    }
}

/// Empty state inside the "On your network" card while searching.
private struct Searching: View {
    @ScaledMetric(relativeTo: .headline) private var titleSize: CGFloat = 18

    var body: some View {
        HStack(alignment: .top, spacing: Metrics.space4) {
            ProgressView()
                .tint(Palette.primary)
                .scaleEffect(1.3)
                .frame(width: 48, height: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Metrics.space1) {
                Text("Looking for Clementine…")
                    .font(.system(size: titleSize, weight: .semibold))
                    .foregroundStyle(Palette.onSurface)
                Text(String(
                    localized: "Is it running on your computer? This phone needs to be on the same Wi-Fi.",
                    comment: "On the connect screen, under \"Looking for Clementine…\", when no Clementine has been found on the network yet."))
                    .textStyle(.bodyMedium)
                    .foregroundStyle(Palette.onSurfaceVariant)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Metrics.space4)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("searching")
    }
}

/// Shown instead of [Searching] when the local network permission was refused.
private struct NotSearching: View {
    let openSettings: () -> Void
    @ScaledMetric(relativeTo: .headline) private var titleSize: CGFloat = 18

    var body: some View {
        HStack(alignment: .top, spacing: Metrics.space4) {
            Image(systemName: "wifi.slash")
                .font(.system(size: 26))
                .foregroundStyle(Palette.primary)
                .frame(width: 48, height: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Metrics.space1) {
                Text("Local Network is off")
                    .font(.system(size: titleSize, weight: .semibold))
                    .foregroundStyle(Palette.onSurface)
                Text(String(
                    localized: "Turn it on in Settings so this app can find Clementine on your network.",
                    comment: "On the connect screen, under \"Local Network is off\", when the local network permission was refused."))
                    .textStyle(.bodyMedium)
                    .foregroundStyle(Palette.onSurfaceVariant)
                Button("Open Settings", action: openSettings)
                    .buttonStyle(.borderedProminent)
                    .filledButtonTint()
                    .frame(minHeight: 44)
                    .padding(.top, Metrics.space2)
                    .accessibilityIdentifier("openSettings")
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Metrics.space4)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("not-searching")
    }
}

/// Sheet for connecting by typing an IP address or host name, or picking one used before.
private struct EnterAddressSheet: View {
    let knownHosts: [String]
    let onConnect: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale
    @State private var draft: String
    @State private var hasEdited = false
    @FocusState private var isFocused: Bool
    @ScaledMetric(relativeTo: .title) private var titleSize: CGFloat = 24

    init(initialHost: String, knownHosts: [String], onConnect: @escaping (String) -> Void) {
        self.knownHosts = knownHosts
        self.onConnect = onConnect
        _draft = State(initialValue: initialHost)
    }

    var body: some View {
        let trimmed = draft.trimmingCharacters(in: .whitespaces)
        let suggestions = ConnectList.usedBefore(knownHosts: knownHosts, typed: draft, edited: hasEdited)
        let hairline = 1 / max(displayScale, 1)

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Metrics.space4) {
                    Text(String(
                        localized: "Enter the address",
                        comment: "Row on the connect screen, and title of the sheet it opens, to connect by typing a computer's IP address or host name."))
                        .font(.system(size: titleSize, weight: .bold))
                        .foregroundStyle(Palette.onSurface)
                        .accessibilityAddTraits(.isHeader)

                    VStack(alignment: .leading, spacing: Metrics.space2) {
                        Text("Address")
                            .textStyle(.labelLarge)
                            .foregroundStyle(Palette.onSurfaceVariant)
                        TextField("Address", text: $draft, prompt: Text(verbatim: "192.168.1.20"))
                            .textContentType(.URL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.go)
                            .focused($isFocused)
                            .onChange(of: draft) { oldValue, newValue in
                                if oldValue != newValue {
                                    hasEdited = true
                                }
                            }
                            .onSubmit {
                                if !trimmed.isEmpty {
                                    onConnect(trimmed)
                                }
                            }
                            .padding(.horizontal, Metrics.space4)
                            .frame(minHeight: 56)
                            .overlay {
                                RoundedRectangle(cornerRadius: Metrics.shapeMedium)
                                    .strokeBorder(
                                        isFocused ? Palette.primary : Palette.outline,
                                        lineWidth: isFocused ? 2 : 1)
                            }
                            .accessibilityIdentifier("address")
                    }

                    Button {
                        if !trimmed.isEmpty {
                            onConnect(trimmed)
                        }
                    } label: {
                        Text("Connect")
                            .frame(maxWidth: .infinity, minHeight: 50)
                    }
                    .buttonStyle(.borderedProminent)
                    .filledButtonTint()
                    .disabled(trimmed.isEmpty)
                    .accessibilityIdentifier("connect")

                    if !suggestions.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            SectionTitle(verbatim: String(
                                localized: "Used before",
                                comment: "Section heading in the \"Enter the address\" sheet, above addresses connected to before."))
                                .padding(.horizontal, Metrics.space2)
                                .padding(.top, Metrics.space2)

                            VStack(spacing: 0) {
                                ForEach(Array(suggestions.enumerated()), id: \.element) { index, suggestion in
                                    if index > 0 {
                                        Palette.outlineVariant
                                            .frame(height: hairline)
                                            .accessibilityHidden(true)
                                    }
                                    SmallActionRow(
                                        systemImage: "clock.arrow.circlepath",
                                        title: suggestion
                                    ) {
                                        onConnect(suggestion.trimmingCharacters(in: .whitespaces))
                                    }
                                    .accessibilityIdentifier("usedBefore-\(suggestion)")
                                }
                            }
                            .background(Palette.surfaceContainerLow, in: .rect(cornerRadius: Metrics.shapeMedium))
                            .clipShape(.rect(cornerRadius: Metrics.shapeMedium))
                        }
                    }
                }
                .padding(.horizontal, Metrics.space4)
                .padding(.bottom, Metrics.space6)
            }
            .background(Palette.surface)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .accessibilityIdentifier("enterAddressSheet")
        .onAppear {
            isFocused = true
        }
    }
}

/// Sheet for choosing how to pair with a known Clementine: scan its code or type the eight words.
private struct PairChooserSheet: View {
    let target: PairingTarget
    @Binding var contentHeight: CGFloat
    let onScan: () -> Void
    let onWords: () -> Void
    let onCancel: () -> Void
    @Environment(\.displayScale) private var displayScale
    @ScaledMetric(relativeTo: .title) private var titleSize: CGFloat = 24

    var body: some View {
        let hairline = 1 / max(displayScale, 1)
        let whereToLook = String(
            localized: "Open Tools → Preferences → Network Remote on that computer, and look under Pair a device.",
            comment: "In the pairing sheet, telling the user where to find the pairing code in Clementine on their computer.")
        let description: String = if target.needed {
            String(
                localized: "\(target.name) only connects to paired devices.",
                comment: "First sentence in the pairing sheet when Clementine refused an unpaired device. The placeholder is the computer's name (which may already start with \"Clementine on\", such as \"Clementine on Hoover\") or its address.")
                + " " + whereToLook
        } else {
            whereToLook
        }

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Metrics.space4) {
                    Text(target.again
                        ? String(
                            localized: "Pair with \(target.name) again",
                            comment: "Title of the pairing sheet and the word-entry sheet, when this device was paired with that Clementine before. The placeholder is the computer's name or address.")
                        : String(
                            localized: "Pair with \(target.name)",
                            comment: "Title of the pairing sheet and the word-entry sheet. The placeholder is the computer's name or address."))
                        .font(.system(size: titleSize, weight: .bold))
                        .foregroundStyle(Palette.onSurface)
                        .accessibilityAddTraits(.isHeader)

                    Text(description)
                        .textStyle(.bodyLarge)
                        .foregroundStyle(Palette.onSurfaceVariant)

                    VStack(spacing: 0) {
                        SmallActionRow(
                            systemImage: "qrcode",
                            title: String(
                                localized: "Scan the code",
                                comment: "Row on the connect screen and in the pairing sheet: opens the camera, in the app, to scan Clementine's pairing code."),
                            detail: String(
                                localized: "Point your camera at the screen",
                                comment: "Detail line under \"Scan the code\" in the pairing sheet."),
                            action: onScan)
                            .accessibilityIdentifier("scanCode")

                        Palette.outlineVariant
                            .frame(height: hairline)
                            .accessibilityHidden(true)

                        SmallActionRow(
                            systemImage: "keyboard",
                            title: String(
                                localized: "Type the words",
                                comment: "Row in the pairing sheet: pair with Clementine by typing the eight words it shows."),
                            detail: String(
                                localized: "Eight words, shown with the code",
                                comment: "Detail line under \"Type the words\" in the pairing sheet."),
                            action: onWords)
                            .accessibilityIdentifier("typeWords")
                    }
                    .background(Palette.surfaceContainerLow, in: .rect(cornerRadius: Metrics.shapeMedium))
                    .clipShape(.rect(cornerRadius: Metrics.shapeMedium))
                }
                .padding(.horizontal, Metrics.space4)
                .padding(.bottom, Metrics.space6)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentSize.height + geometry.contentInsets.top
            } action: { _, height in
                guard height > 0 else { return }
                let rounded = ceil(height)
                if abs(rounded - contentHeight) > 1 {
                    contentHeight = rounded
                }
            }
            .background(Palette.surface)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
            }
        }
        .accessibilityIdentifier("pairChooser")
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
    /// Cancels back to the pairing chooser.
    let cancel: () -> Void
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
            .background(Palette.surface)
            .navigationTitle(again
                ? String(
                    localized: "Pair with \(name) again",
                    comment: "Title of the pairing sheet and the word-entry sheet, when this device was paired with that Clementine before. The placeholder is the computer's name or address.")
                : String(
                    localized: "Pair with \(name)",
                    comment: "Title of the pairing sheet and the word-entry sheet. The placeholder is the computer's name or address."))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: cancel)
                }
            }
        }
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
