// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Strata",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [.library(name: "Strata", targets: ["Strata", "StrataObjC"]), .executable(name: "strata-tool", targets: ["StrataTool"])],
    targets: [

        .target(name: "StrataObjC", publicHeadersPath: "include"),
        .target(name: "Strata", dependencies: ["StrataObjC"],
                resources: [.copy("PrivacyInfo.xcprivacy")]),
        .systemLibrary(name: "StrataBenchSQLite", pkgConfig: "sqlite3"),
        .executableTarget(name: "StrataTool", dependencies: ["Strata", "StrataBenchSQLite"]),
        .testTarget(name: "StrataTests", dependencies: ["Strata"])
    ]
)
