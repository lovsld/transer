// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "NotchDrop",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "NotchDrop", path: "Sources/NotchDrop"),
        // Step 2e: UI-logic tests via `swift test` (XCTest). The executable
        // module is importable (SwiftPM ≥5.5); main.swift's top-level code
        // does not run under tests. Existing CLI subcommand suites stay in
        // test_all.sh and migrate to here piece by piece (spec: 不要一次性迁移).
        .testTarget(name: "NotchDropTests", dependencies: ["NotchDrop"],
                    path: "Tests/NotchDropTests")
    ]
)