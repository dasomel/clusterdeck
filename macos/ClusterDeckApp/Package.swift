// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ClusterDeckApp",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "ClusterDeckApp", targets: ["ClusterDeckApp"])],
    targets: [
        // C module for the UniFFI header (module name must match `ClusterDeckFFIFFI`).
        .target(name: "ClusterDeckFFIFFI", path: "Sources/ClusterDeckFFIFFI", publicHeadersPath: "include"),
        // Generated UniFFI Swift bindings (gitignored, produced by scripts/gen-bindings.sh). Kept in its
        // own target so it compiles in Swift 5 mode without hand-editing the generated file.
        .target(
            name: "ClusterDeckFFI",
            dependencies: ["ClusterDeckFFIFFI"],
            path: "Sources/ClusterDeckApp/Generated",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "ClusterDeckApp",
            dependencies: ["ClusterDeckFFI"],
            path: "Sources/ClusterDeckApp",
            exclude: ["Generated"],
            linkerSettings: [
                .linkedLibrary("clusterdeck_ffi"),
                .linkedLibrary("resolv"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("Security"),
                .linkedFramework("AppKit"),
            ]
        ),
        .testTarget(name: "ClusterDeckAppTests", dependencies: ["ClusterDeckApp"], path: "Tests/ClusterDeckAppTests"),
    ]
)
