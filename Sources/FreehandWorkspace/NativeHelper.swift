import LightweightCodeRequirements
import Security
import SwiftUI

/// Only for a trusted local Preview. Its ad hoc signature binds a particular helper
/// to this build; it is not proof of publisher identity or permission to run a job.
struct NativeHelper {
    static let previewID = "com.jaredchu.FreehandWorkspace.SchedulerPreview"
    private static let identifier = previewID + ".ScheduleHelper"
    enum Failure: Error { case unavailable, mismatch }
    private let url: URL
    private let pin: Data

    private static func info(_ code: SecStaticCode) throws -> NSDictionary {
        var dictionary: CFDictionary?
        guard SecCodeCopySigningInformation(code, [], &dictionary) == errSecSuccess,
              let dictionary else { throw Failure.unavailable }
        return dictionary as NSDictionary
    }

    static func current() throws -> Self {
        var app: SecCode?, signed: SecStaticCode?
        guard SecCodeCopySelf([], &app) == errSecSuccess, let app,
              SecCodeCheckValidity(app, [], nil) == errSecSuccess,
              SecCodeCopyStaticCode(app, [], &signed) == errSecSuccess, let signed else { throw Failure.unavailable }
        let signature = try info(signed)
        guard signature[kSecCodeInfoIdentifier] as? String == previewID,
              let plist = signature[kSecCodeInfoPList] as? NSDictionary,
              let pin = plist["ScheduleHelperCDHash"] as? Data else { throw Failure.unavailable }
        return try Self(bundle: Bundle.main.bundleURL, pin: pin)
    }

    init(bundle: URL, pin: Data) throws {
        let url = bundle.appendingPathComponent("Contents/Helpers/freehand-schedule-helper")
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw Failure.unavailable }
        defer { close(fd) }
        var file = stat(), signed: SecStaticCode?
        guard fstat(fd, &file) == 0, file.st_mode & S_IFMT == S_IFREG, file.st_nlink == 1,
              file.st_uid == geteuid(), file.st_mode & 0o122 == 0o100, pin.count == 20,
              SecStaticCodeCreateWithPath(url as CFURL, [], &signed) == errSecSuccess, let signed,
              SecStaticCodeCheckValidity(signed, [], nil) == errSecSuccess else { throw Failure.mismatch }
        let signature = try Self.info(signed)
        guard signature[kSecCodeInfoIdentifier] as? String == Self.identifier,
              signature[kSecCodeInfoUnique] as? Data == pin else { throw Failure.mismatch }
        self.url = url
        self.pin = pin
    }

    enum Result: Equatable { case passed, failed, signalled(Int32) }

    /// Check again at exec, not just at lookup. Never fall back to an unconstrained launch.
    @available(macOS 14.4, *)
    func probe() throws -> Result {
        let process = Process()
        process.executableURL = url
        process.arguments = ["--probe-v1"]
        process.launchRequirement = try LaunchCodeRequirement.allOf {
            CodeDirectoryHash(pin)
            SigningIdentifier(Self.identifier)
        }
        process.environment = [:]
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        // A launch constraint violation can deliver SIGKILL after run() returned.
        guard process.terminationReason == .exit else { return .signalled(process.terminationStatus) }
        return process.terminationStatus == 0 ? .passed : .failed
    }
}

/// Single flight across tabs and windows in this Preview process. A delay is
/// not a terminal result; keep the button disabled until the helper exits.
@MainActor @Observable final class HelperCheck {
    static let shared = HelperCheck()
    enum State: String {
        case idle = "Offline test · /bin/sleep 3 only"
        case checking = "Testing helper · waiting for exit…"
        case delayed = "Still waiting · outcome unknown"
        case passed = "Last test passed · sleep exited"
        case unavailable = "Cannot verify or launch helper"
        case unknown = "Test incomplete · child outcome unknown"
    }
    private(set) var state = State.idle
    var busy: Bool { [.checking, .delayed].contains(state) }

    @available(macOS 14.4, *)
    func start() {
        guard !busy else { return }
        state = .checking
        Task {
            let warning = Task {
                try await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                state = .delayed
            }
            defer { warning.cancel() }
            let result = await Task.detached {
                do {
                    let helper = try NativeHelper.current()
                    return try helper.probe() == .passed ? State.passed : .unknown
                } catch { return State.unavailable }
            }.value
            state = result
        }
    }
}

struct HelperCheckRow: View {
    var body: some View {
        if #available(macOS 14.4, *), Bundle.main.bundleIdentifier == NativeHelper.previewID {
            let check = HelperCheck.shared
            HStack {
                Label(check.state.rawValue, systemImage: check.busy ? "waveform.path.ecg" : "wrench.and.screwdriver")
                Spacer()
                Button("Test helper") { check.start() }
                    .disabled(check.busy)
                    .help("Run a three-second sleep test. No schedule or draft is used.")
            }.font(.callout).padding(.horizontal, 16).padding(.vertical, 6)
            Divider()
        }
    }
}
