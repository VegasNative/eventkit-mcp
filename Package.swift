// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "EventKitMCP",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "eventkit-mcp", targets: ["eventkit-mcp"])
    ],
    // Deliberately empty. Everything here is Foundation + EventKit, so there is
    // no third-party code to vet, pin or update.
    dependencies: [],
    targets: [
        .target(
            name: "EventKitMCPCore",
            path: "Sources/EventKitMCPCore"
        ),
        .executableTarget(
            name: "eventkit-mcp",
            dependencies: ["EventKitMCPCore"],
            path: "Sources/eventkit-mcp",
            linkerSettings: [
                // Embed Info.plist so macOS has a usage string to show if the
                // binary itself is ever the process asking for calendar access.
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Resources/Info.plist",
                ])
            ]
        ),
        .testTarget(
            name: "EventKitMCPTests",
            dependencies: ["EventKitMCPCore", "eventkit-mcp"],
            path: "Tests/EventKitMCPTests"
        ),
    ]
)
