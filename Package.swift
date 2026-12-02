// swift-tools-version: 6.0
import PackageDescription

let swiftSettings: [SwiftSetting] = [.enableUpcomingFeature("ExistentialAny")]

// Only Apple platforms take a deployment target; Linux builds with none.
#if os(macOS)
let platforms: [SupportedPlatform]? = [.macOS(.v15)]
#else
let platforms: [SupportedPlatform]? = nil
#endif

let package = Package(
    name: "headroom",
    platforms: platforms,
    products: [
        .executable(name: "headroom", targets: ["headroom"]),
        .executable(name: "headroomd", targets: ["headroomd"]),
    ],
    targets: [
        // Linux has no SDK module for SQLite; this maps the system's sqlite3.h (libsqlite3-dev). macOS imports the
        // SDK's SQLite3 module instead and never builds it.
        .systemLibrary(
            name: "CSQLite", path: "Sources/CSQLite", pkgConfig: "sqlite3", providers: [.apt(["libsqlite3-dev"])]),
        .target(
            name: "HeadroomCore",
            dependencies: [.target(name: "CSQLite", condition: .when(platforms: [.linux]))],
            swiftSettings: swiftSettings,
            linkerSettings: [.linkedLibrary("sqlite3"), .linkedFramework("IOKit", .when(platforms: [.macOS]))]
        ),
        .executableTarget(name: "headroomd", dependencies: ["HeadroomCore"], swiftSettings: swiftSettings),
        .target(name: "HeadroomCLI", dependencies: ["HeadroomCore"], swiftSettings: swiftSettings),
        .executableTarget(name: "headroom", dependencies: ["HeadroomCLI"], swiftSettings: swiftSettings),
        .testTarget(
            name: "HeadroomCoreTests", dependencies: ["HeadroomCore"], exclude: ["Fixtures"], swiftSettings: swiftSettings),
        .testTarget(name: "HeadroomCLITests", dependencies: ["HeadroomCLI", "HeadroomCore"], swiftSettings: swiftSettings),
    ]
)
