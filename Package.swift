// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "FreehandWorkspace",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "freehand-workspace", targets: ["FreehandWorkspace"])],
    targets: [.executableTarget(name: "FreehandWorkspace")]
)
