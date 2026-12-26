// swift-tools-version: 5.9
import PackageDescription
import Foundation

// The preview player is NextFramePlayerKit, pinned to the public Kit release
// (Kit-v0.2.2). Set VIDEOLOCATOR_NEXTFRAMEPLAYER_PATH only while developing the
// Kit itself; the default build resolves the published revision below.
let kitRevision = "07faf3ae5a20dd6d3c6cf2af4698e2e7e53428ed"
let playerPath = ProcessInfo.processInfo.environment["VIDEOLOCATOR_NEXTFRAMEPLAYER_PATH"].flatMap { $0.isEmpty ? nil : $0 }
let playerDependency: Package.Dependency = playerPath.map { .package(path: $0) }
    ?? .package(url: "https://github.com/ixiehao/NextFramePlayer.git", revision: kitRevision)
let playerPackage = playerPath.map { URL(fileURLWithPath: $0).standardizedFileURL.lastPathComponent } ?? "NextFramePlayer"

let package = Package(
    name: "VideoLocator",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    dependencies: [playerDependency],
    targets: [
        .target(name: "MediaPlayback", path: "Vendor/MediaPlayback/Sources"),
        .executableTarget(name: "VideoLibrary",
                          dependencies: ["MediaPlayback", .product(name: "NextFramePlayerKit", package: playerPackage)],
                          resources: [.copy("Localization")]),
        .executableTarget(name: "VisualWorker"),
        .testTarget(name: "VideoLibraryTests", dependencies: ["VideoLibrary"])
    ]
)
