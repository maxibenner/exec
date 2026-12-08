// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "ExecRemote",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "ExecRemote", targets: ["ExecRemote"])],
    dependencies: [
        .package(path: "../ExecTranscript"),
        .package(url: "https://github.com/stasel/WebRTC.git", exact: "158.0.0")
    ],
    targets: [
        .target(name: "ExecRemote", dependencies: ["ExecTranscript", "WebRTC"]),
        .testTarget(name: "ExecRemoteTests", dependencies: ["ExecRemote", "ExecTranscript"])
    ]
)
