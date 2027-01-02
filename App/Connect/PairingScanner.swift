import AVFoundation
import SwiftUI
import VisionKit

/// The camera, full screen, scanning for Clementine's pairing code. `onScanned` gets the text of
/// each new QR code it sees, and says whether it was a pairing code: if it was, the model has
/// moved on to asking whether to pair, which closes this; if not, this says so and goes on
/// scanning.
struct PairingScanner: View {
    let onScanned: (String) -> Bool

    /// Whether this device can scan: not the simulator, or a Mac.
    static var isAvailable: Bool {
        DataScannerViewController.isSupported
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var access = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var notAPairingCode = false

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                Color.black.ignoresSafeArea()
                if access == .authorized {
                    CodeScanner { text in
                        notAPairingCode = !onScanned(text)
                    }
                    .ignoresSafeArea()
                }
                VStack(alignment: .leading, spacing: Metrics.space3) {
                    Text(message)
                        .textStyle(.bodyMedium)
                        .foregroundStyle(Palette.onSurface)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if denied {
                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                openURL(url)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .filledButtonTint()
                    }
                }
                .padding(Metrics.space4)
                .background(Palette.surfaceContainerHigh, in: .rect(cornerRadius: Metrics.shapeMedium))
                .padding(Metrics.space4)
                .accessibilityIdentifier("scannerMessage")
            }
            .navigationTitle(String(
                localized: "Scan Clementine's code",
                comment: "Title of the screen showing the camera, to scan Clementine's pairing code."))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) {
                        dismiss()
                    }
                    .accessibilityIdentifier("closeScanner")
                }
            }
        }
        .task {
            if access == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .video)
                access = AVCaptureDevice.authorizationStatus(for: .video)
            }
        }
    }

    private var denied: Bool {
        access == .denied || access == .restricted
    }

    private var message: String {
        if denied {
            String(
                localized: "Clementine Remote isn't allowed to use the camera. Allow it in this app's settings to scan the code. To type the words instead, pick your computer or enter the address.",
                comment: "On the screen showing the camera, when this app isn't allowed to use it.")
        } else if notAPairingCode {
            String(
                localized: "That isn't a Clementine pairing code. Point the camera at the code in Clementine's Network Remote settings.",
                comment: "On the screen showing the camera: the camera saw a QR code, but not one of Clementine's pairing codes.")
        } else {
            String(
                localized: "Point the camera at the code in Clementine's Network Remote settings, under Pair a device.",
                comment: "On the screen showing the camera: what to point it at.")
        }
    }
}

/// VisionKit's scanner, reading QR codes and passing `onCode` each new one.
private struct CodeScanner: UIViewControllerRepresentable {
    let onCode: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        context.coordinator.onCode = onCode
        if !scanner.isScanning {
            try? scanner.startScanning()
        }
    }

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onCode: onCode)
    }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var onCode: (String) -> Void
        /// Each code once, while it stays in view.
        private var last: String?

        init(onCode: @escaping (String) -> Void) {
            self.onCode = onCode
        }

        func dataScanner(
            _ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
            allItems: [RecognizedItem]
        ) {
            for item in addedItems {
                guard case .barcode(let code) = item, let text = code.payloadStringValue, text != last else {
                    continue
                }
                last = text
                onCode(text)
            }
        }
    }
}
