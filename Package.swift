// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "FreehandWorkspace",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "freehand-workspace", targets: ["FreehandWorkspace"]),
               .executable(name: "freehand-schedule-helper", targets: ["ScheduleHelper"]),
               .executable(name: "freehand-script-scheduler", targets: ["ScriptScheduler"])],
    dependencies: [
        // Terminal emulator for the embedded resume. Needs a Swift 6.2 or later toolchain.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.99.6")
    ],
    targets: [
        // Session discovery, explicit title and project edits, journal paging and resume preparation. No UI.
        .target(name: "FreehandCore"),
        .executableTarget(name: "ScheduleHelper"),
        // Standalone daily script runner. Explicit enable and disable, one plan per state directory. No UI or installer.
        .executableTarget(name: "ScriptScheduler", dependencies: ["FreehandCore"]),
        .target(name: "ScheduleBridge", dependencies: ["FreehandCore"], path: "Tools",
                exclude: ["test_schedule_snapshot.py", "test_schedule_ask.py",
                          "prepare_schedule_cutover.py", "test_prepare_schedule_cutover.py"], resources: [.copy("schedule_snapshot.py"), .copy("schedule_ask.py")]),
        .executableTarget(name: "FreehandWorkspace",
                          dependencies: ["FreehandCore", "ScheduleBridge", .product(name: "SwiftTerm", package: "SwiftTerm")]),
        .testTarget(name: "ScheduleHelperTests", dependencies: ["ScheduleHelper"]),
        .testTarget(name: "ScriptSchedulerTests", dependencies: ["ScriptScheduler"]),
        .testTarget(name: "FreehandCoreTests", dependencies: ["FreehandCore"]),
        // Resume flow and a real PTY run with a synthetic `freehand` script.
        .testTarget(name: "FreehandWorkspaceTests", dependencies: ["FreehandWorkspace", "FreehandCore", "ScheduleBridge"])
    ]
)
