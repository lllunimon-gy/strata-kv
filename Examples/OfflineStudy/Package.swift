// swift-tools-version: 5.9
import PackageDescription

// This is a standalone client. None of its dependencies are required by the Strata library.
let package = Package(
    name: "OfflineStudy",
    platforms: [.macOS(.v12)],
    products: [.executable(name: "offline-study", targets: ["OfflineStudy"])],
    dependencies: [
        .package(name: "Strata", path: "../.."),
        .package(url: "https://github.com/lllunimon-gy/folio-preferences.git",
                 revision: "63c753bfc5c8c34a267f029c3ae1c8c05fcbad88"),
        .package(url: "https://github.com/lllunimon-gy/contour-disk.git",
                 revision: "80699d8aaf60f57179fa61d3102f60a2f1d0ed29"),
        .package(url: "https://github.com/lllunimon-gy/harbor-cache.git",
                 revision: "09263ab93d2f7ec46778711025d77eac200ace16"),
        .package(url: "https://github.com/lllunimon-gy/pulse-monitor.git",
                 revision: "a26514c27104367ca2ca7172d783988fe945e752")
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
