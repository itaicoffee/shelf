// swift-tools-version:6.0
import PackageDescription

let v5: [SwiftSetting] = [.swiftLanguageMode(.v5)]

let package = Package(
    name: "Shelf",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "ShelfCore", path: "Sources/ShelfCore", swiftSettings: v5),
        .executableTarget(name: "Shelf", dependencies: ["ShelfCore"], path: "Sources/Shelf", swiftSettings: v5),
        .executableTarget(name: "shelfctl", dependencies: ["ShelfCore"], path: "Sources/shelfctl", swiftSettings: v5),
        .testTarget(name: "ShelfCoreTests", dependencies: ["ShelfCore"], path: "Tests/ShelfCoreTests", swiftSettings: v5),
    ]
)
