// swift-tools-version: 5.9
import PackageDescription

// MobileDiskKit
// - NFSServer: a small NFSv3 server (plus the MOUNT protocol) that exports one folder, and a
//   small NFS client. The iOS, iPadOS and visionOS app links it to share its Documents folder.
// - MobileDiskMac: everything the Mac does with a device (USB through usbmuxd, Wi-Fi, mounting,
//   disk images, the control channel). Used by the Mac app and the command-line tool.
// - mobiledisk: the Mac command-line tool.
let package = Package(
    name: "MobileDiskKit",
    platforms: [.macOS(.v14), .iOS(.v17), .visionOS(.v1)],
    products: [
        .library(name: "NFSServer", targets: ["NFSServer"]),
        .library(name: "MobileDiskMac", targets: ["MobileDiskMac"]),
        .executable(name: "mobiledisk", targets: ["mobiledisk"]),
    ],
    targets: [
        .target(name: "NFSServer"),
        .target(name: "MobileDiskMac", dependencies: ["NFSServer"]),
        .executableTarget(name: "mobiledisk", dependencies: ["NFSServer", "MobileDiskMac"]),
        .testTarget(name: "NFSServerTests", dependencies: ["NFSServer"]),
    ]
)
