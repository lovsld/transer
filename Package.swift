// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "NotchDrop",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "NotchDrop", path: "Sources/NotchDrop")
        // Step 2e: UI-logic tests live as the `kbtest` CLI subcommand
        // (Sources/NotchDrop/KnowledgeBase/KnowledgeBaseTests.swift) and run
        // from scripts/test_all.sh — this toolchain (CommandLineTools, no
        // Xcode) ships no XCTest.framework and never passes the
        // swift-testing macro plugin to test-target jobs, so `swift test`
        // cannot compile a test target here. The CLI-suite tradition
        // (searchtest/asktest/…) continues until a toolchain fix lands.
    ]
)