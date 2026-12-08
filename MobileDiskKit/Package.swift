// swift-tools-version: 5.9
import PackageDescription

// MobileDiskKit
// - NFSServer: a small NFSv3 server (plus the MOUNT protocol) that exports one folder. The iOS,
//   iPadOS and visionOS app links it to share its Documents folder; the Mac tool links it too, so
//   the server can be tested on a Mac.
// - mobiledisk: the Mac command-line tool. It reaches the app over USB (through usbmuxd) or Wi-Fi
//   and mounts the disk with the Mac's built-in NFS client.
let package = Package(
    name: "MobileDiskKit",
    platforms: [.macOS(.v14), .iOS(.v17), .visionOS(.v1)],
    products: [
        .library(name: "NFSServer", targets: ["NFSServer"]),
        .executable(name: "mobiledisk", targets: ["mobiledisk"]),
    ],
    targets: [
        .target(name: "NFSServer"),
        .executableTarget(name: "mobiledisk", dependencies: ["NFSServer"]),
        .testTarget(name: "NFSServerTests", dependencies: ["NFSServer"]),
    ]
)
