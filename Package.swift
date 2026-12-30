// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "NotchDrop",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "NotchDrop", path: "Sources/NotchDrop",
                          // §2: the updated CBLAS header (cblas_sgemm is
                          // deprecated in the legacy one since macOS 13.3).
                          // The macro must reach the Clang importer, which
                          // plain .define() does not do here — hence -Xcc.
                          swiftSettings: [
                            .unsafeFlags(["-Xcc", "-DACCELERATE_NEW_LAPACK"]),
                          ]),
        // Step 2f fix (§0): the toolchain is Xcode 27.3 (xcode-select
        // switched off CommandLineTools), which ships XCTest — `swift test`
        // works again. UI-logic cases migrate back from the `kbtest` CLI
        // subcommand incrementally; test_all.sh runs both suites until the
        // migration finishes.
        .testTarget(name: "NotchDropTests", dependencies: ["NotchDrop"],
                    path: "Tests/NotchDropTests")
    ]
)