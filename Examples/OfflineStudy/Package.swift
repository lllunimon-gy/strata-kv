// swift-tools-version: 5.9
import Foundation
import PackageDescription

// Opt in to the sibling source directories when running from the offline bundle.
private func library(_ repository: String, revision: String) -> Package.Dependency {
    if let root = ProcessInfo.processInfo.environment["GY_LABS_ROOT"], !root.isEmpty {
        let path = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent(repository)
        return .package(name: repository, path: path.path)
    }
    return .package(url: "https://github.com/lllunimon-gy/\(repository).git", revision: revision)
}

// This is a standalone client. None of its dependencies are required by the Strata library.
let package = Package(
    name: "OfflineStudy",
    platforms: [.macOS(.v12)],
    products: [.executable(name: "offline-study", targets: ["OfflineStudy"])],
    dependencies: [
        .package(name: "Strata", path: "../.."),
        library("folio-preferences", revision: "531c76ce81bd0ac1c135ebcab4f2bfee89aa821e"),
        library("contour-disk", revision: "f9156d44367453239197f950c490e2032fb7a94b"),
        library("harbor-cache", revision: "c6db7b7927c8886d4f576e9b85d82eb924a3fc95"),
        library("pulse-monitor", revision: "4a9a81cd620f965cd3d2074d3566ee1166de7da8")
    ],
    targets: [
        .executableTarget(
            name: "OfflineStudy",
            dependencies: [
                .product(name: "Strata", package: "Strata"),
                .product(name: "Folio", package: "folio-preferences"),
                .product(name: "Contour", package: "contour-disk"),
                .product(name: "Harbor", package: "harbor-cache"),
                .product(name: "Pulse", package: "pulse-monitor")
            ])
    ]
)
