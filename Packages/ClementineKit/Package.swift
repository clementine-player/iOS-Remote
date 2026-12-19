// swift-tools-version: 6.2

import Foundation
import PackageDescription

// OpenSSL, for TLS 1.3 with a pre-shared key (Sources/CTls): built by scripts/build-openssl.sh,
// which the openssl workflow runs for the release below. With `scripts/build-openssl.sh --local`,
// the package uses the xcframework it built here instead.
let openssl: Target = {
    let local = "OpenSSL.xcframework"
    if FileManager.default.fileExists(atPath: Context.packageDirectory + "/" + local) {
        return .binaryTarget(name: "OpenSSL", path: local)
    }
    return .binaryTarget(
        name: "OpenSSL",
        url: "https://github.com/clementine-player/iOS-Remote/releases/download/openssl-4.1.1-1/OpenSSL.xcframework.zip",
        checksum: "ef345c98afa7d054298ac96420568431714aa5c3b491cb92162443db41a87ac5"
    )
}()

let package = Package(
    name: "ClementineKit",
    platforms: [.iOS(.v26), .macOS(.v26), .watchOS(.v26)],
    products: [
        .library(name: "ClementineKit", targets: ["ClementineKit"]),
        .library(name: "ClementineWatch", targets: ["ClementineWatch"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-protobuf.git", exact: "1.39.0"),
    ],
    targets: [
        .target(
            name: "ClementineKit",
            dependencies: ["CTls", .product(name: "SwiftProtobuf", package: "swift-protobuf")],
            resources: [.copy("Pairing/pairingwords.txt")],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        // TLS 1.3 with a pre-shared key over OpenSSL, for the connection to Clementine.
        .target(name: "CTls", dependencies: ["OpenSSL"]),
        openssl,
        // What the phone and the watch tell each other. Only Foundation, so the watch needn't
        // build the rest.
        .target(name: "ClementineWatch"),
        .testTarget(
            name: "ClementineKitTests",
            dependencies: ["ClementineKit", "ClementineWatch"]
        ),
    ]
)
