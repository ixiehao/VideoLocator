// swift-tools-version: 5.9
import PackageDescription
import Foundation

let playerPath = ProcessInfo.processInfo.environment["VIDEOLOCATOR_NEXTFRAMEPLAYER_PATH"].flatMap { $0.isEmpty ? nil : $0 }
let playerDependencies: [Package.Dependency] = playerPath.map { [.package(path: $0)] } ?? []
let playerTargets: [Target.Dependency] = playerPath.map {
    [.product(name: "NextFramePlayerKit", package: URL(fileURLWithPath: $0).standardizedFileURL.lastPathComponent)]
} ?? []

let package = Package(
    name: "VideoLocator",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    dependencies: playerDependencies,
    targets: [
        .target(name: "MediaPlayback", path: "Vendor/MediaPlayback/Sources"),
        .executableTarget(name: "VideoLibrary", dependencies: ["MediaPlayback"] + playerTargets, resources: [.copy("Localization")]),
        .executableTarget(name: "VisualWorker"),
        .testTarget(name: "VideoLibraryTests", dependencies: ["VideoLibrary"])
    ]
)
