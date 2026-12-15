// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "ClaudeHub",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", from: "1.2.0")
    ],
    targets: [
        .executableTarget(
            name: "ClaudeHub",
            dependencies: ["SwiftTerm"],
            path: "Sources/ClaudeHub",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // What sudo runs for a password inside a ClaudeHub session — see SudoAsk.
        .executableTarget(
            name: "ClaudeHubAskpass",
            path: "Sources/ClaudeHubAskpass",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // gpg-agent's pinentry: a card PIN asked like sudo's password — see SudoAsk.
        .executableTarget(
            name: "ClaudeHubPinentry",
            path: "Sources/ClaudeHubPinentry",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
