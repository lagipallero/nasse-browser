// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "NasseBrowser",
    platforms: [.macOS(.v14)],
    targets: [
        // OpenVPN config checks shared by the app and the privileged helper.
        .target(
            name: "VPNConfig",
            path: "Sources/VPNConfig"
        ),
        .executableTarget(
            name: "NasseBrowser",
            dependencies: ["VPNConfig"],
            path: "Sources/NasseBrowser"
        ),
        // Runs openvpn as root (installed once, then started through a narrow sudoers rule).
        .executableTarget(
            name: "VPNHelper",
            dependencies: ["VPNConfig"],
            path: "Sources/VPNHelper"
        ),
    ]
)
