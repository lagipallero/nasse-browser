// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "NasseBrowser",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "NasseBrowser",
            path: "Sources/NasseBrowser"
        )
    ]
)
