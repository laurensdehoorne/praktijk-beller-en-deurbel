// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "PraktijkDeurbel",
    platforms: [.macOS(.v13)],
    targets: [
        // Pure logica zonder UI: testbaar met `swift test`.
        .target(name: "DeurbelCore"),
        // De menubalk-app zelf (AppKit + SwiftUI).
        .executableTarget(name: "PraktijkDeurbel", dependencies: ["DeurbelCore"]),
        .testTarget(name: "DeurbelCoreTests", dependencies: ["DeurbelCore"]),
    ]
)
