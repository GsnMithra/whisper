// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Whisper",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(
            name: "Whisper",
            path: "Sources/Whisper"
        )
    ]
)
