import CryptoKit
import Darwin
import Foundation
import FreehandCore
import Security
import SwiftUI

struct NativeScriptPilotError: Error, Equatable {
    let text: String
    init(_ text: String) { self.text = text }

    static func posix(_ action: String, _ code: Int32 = errno) -> Self {
        Self("\(action): \(String(cString: strerror(code))).")
    }
    static func text(_ error: any Error) -> String {
        (error as? Self)?.text ?? "The script schedule could not be read or changed."
    }
}

/// The exact draft revision and command shown for approval. Held only while its review is open.
struct NativeScriptApproval: Equatable, Sendable {
    /// Same keys as the runner's manifest and as the plan in its status.
    struct Command: Codable, Equatable, Sendable {
        let time, zone, executable: String
        let arguments: [String]
        let workingDirectory: String
        let timeoutSeconds: Int

        func encoded() throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(self)
        }
        func digest() throws -> String {
            SHA256.hash(data: try encoded()).map { String(format: "%02x", $0) }.joined()
        }
    }

    let draft: UUID
    let revision: Int
    let name: String
    let access: String
    let command: Command

    init(_ item: NativeDraft) throws {
        let plan = item.plan
        if let problem = Self.problem(script: plan.kind == .script, daily: plan.weekdays.count == 7, timeout: plan.timeout) ?? plan.problem {
            throw NativeScriptPilotError(problem)
        }
        draft = item.id
        revision = item.revision
        name = plan.name
        access = plan.access.rawValue
        command = Command(time: plan.time, zone: plan.zone, executable: plan.executable,
                          arguments: plan.arguments.isEmpty ? [] : plan.arguments.components(separatedBy: "\n"),
                          workingDirectory: plan.project, timeoutSeconds: Int(plan.timeout) ?? 0)
    }

    static func problem(script: Bool, daily: Bool, timeout: String) -> String? {
        if !script { return "AI agent schedules can't be enabled yet. Only a daily script can." }
        if !daily { return "Weekly schedules can't be enabled yet. Only a script that runs every day can." }
        guard let seconds = Int(timeout), (1...3600).contains(seconds) else {
            return "To enable this script, edit its timeout to 1–3600 seconds."
        }
        return nil
    }
}

/// At most one approved daily script for this Mac account, run by launchd through the bundled runner.
/// The receipt says what was approved; the runner, the plist and launchd say what is true now.
/// All calls block for short subprocesses or file access: never call them on the main actor.
struct NativeScriptPilot: Sendable {
    static let label = "com.jaredchu.FreehandWorkspace.DailyScriptPilot"
    static let launchctl = "/bin/launchctl"
    private static let domain = "gui/\(getuid())"
    private static let service = domain + "/" + label
    private static let serviceNotFound: Int32 = 113

    struct Output: Sendable {
        let code: Int32
        var out = "", err = ""
    }

    // Tests replace these. The app always uses `system()`.
    let folder: String
    let agents: String
    let runner: @Sendable () throws -> String
    let launch: @Sendable (String, [String]) throws -> Output
    let drafts: @Sendable (String) throws -> [NativeDraft]
    var lockWait: Double = 5

    var plist: String { agents + "/" + Self.label + ".plist" }

    static func system() throws -> Self {
        // From the account record, as the runner does. Not redirected by HOME.
        guard let account = getpwuid(getuid()), let home = account.pointee.pw_dir, let resolved = realpath(home, nil) else {
            throw NativeScriptPilotError("Cannot find this account's home folder.")
        }
        defer { free(resolved) }
        let library = String(cString: resolved) + "/Library"
        return Self(folder: library + "/Application Support/Freehand Workspace/DailyScriptPilot",
                    agents: library + "/LaunchAgents",
                    runner: { try bundledRunner(Bundle.main.bundleURL, identifier: Bundle.main.bundleIdentifier) },
                    launch: { try subprocess($0, $1) },
                    drafts: { try NativeDraftStore.automatic(home: $0, allowNew: false).drafts })
    }

    // MARK: Evidence

    struct Receipt: Codable, Equatable, Sendable {
        let format: Int
        let owner: UInt32
        let label: String
        let generation: UUID
        let draft: UUID
        let revision: Int
        let name, digest, runner, state: String
        /// False until the runner confirmed the approved plan. Nothing is registered before that.
        var prepared: Bool
    }

    /// The runner's status without its command.
    struct Job: Decodable, Equatable, Sendable {
        struct Run: Decodable, Equatable, Sendable {
            let slot, result: String
            let finishedAt: String?
            let exitCode, signal: Int32?
            let detail: String?
        }
        let enabled, held, clockBehind: Bool
        let nextSlot, unhandledSlot: String?
        let latestRun: Run?
    }

    enum Evidence: Equatable, Sendable { case absent, exact, different, unknown }

    enum Phase: String, Sendable {
        case empty = "No script enabled"
        case collision = "Unmanaged item found"
        case enabled = "Enabled"
        case held = "Run pending"
        case incomplete = "Not confirmed"
        case stopping = "Disabled · Cleanup pending"
        case disabled = "Disabled"
        case notStarted = "Not enabled · Last attempt failed"
        case unknown = "Status unknown"
    }

    struct Snapshot: Equatable, Sendable {
        let receipt: Receipt?
        let file, loaded: Evidence
        var cadence: String?
        var job: Job?
        var jobProblem: String?
        var runnerMissing = false
        var stateMissing = false

        var phase: Phase {
            let clear = file == .absent && loaded == .absent
            guard let receipt else {
                if clear { return .empty }
                return file == .absent && loaded == .unknown ? .unknown : .collision
            }
            guard let job else { return !receipt.prepared && stateMissing && clear ? .notStarted : .unknown }
            if !job.enabled { return clear && !job.held ? .disabled : .stopping }
            guard receipt.prepared, !runnerMissing, file == .exact, loaded == .exact else { return .incomplete }
            return job.held ? .held : .enabled
        }
        /// Only when nothing from an earlier activation can still claim a run or remains registered.
        var canEnable: Bool { [.empty, .notStarted, .disabled].contains(phase) }
        var canDisable: Bool { receipt != nil && !canEnable }

        var explanation: String? {
            switch phase {
            case .empty, .enabled, .disabled: return nil
            case .collision:
                return "\(NativeScriptPilot.label) exists in LaunchAgents or launchd without a matching receipt. Workspace won't change it. Check and remove it yourself before enabling a script."
            case .held:
                return "No result is recorded for the claimed run. It may be in progress or interrupted. No new runs start until it has a result."
            case .incomplete:
                if runnerMissing {
                    return "The app copy used to enable this script has moved or been deleted. Disable, then enable again from the app's permanent location."
                }
                return "The plan is approved, but its macOS registration is missing, different or can't be read. It may still start, for example after the next login. Disable to prevent new runs."
            case .stopping where job?.held == true:
                return "No new runs will start. The run already claimed was not stopped and has no result yet. Check again when it ends, then finish disabling. If it was interrupted, its result never arrives and enabling stays blocked. Workspace won't reset that record. To start over, check that the script isn't running, unload \(NativeScriptPilot.label) with launchctl, then move its LaunchAgents file and the DailyScriptPilot folder out of ~/Library."
            case .stopping:
                return "No new runs will start. An idle registration remains, or its removal can't be confirmed. Finish disabling before enabling another script."
            case .notStarted: return "The earlier attempt stopped before anything was registered. Nothing will run from it."
            case .unknown: return jobProblem ?? "macOS didn't report whether a script is registered."
            }
        }
    }

    func status() throws -> Snapshot {
        try locked(LOCK_SH, creating: false) { try inspect() }
    }

    private func inspect() throws -> Snapshot {
        let receipt = try loadReceipt()
        var snapshot = Snapshot(receipt: receipt, file: fileEvidence(receipt), loaded: loadedEvidence(receipt))
        guard let receipt else { return snapshot }
        var info = stat()
        snapshot.runnerMissing = access(receipt.runner, X_OK) != 0
        snapshot.stateMissing = lstat(receipt.state + "/state.json", &info) != 0 && errno == ENOENT
        do {
            let (job, command) = try report("status", receipt, with: try runner())
            snapshot.job = job
            snapshot.cadence = "Daily · \(command.time) · \(command.zone)"
        } catch { snapshot.jobProblem = NativeScriptPilotError.text(error) }
        return snapshot
    }

    private func statePath(_ generation: UUID) -> String { folder + "/state-" + generation.uuidString }

    private func loadReceipt() throws -> Receipt? {
        guard let data = try contents(of: folder + "/receipt.json") else { return nil }
        guard let receipt = try? JSONDecoder().decode(Receipt.self, from: data), receipt.format == 1,
              receipt.owner == getuid(), receipt.label == Self.label, receipt.state == statePath(receipt.generation) else {
            throw NativeScriptPilotError("The script pilot's receipt is damaged or not supported. It was left unchanged. A script may still be enabled.")
        }
        return receipt
    }

    private func fileEvidence(_ receipt: Receipt?) -> Evidence {
        do {
            guard let data = try contents(of: plist) else { return .absent }
            return receipt.map { Self.agent(data, matches: $0) } == true ? .exact : .different
        } catch { return .different }  // Something is there, but not the private file written by enable.
    }

    private static func arguments(_ receipt: Receipt) -> [String] { [receipt.runner, "tick", receipt.state] }

    private static func agent(_ data: Data, matches receipt: Receipt) -> Bool {
        let expected: NSDictionary = ["Label": label, "ProgramArguments": arguments(receipt), "RunAtLoad": true, "StartInterval": 60]
        guard let found = try? PropertyListSerialization.propertyList(from: data, format: nil) as? NSDictionary else { return false }
        return found == expected
    }

    private func loadedEvidence(_ receipt: Receipt?) -> Evidence {
        guard let output = try? launch(Self.launchctl, ["print", Self.service]) else { return .unknown }
        if output.code == Self.serviceNotFound { return .absent }
        guard output.code == 0 else { return .unknown }
        guard let receipt else { return .different }
        guard let found = Self.registration(output.out) else { return .unknown }
        return found.path == plist && found.program == receipt.runner && found.arguments == Self.arguments(receipt) ? .exact : .different
    }

    /// Only the top-level fields of `launchctl print`. Nil when they are missing or ambiguous.
    static func registration(_ text: String) -> (path: String, program: String, arguments: [String])? {
        let lines = text.split(separator: "\n").map { line in String(line.drop(while: { $0 == "\t" || $0 == " " })) }
        guard lines.first == service + " = {" else { return nil }
        var values: [String: [String]] = [:]
        var arguments: [String]?
        var depth = 0
        var listing = false
        for line in lines {
            if line == "}" {
                depth -= 1
                listing = false
            } else if listing {
                arguments?.append(line)
            } else if line.hasSuffix("{") {
                if depth == 1, line == "arguments = {" {
                    guard arguments == nil else { return nil }
                    arguments = []
                    listing = true
                }
                depth += 1
            } else if depth == 1, let split = line.range(of: " = ") {
                values[String(line[..<split.lowerBound]), default: []].append(String(line[split.upperBound...]))
            }
        }
        guard depth == 0, let arguments, let path = values["path"], path.count == 1,
              let program = values["program"], program.count == 1 else { return nil }
        return (path[0], program[0], arguments)
    }

    private func report(_ verb: String, _ receipt: Receipt, with runner: String,
                        _ extra: [String] = []) throws -> (Job, NativeScriptApproval.Command) {
        struct Plan: Decodable { let plan: NativeScriptApproval.Command }
        let output = try launch(runner, [verb, receipt.state] + extra)
        guard output.code == 0 else {
            throw NativeScriptPilotError("The script runner refused \(verb). " + TextSafety.singleLine(String(output.err.prefix(600))))
        }
        let data = Data(output.out.utf8)
        guard let job = try? JSONDecoder().decode(Job.self, from: data),
              let command = try? JSONDecoder().decode(Plan.self, from: data).plan else {
            throw NativeScriptPilotError("The script runner's reply to \(verb) was not understood.")
        }
        guard try command.digest() == receipt.digest else {
            throw NativeScriptPilotError("The runner's stored plan is not the approved one.")
        }
        return (job, command)
    }

    // MARK: Changes

    /// Always the latest saved revision, read again. Never creates a library or a key.
    func approval(home: String, draft id: UUID, revision: Int) throws -> NativeScriptApproval {
        let items: [NativeDraft]
        do { items = try drafts(home) } catch NativeDraftAccess.passphraseRequired {
            throw NativeScriptPilotError("This library uses its original passphrase. Enabling a script from it isn't supported. Nothing was changed.")
        } catch NativeDraftAccess.keyUnavailable {
            throw NativeScriptPilotError(NativeDraftAccess.keyMessage)
        } catch {
            throw NativeScriptPilotError("Cannot open the draft library. Nothing was enabled.")
        }
        guard let item = items.first(where: { $0.id == id }), item.revision == revision else {
            throw NativeScriptPilotError("This draft was changed or deleted. Nothing was enabled. Refresh and review it again.")
        }
        return try NativeScriptApproval(item)
    }

    /// A failure after the receipt is written leaves visible evidence. Nothing is retried or rolled back.
    func enable(_ reviewed: NativeScriptApproval, home: String) throws {
        let runner = try self.runner()
        try locked(LOCK_EX, creating: true) {
            let before = try inspect()
            guard before.canEnable else {
                throw NativeScriptPilotError("Nothing was enabled. " + (before.explanation ?? "Disable the current script first."))
            }
            guard try approval(home: home, draft: reviewed.draft, revision: reviewed.revision) == reviewed else {
                throw NativeScriptPilotError("This draft no longer matches what you reviewed. Nothing was enabled.")
            }
            if let old = before.receipt {
                let archive = folder + "/receipt-" + old.generation.uuidString + ".json"
                if try contents(of: archive) == nil { try publish(JSONEncoder().encode(old), to: archive) }
            }
            let generation = UUID()
            var receipt = Receipt(format: 1, owner: getuid(), label: Self.label, generation: generation, draft: reviewed.draft,
                                  revision: reviewed.revision, name: reviewed.name, digest: try reviewed.command.digest(),
                                  runner: runner, state: statePath(generation), prepared: false)
            try publish(JSONEncoder().encode(receipt), to: folder + "/receipt.json", replacing: before.receipt != nil)

            let manifest = folder + "/manifest-" + generation.uuidString + ".json"
            try publish(reviewed.command.encoded(), to: manifest)
            defer { unlink(manifest) }
            guard try report("enable", receipt, with: runner, [manifest]).0.enabled else {
                throw NativeScriptPilotError("The runner did not confirm the plan. Nothing was registered.")
            }
            receipt.prepared = true
            try publish(JSONEncoder().encode(receipt), to: folder + "/receipt.json", replacing: true)

            let agent = try launch(runner, ["agent-plist", receipt.state, Self.label])
            guard agent.code == 0, Self.agent(Data(agent.out.utf8), matches: receipt) else {
                throw NativeScriptPilotError("The runner's launch agent was not the expected one. Nothing was registered.")
            }
            guard let directory = try Self.directory(agents, creating: true, forbidden: 0o022) else {
                throw NativeScriptPilotError("Cannot open \(agents). Nothing was registered.")
            }
            close(directory)
            try publish(Data(agent.out.utf8), to: plist)
            let output = try launch(Self.launchctl, ["bootstrap", Self.domain, plist])
            guard loadedEvidence(receipt) == .exact else {
                throw NativeScriptPilotError("macOS did not confirm the registration (launchctl exit \(output.code)). "
                                             + "The script may still start after the next login. Disable to prevent that.")
            }
        }
    }

    /// Stops new claims first. Removes the registration only when it is exactly ours and no run is pending,
    /// because unloading it would also end a claimed run.
    func disable(_ generation: UUID) throws {
        let runner = try self.runner()
        try locked(LOCK_EX, creating: false) {
            guard let receipt = try loadReceipt(), receipt.generation == generation else {
                throw NativeScriptPilotError("The enabled script changed since this status was read. Nothing was disabled. Check again.")
            }
            let job = try report("disable", receipt, with: runner).0
            guard !job.enabled else { throw NativeScriptPilotError("The runner did not confirm that the script is disabled.") }
            guard !job.held else { return }
            switch loadedEvidence(receipt) {
            case .absent: break
            case .different, .unknown:
                throw NativeScriptPilotError("New runs are stopped. The registration could not be matched, so it was left in place.")
            case .exact:
                let output = try launch(Self.launchctl, ["bootout", Self.service])
                var checks = 1
                while loadedEvidence(receipt) != .absent {
                    guard checks < 20 else {
                        throw NativeScriptPilotError("New runs are stopped. macOS did not confirm unloading the registration (launchctl exit \(output.code)).")
                    }
                    checks += 1
                    usleep(100_000)
                }
            }
            switch fileEvidence(receipt) {
            case .absent: break
            case .exact:
                guard unlink(plist) == 0 else { throw NativeScriptPilotError.posix("New runs are stopped. Cannot remove \(plist)") }
            case .different, .unknown:
                throw NativeScriptPilotError("New runs are stopped. \(plist) is not the file Workspace wrote, so it was left in place.")
            }
        }
    }

    // MARK: Files

    private static func directory(_ path: String, creating: Bool, forbidden: mode_t) throws -> Int32? {
        if creating && mkdir(path, 0o700) != 0 && errno != EEXIST { throw NativeScriptPilotError.posix("Cannot create \(path)") }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw NativeScriptPilotError.posix("Cannot open \(path)") }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & forbidden == 0 else {
            close(fd)
            throw NativeScriptPilotError("\(path) must belong to you and not be writable by others.")
        }
        return fd
    }

    /// Serializes windows and app copies. Reading never creates the folder.
    private func locked<T>(_ operation: Int32, creating: Bool, _ body: () throws -> T) throws -> T {
        if creating, let parent = try Self.directory((folder as NSString).deletingLastPathComponent, creating: true, forbidden: 0o022) {
            close(parent)
        }
        guard let fd = try Self.directory(folder, creating: creating, forbidden: 0o077) else { return try body() }
        defer { close(fd) }
        let deadline = Date().addingTimeInterval(lockWait)
        while flock(fd, operation | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, Date() < deadline else {
                throw NativeScriptPilotError("Another copy of Workspace is using the script schedule. Nothing was changed. Check again shortly.")
            }
            usleep(20_000)
        }
        return try body()
    }

    private func contents(of path: String) throws -> Data? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw NativeScriptPilotError.posix("Cannot open \(path)") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & 0o022 == 0, info.st_size <= 262_144 else {
            throw NativeScriptPilotError("\(path) is not a private file written by Workspace.")
        }
        return try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
    }

    /// Whole or not at all. An existing file is replaced only on request.
    private func publish(_ data: Data, to path: String, replacing: Bool = false) throws {
        let temp = folder + "/.pending-" + UUID().uuidString
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw NativeScriptPilotError.posix("Cannot write in \(folder)") }
        defer { close(fd) }
        var published = false
        defer { if !published { unlink(temp) } }
        let count = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard count == data.count, fsync(fd) == 0 else { throw NativeScriptPilotError.posix("Cannot write \(path)") }
        guard renamex_np(temp, path, replacing ? 0 : UInt32(RENAME_EXCL)) == 0 else {
            throw NativeScriptPilotError.posix("Cannot save \(path)")
        }
        published = true
    }

    // MARK: Runner

    /// launchd keeps using this path after the app quits, so refuse copies that may move or disappear.
    static func bundledRunner(_ bundle: URL, identifier: String?) throws -> String {
        let advice = " Open a packaged Freehand Workspace Preview from a permanent folder on this Mac's internal disk."
        guard identifier == NativeHelper.previewID, let resolved = realpath(bundle.path, nil) else {
            throw NativeScriptPilotError("This build can't run schedules: it has no bundled script runner." + advice)
        }
        defer { free(resolved) }
        let path = String(cString: resolved) + "/Contents/Helpers/freehand-script-scheduler"
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw NativeScriptPilotError("The bundled script runner is missing." + advice) }
        defer { close(fd) }
        var info = stat()
        var volume = statfs()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid(),
              info.st_mode & 0o122 == 0o100, signed(path) else {
            throw NativeScriptPilotError("The bundled script runner is not the one signed with this app." + advice)
        }
        let unusable = UInt32(MNT_IGNORE_OWNERSHIP) | UInt32(MNT_RDONLY)
        let temporary = path.contains("/AppTranslocation/") || path.hasPrefix("/private/tmp/") || path.hasPrefix("/private/var/")
        let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeIsInternalKey])
        guard fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0, volume.f_flags & unusable == 0,
              !temporary, values?.volumeIsInternal == true else {
            throw NativeScriptPilotError("A schedule can't depend on this app's current location." + advice)
        }
        return path
    }

    private static func signed(_ path: String) -> Bool {
        var code: SecStaticCode?, dictionary: CFDictionary?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, [], nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, [], &dictionary) == errSecSuccess, let dictionary else { return false }
        return (dictionary as NSDictionary)[kSecCodeInfoIdentifier] as? String == NativeHelper.previewID + ".ScriptScheduler"
    }

    /// For short commands only, never `tick`. Ended after a limit, and then the outcome is unknown.
    static func subprocess(_ executable: String, _ arguments: [String]) throws -> Output {
        final class Drain: @unchecked Sendable {
            private let done = DispatchGroup()
            private var data = Data()
            init(_ pipe: Pipe) {
                let handle = pipe.fileHandleForReading
                done.enter()
                DispatchQueue.global(qos: .userInitiated).async { [self] in
                    data = handle.readDataToEndOfFile()
                    done.leave()
                }
            }
            func text() -> String? {
                done.wait(timeout: .now() + 5) == .success ? String(decoding: data, as: UTF8.self) : nil
            }
        }
        let process = Process(), out = Pipe(), err = Pipe()
        let exited = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = err
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { throw NativeScriptPilotError("Cannot start \(executable).") }
        let output = Drain(out), errors = Drain(err)
        let name = (executable as NSString).lastPathComponent
        if exited.wait(timeout: .now() + 20) == .timedOut {
            process.terminate()
            if exited.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 2)
            }
            throw NativeScriptPilotError("\(name) did not finish in time. Its outcome is unknown.")
        }
        guard let text = output.text(), let problem = errors.text() else {
            throw NativeScriptPilotError("The reply from \(name) could not be read.")
        }
        // A signal is not an exit status.
        return Output(code: process.terminationReason == .exit ? process.terminationStatus : -1, out: text, err: problem)
    }
}

// MARK: - Model

/// One for the whole app, so windows share one status and one action at a time.
@MainActor @Observable final class NativeScriptPilotModel {
    static let shared = NativeScriptPilotModel()
    enum Activity: String { case checking = "Checking…", enabling = "Enabling…", disabling = "Disabling…" }

    private let pilot: @Sendable () throws -> NativeScriptPilot
    private(set) var activity: Activity?
    private(set) var snapshot: NativeScriptPilot.Snapshot?
    private(set) var checked: Date?
    /// Why the last action or the last read failed.
    private(set) var message: String?

    init(pilot: @escaping @Sendable () throws -> NativeScriptPilot = { try .system() }) { self.pilot = pilot }

    var title: String {
        activity?.rawValue ?? snapshot?.phase.rawValue ?? (checked == nil ? "Not checked" : "Status unknown")
    }

    /// A draft is enabled only as the exact revision in the receipt.
    func label(for row: NativeDashboardRow) -> String {
        guard let snapshot else { return checked == nil ? "Not checked" : "Status unknown" }
        guard let receipt = snapshot.receipt else { return snapshot.phase == .empty ?"Not enabled" : "Status unknown" }
        guard receipt.draft == row.id else { return "Not enabled" }
        let title = snapshot.phase.rawValue
        return receipt.revision == row.revision ? title : "Revision \(receipt.revision): \(title)"
    }

    func review(home: String, draft: UUID, revision: Int) async throws -> NativeScriptApproval {
        try await Task.detached(priority: .userInitiated) { [pilot] in
            try pilot().approval(home: home, draft: draft, revision: revision)
        }.value
    }

    @discardableResult func refresh() -> Task<Void, Never>? { perform(.checking) { _ in } }

    @discardableResult func enable(_ approval: NativeScriptApproval, home: String) -> Task<Void, Never>? {
        perform(.enabling) { try $0.enable(approval, home: home) }
    }

    @discardableResult func disable() -> Task<Void, Never>? {
        guard let snapshot, snapshot.canDisable, let receipt = snapshot.receipt else { return nil }
        return perform(.disabling) { try $0.disable(receipt.generation) }
    }

    /// Every action ends with a fresh read, also after a failure. Nothing is retried.
    private func perform(_ next: Activity, _ operation: @escaping @Sendable (NativeScriptPilot) throws -> Void) -> Task<Void, Never>? {
        guard activity == nil else { return nil }
        activity = next
        message = nil
        return Task { [pilot] in
            let (found, problem) = await Task.detached(priority: .userInitiated) { () -> (NativeScriptPilot.Snapshot?, String?) in
                var problem: String?
                do {
                    let current = try pilot()
                    do { try operation(current) } catch { problem = NativeScriptPilotError.text(error) }
                    return (try current.status(), problem)
                } catch { return (nil, problem ?? NativeScriptPilotError.text(error)) }
            }.value
            self.snapshot = found
            self.message = problem
            self.checked = Date()
            self.activity = nil
        }
    }
}

// MARK: - Views

struct NativeScriptPilotArea: View {
    let pilot: NativeScriptPilotModel

    var body: some View {
        let snapshot = pilot.snapshot
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Label("Daily script · \(pilot.title)", systemImage: symbol).font(.headline)
                Spacer()
                if pilot.activity != nil { ProgressView().controlSize(.small) }
                Button("Check status") { pilot.refresh() }
                if snapshot?.canDisable == true {
                    Button(snapshot?.phase == .stopping ? "Finish disabling" : "Disable") { pilot.disable() }
                        .help("Stops new runs. A run that already started is not stopped.")
                }
            }.disabled(pilot.activity != nil)
            if let receipt = snapshot?.receipt {
                Text(verbatim: "\(receipt.name) · Revision \(receipt.revision)" + (snapshot?.cadence.map { " · " + $0 } ?? ""))
                    .help(receipt.draft.uuidString)
            }
            if let snapshot, let job = snapshot.job {
                if snapshot.phase == .enabled, let next = job.nextSlot { Text("Next: \(Self.local(next))") }
                Text(verbatim: "Last: " + Self.outcome(job.latestRun))
                if job.enabled && job.unhandledSlot != nil { Text("A due time has not been picked up yet.") }
                if job.clockBehind { Text("The Mac's clock is behind the last handled run. Nothing runs until it catches up.") }
            }
            if let text = snapshot?.explanation { Text(verbatim: text).foregroundStyle(.secondary) }
            if let message = pilot.message { Text(verbatim: message).foregroundStyle(.orange) }
            if let date = pilot.checked {
                Text("Checked \(date.formatted(date: .omitted, time: .standard)) · Mac local time").font(.caption).foregroundStyle(.secondary)
            }
        }
        .font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 8)
        .accessibilityElement(children: .contain).accessibilityLabel("Daily script status")
    }

    private var symbol: String {
        switch pilot.snapshot?.phase {
        case .enabled: return "checkmark.circle"
        case .held: return "hourglass"
        case .empty, .disabled, .stopping, .notStarted: return "pause.circle"
        case .collision, .incomplete: return "exclamationmark.triangle"
        case .unknown, nil: return "questionmark.circle"
        }
    }

    private static func local(_ text: String) -> String {
        guard let date = try? Date(text, strategy: .iso8601) else { return text }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    static func outcome(_ run: NativeScriptPilot.Job.Run?) -> String {
        guard let run else { return "No runs yet" }
        let result: String
        switch run.result {
        case "succeeded": result = "Succeeded"
        case "failed": result = "Failed" + (run.exitCode.map { " (exit \($0))" } ?? "")
        case "signaled": result = "Ended by signal" + (run.signal.map { " \($0)" } ?? "")
        case "timedOut": result = "Timed out"
        case "missed": result = "Missed, not run"
        case "notStarted": result = "Could not start. " + TextSafety.singleLine(run.detail ?? "")
        case "pending": result = "No result recorded"
        default: result = TextSafety.singleLine(run.result)
        }
        return local(run.slot) + " · " + result
    }
}

struct NativeScriptPilotReview: View {
    struct Request: Identifiable {
        let id = UUID()
        let home: String
        let draft: UUID
        let revision: Int
    }
    let request: Request
    let pilot: NativeScriptPilotModel
    @Environment(\.dismiss) private var dismiss
    @State private var approval: NativeScriptApproval?
    @State private var problem: String?
    @State private var attempted = false

    var body: some View {
        VStack(spacing: 0) {
            Label("Enable daily script?", systemImage: "terminal").font(.title3.bold())
                .frame(maxWidth: .infinity, alignment: .leading).padding()
            Divider()
            ScrollView {
                if let approval { details(approval) }
                else if problem == nil { ProgressView("Reading the saved draft…").padding(40) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            if let text = problem ?? (attempted ? pilot.message : nil) {
                Text(verbatim: text).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true).padding([.horizontal, .top])
            }
            HStack {
                if attempted && pilot.activity != nil { ProgressView().controlSize(.small) }
                Spacer()
                Button(attempted ? "Close" : "Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction).disabled(attempted && pilot.activity != nil)
                Button("Enable daily script") {
                    guard let approval, let task = pilot.enable(approval, home: request.home) else { return }
                    attempted = true
                    Task {
                        await task.value
                        if pilot.message == nil { dismiss() }
                    }
                }.buttonStyle(.borderedProminent).disabled(approval == nil || attempted || pilot.activity != nil)
            }.padding()
        }
        .frame(width: 600, height: 560).interactiveDismissDisabled()
        .task {
            do { approval = try await pilot.review(home: request.home, draft: request.draft, revision: request.revision) }
            catch { problem = NativeScriptPilotError.text(error) }
        }
    }

    private func details(_ approval: NativeScriptApproval) -> some View {
        let command = approval.command
        return VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: approval.name).font(.title2.bold())
            Text(verbatim: "Revision \(approval.revision) · \(approval.draft.uuidString)").font(.caption.monospaced())
            field("Runs", "Every day at \(command.time) · \(command.zone)")
            field("Executable", command.executable)
            VStack(alignment: .leading, spacing: 3) {
                Text(command.arguments.isEmpty ? "No arguments" : "Arguments · Passed literally, without a shell").bold()
                ForEach(Array(command.arguments.enumerated()), id: \.offset) { index, value in
                    Text(verbatim: "\(index + 1).  \(value)").monospaced()
                }
            }
            field("Working folder", command.workingDirectory)
            field("Timeout", "\(command.timeoutSeconds) seconds")
            Divider()
            Text("This script runs as you, with your access to this Mac. It is not sandboxed, and the draft's requested access (\(approval.access)) is not enforced.").bold()
            Text("The enabled plan is stored on this Mac without the draft library's encryption. Don't enable a command that contains secrets.")
            Text("Later draft edits don't change the enabled plan. Changes to the program file itself do take effect.")
            Text("It runs only while you're logged in and the Mac is awake, up to 10 minutes late. Missed times are not replayed. Script output is discarded.")
            Text("Disable stops new runs, not one that already started.")
        }.frame(maxWidth: .infinity, alignment: .leading).padding(20).textSelection(.enabled)
    }

    private func field(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).bold()
            Text(verbatim: value).monospaced()
        }
    }
}
