import Foundation
import LightweightCodeRequirements

// Preview only. No draft storage, IPC listener, payload parser or command selection.
// A successful exit is a receipt for this one non-forking system fixture only.
func probe() throws -> Int32 {
    guard CommandLine.arguments.dropFirst().elementsEqual(["--probe-v1"]) else { return 64 }
    guard #available(macOS 14.4, *) else { return 69 }
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sleep")
    child.arguments = ["3"]
    child.launchRequirement = try LaunchCodeRequirement.allOf { ValidationCategory(.platform) }
    child.environment = [:]
    child.currentDirectoryURL = URL(fileURLWithPath: "/")
    child.standardInput = FileHandle.nullDevice
    child.standardOutput = FileHandle.nullDevice
    child.standardError = FileHandle.nullDevice
    try child.run()
    child.waitUntilExit()
    return child.terminationReason == .exit && child.terminationStatus == 0 ? 0 : 71
}

exit((try? probe()) ?? 70)
