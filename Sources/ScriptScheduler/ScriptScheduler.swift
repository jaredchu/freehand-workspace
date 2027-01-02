import Darwin
import Foundation
import FreehandCore

struct SchedulerError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }

    static func posix(_ action: String, _ code: Int32 = errno) -> SchedulerError {
        SchedulerError("\(action): \(String(cString: strerror(code))).")
    }
}

// MARK: - Plan

/// The approved command and daily time. Copied into the state at enable and never edited afterwards.
struct Plan: Codable, Equatable {
    static let manifestLimit = 65_536
    static let timeouts = 1...3600

    let time, zone, executable: String
    let arguments: [String]
    let workingDirectory: String
    let timeoutSeconds: Int

    private struct Manifest: Decodable {
        let time, zone, executable: String
        let arguments: [String]
        let workingDirectory: String
        let timeoutSeconds: Int?
    }

    var schedule: NativeSchedule? {
        NativeSchedule(weekdays: Set(NativeSchedule.days), at: time, zone: zone)
    }

    static func manifest(at path: String) throws -> Plan {
        guard !path.isEmpty, !path.utf8.contains(0) else { throw SchedulerError("The manifest path is not valid.") }
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw SchedulerError.posix("Cannot open manifest \(path)") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw SchedulerError("Manifest \(path) is not a regular file.")
        }
        return try manifest(readAll(fd, limit: manifestLimit, name: "Manifest"))
    }

    static func manifest(_ data: Data) throws -> Plan {
        guard data.count <= manifestLimit else { throw SchedulerError("Manifest is larger than \(manifestLimit) bytes.") }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw SchedulerError("Manifest is not a JSON object.")
        }
        let required: Set = ["time", "zone", "executable", "arguments", "workingDirectory"]
        let keys = Set(object.keys)
        let missing = required.subtracting(keys).sorted()
        guard missing.isEmpty else { throw SchedulerError("Manifest is missing: \(missing.joined(separator: ", ")).") }
        let unknown = keys.subtracting(required).subtracting(["timeoutSeconds"]).sorted()
        guard unknown.isEmpty else { throw SchedulerError("Manifest has unknown keys: \(unknown.joined(separator: ", ")).") }
        guard let raw = try? JSONDecoder().decode(Manifest.self, from: data) else {
            throw SchedulerError("Manifest values have the wrong type. Use strings, an array of strings for arguments "
                                 + "and a whole number for timeoutSeconds.")
        }
        let plan = Plan(time: raw.time, zone: raw.zone, executable: raw.executable, arguments: raw.arguments,
                        workingDirectory: raw.workingDirectory, timeoutSeconds: raw.timeoutSeconds ?? 60)
        try plan.validate()
        return plan
    }

    /// Form only. Also applied to a stored plan, whose files may be temporarily unavailable.
    func validate() throws {
        guard NativeSchedule.validTime(time) else { throw SchedulerError("time must be HH:mm, from 00:00 to 23:59.") }
        guard schedule != nil else {
            throw SchedulerError("zone must be one of: \(NativeSchedule.zones.joined(separator: ", ")).")
        }
        guard Self.validPath(executable) else {
            throw SchedulerError("executable must be an absolute path without empty, '.' or '..' parts or control characters.")
        }
        guard Self.validPath(workingDirectory, allowRoot: true) else {
            throw SchedulerError("workingDirectory must be an absolute path without empty, '.' or '..' parts or control characters.")
        }
        guard !arguments.contains(where: { $0.utf8.contains(0) }) else { throw SchedulerError("arguments must not contain NUL.") }
        guard Self.timeouts.contains(timeoutSeconds) else {
            throw SchedulerError("timeoutSeconds must be from \(Self.timeouts.lowerBound) to \(Self.timeouts.upperBound).")
        }
    }

    /// Checked at enable and again at launch. File contents are not pinned.
    func checkFiles() throws {
        var info = stat()
        guard stat(executable, &info) == 0, info.st_mode & S_IFMT == S_IFREG, access(executable, X_OK) == 0 else {
            throw SchedulerError("\(executable) is not an executable file.")
        }
        guard stat(workingDirectory, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, access(workingDirectory, X_OK) == 0 else {
            throw SchedulerError("workingDirectory \(workingDirectory) is not an accessible directory.")
        }
    }

    static func validPath(_ path: String, allowRoot: Bool = false) -> Bool {
        if path == "/" { return allowRoot }
        let parts = path.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        guard path.utf8.count < Int(PATH_MAX), parts.count > 1, parts[0].isEmpty,
              !path.utf8.contains(where: { $0 < 32 || $0 == 127 }) else { return false }
        return parts.dropFirst().allSatisfy {
            !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8)
        }
    }
}

private func readAll(_ fd: Int32, limit: Int, name: String) throws -> Data {
    let size = 16_384
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: size)
    while true {
        let count = read(fd, &buffer, size)
        if count < 0 && errno == EINTR { continue }
        guard count >= 0 else { throw SchedulerError.posix("Cannot read \(name)") }
        if count == 0 { return data }
        data.append(contentsOf: buffer[0..<count])
        guard data.count <= limit else { throw SchedulerError("\(name) is larger than \(limit) bytes.") }
    }
}

// MARK: - State

/// One handled slot. A nil outcome is a claim without a recorded result: pending or held.
/// It is never evidence that a process is, or is not, alive.
struct Run: Codable, Equatable {
    enum Outcome: String, Codable { case missed, succeeded, failed, signaled, timedOut, notStarted }

    let id: UUID
    let slot: Int64
    let claimedAt: Int64
    var finishedAt: Int64?
    var outcome: Outcome?
    var exitCode: Int32?
    var signal: Int32?
    var detail: String?

    var valid: Bool {
        guard slot % 60 == 0, claimedAt >= slot, (finishedAt == nil) == (outcome == nil) else { return false }
        switch outcome {
        case nil, .missed, .notStarted: return exitCode == nil && signal == nil
        case .succeeded: return exitCode == 0 && signal == nil
        case .failed: return exitCode != nil && exitCode != 0 && signal == nil
        case .signaled: return exitCode == nil && signal != nil
        case .timedOut: return (exitCode == nil) != (signal == nil)
        }
    }

    mutating func finish(_ result: WorkerResult, at time: Int64) {
        finishedAt = time
        switch result {
        case .exited(let code):
            outcome = code == 0 ? .succeeded : .failed
            exitCode = code
        case .signaled(let number):
            outcome = .signaled
            signal = number
        case .timedOut(let code, let number):
            outcome = .timedOut
            exitCode = code
            signal = number
        case .notStarted(let reason):
            outcome = .notStarted
            detail = reason
        }
    }
}

struct State: Codable, Equatable {
    var format = 1
    let plan: Plan
    let enabledAt: Int64
    var disabledAt: Int64?
    var enabled = true
    /// Slots at or before this time are never considered again, whatever the clock does.
    var handledThrough: Int64
    var latest: Run?

    var held: Bool { latest.map { $0.outcome == nil } ?? false }

    /// A lost or altered run record disagrees with `handledThrough` and is refused.
    func validate() throws {
        try plan.validate()
        guard format == 1, Scheduler.clockRange.contains(enabledAt), enabled == (disabledAt == nil),
              latest?.valid != false, handledThrough == latest?.slot ?? enabledAt,
              latest == nil || handledThrough > enabledAt, Scheduler.clockRange.contains(handledThrough) else {
            throw SchedulerError("inconsistent fields")
        }
    }
}

/// An open private state directory: a permanent `lock` inode and an atomically replaced `state.json`.
final class StateDirectory {
    private static let stateName = "state.json"
    private static let lockName = "lock"
    private static let limit = 524_288

    private let fd: Int32
    private let lockWait: Double

    private init(fd: Int32, lockWait: Double) {
        self.fd = fd
        self.lockWait = lockWait
    }

    deinit { close(fd) }

    static func existing(_ path: String, lockWait: Double) throws -> StateDirectory {
        try checkPath(path)
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw SchedulerError.posix("Cannot open state directory \(path) (symbolic links are refused)") }
        let directory = StateDirectory(fd: fd, lockWait: lockWait)
        try directory.checkPrivate()
        return directory
    }

    /// Only ever makes a new directory. A partial one has no valid state, so nothing can run from it.
    static func create(_ path: String, lockWait: Double, state: () throws -> State) throws {
        try checkPath(path)
        let name = (path as NSString).lastPathComponent
        let parentPath = (path as NSString).deletingLastPathComponent
        let parent = open(parentPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { throw SchedulerError.posix("Cannot open \(parentPath) (symbolic links are refused)") }
        defer { close(parent) }
        guard mkdirat(parent, name, 0o700) == 0 else {
            if errno == EEXIST {
                throw SchedulerError("\(path) already exists. State is never reused, reset or overwritten. Choose a new directory.")
            }
            throw SchedulerError.posix("Cannot create \(path)")
        }
        do {
            let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw SchedulerError.posix("Cannot open the new directory") }
            let directory = StateDirectory(fd: fd, lockWait: lockWait)
            try directory.checkPrivate()
            let lock = openat(fd, lockName, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard lock >= 0 else { throw SchedulerError.posix("Cannot create the lock") }
            close(lock)
            try directory.locked { try directory.publish(state(), replacing: false) }
            guard fsync(parent) == 0 else { throw SchedulerError.posix("Cannot sync \(parentPath)") }
        } catch {
            throw SchedulerError("Enable did not finish: \(error) Check status for \(path). If status fails, nothing can run "
                                 + "from it. Use a different new directory to enable again.")
        }
    }

    private static func checkPath(_ path: String) throws {
        guard Plan.validPath(path) else {
            throw SchedulerError("STATE must be an absolute path without empty, '.' or '..' parts, a trailing slash or control characters.")
        }
    }

    private func checkPrivate() throws {
        var info = stat()
        var volume = statfs()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else {
            throw SchedulerError("The state directory must belong to you with mode 0700.")
        }
        guard fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw SchedulerError("The state directory must be on a local volume.")
        }
    }

    private static func checkFile(_ file: Int32, _ name: String) throws -> stat {
        var info = stat()
        // An unlocked reader may hold a just-replaced file, which then has no remaining link.
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_mode & 0o777 == 0o600, info.st_nlink <= 1 else {
            throw SchedulerError("\(name) must be your own regular file with mode 0600 and one link.")
        }
        return info
    }

    /// Held for a read and a write only, never while a child runs. Released by close, including on a crash.
    func locked<T>(_ body: () throws -> T) throws -> T {
        let lock = openat(fd, Self.lockName, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard lock >= 0 else { throw SchedulerError.posix("Cannot open the state lock. It is never recreated") }
        defer { close(lock) }
        let info = try Self.checkFile(lock, Self.lockName)
        let started = ForegroundWorker.uptime()
        while flock(lock, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw SchedulerError.posix("Cannot lock the state") }
            guard ForegroundWorker.uptime() - started < lockWait else {
                throw SchedulerError("Another command is using this state. Nothing was changed. Try again.")
            }
            usleep(10_000)
        }
        var named = stat()
        guard fstatat(fd, Self.lockName, &named, AT_SYMLINK_NOFOLLOW) == 0,
              named.st_ino == info.st_ino, named.st_dev == info.st_dev else {
            throw SchedulerError("The state lock was replaced. Nothing was changed.")
        }
        return try body()
    }

    func load() throws -> State {
        let file = openat(fd, Self.stateName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw SchedulerError.posix("Cannot open \(Self.stateName). Nothing will run from this directory") }
        defer { close(file) }
        _ = try Self.checkFile(file, Self.stateName)
        let data = try readAll(file, limit: Self.limit, name: Self.stateName)
        do {
            let state = try JSONDecoder().decode(State.self, from: data)
            try state.validate()
            return state
        } catch {
            throw SchedulerError("\(Self.stateName) is damaged or not supported. It was left unchanged and nothing will run "
                                 + "from it. Enable a new directory to schedule again.")
        }
    }

    /// Call only inside `locked`. An error after the rename may leave the new state in place.
    func publish(_ state: State, replacing: Bool = true) throws {
        try state.validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(state)
        guard data.count <= Self.limit else { throw SchedulerError("The plan is too large to store.") }
        let temp = ".state-" + UUID().uuidString
        let file = openat(fd, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw SchedulerError.posix("Cannot write state") }
        defer { close(file) }
        var renamed = false
        defer { if !renamed { unlinkat(fd, temp, 0) } }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = write(file, bytes.baseAddress! + offset, bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw SchedulerError.posix("Cannot write state") }
                offset += count
            }
        }
        guard fsync(file) == 0 else { throw SchedulerError.posix("Cannot sync state") }
        guard renameatx_np(fd, temp, fd, Self.stateName, replacing ? 0 : UInt32(RENAME_EXCL)) == 0 else {
            throw SchedulerError.posix("Cannot replace state")
        }
        renamed = true
        guard fsync(fd) == 0 else { throw SchedulerError.posix("State was replaced but the directory could not be synced") }
    }
}

// MARK: - Scheduler

struct Scheduler {
    static let clockRange: Range<Int64> = 0..<4_102_444_800
    static let grace: Int64 = 600

    enum Tick: Equatable {
        case idle, disabled
        case held(Run)
        case recorded(Run)
    }

    // Replaced only by unit tests. The command line has no way to set these.
    var now: () -> Date = { Date() }
    var worker: (Plan) throws -> WorkerResult = { try ForegroundWorker.run($0) }
    var lockWait: Double = 5

    private func clock() throws -> Int64 {
        let seconds = now().timeIntervalSince1970
        guard seconds.isFinite, seconds >= 0, seconds < Double(Self.clockRange.upperBound) else {
            throw SchedulerError("The system clock is outside the supported range.")
        }
        return Int64(seconds)
    }

    /// The newest slot after `handled` and not after `now`. Older ones are skipped, not queued.
    /// Consecutive slots are 23 to 49 hours apart, so 50 hours always holds the newest and never more than three.
    static func latestDue(_ plan: Plan, after handled: Int64, now: Int64) -> Int64? {
        let start = Date(timeIntervalSince1970: Double(max(handled, now - 50 * 3600)))
        return plan.schedule?.nextThree(after: start)
            .map { Int64($0.timeIntervalSince1970.rounded()) }
            .last(where: { $0 <= now })
    }

    func enable(_ path: String, plan: Plan) throws {
        try plan.validate()
        try plan.checkFiles()
        try StateDirectory.create(path, lockWait: lockWait) {
            let time = try clock()
            return State(plan: plan, enabledAt: time, handledThrough: time)
        }
    }

    /// Prevents new claims. A claim that already exists is left to its own runner.
    func disable(_ path: String) throws {
        let directory = try StateDirectory.existing(path, lockWait: lockWait)
        try directory.locked {
            var state = try directory.load()
            guard state.enabled else { return }
            state.enabled = false
            state.disabledAt = try clock()
            try directory.publish(state)
        }
    }

    func status(_ path: String) throws -> StatusReport {
        // No lock: state.json is only ever replaced whole.
        let state = try StateDirectory.existing(path, lockWait: lockWait).load()
        return StatusReport(state, now: try clock())
    }

    func tick(_ path: String) throws -> Tick {
        let directory = try StateDirectory.existing(path, lockWait: lockWait)
        var claimed: (run: Run, plan: Plan)?
        let early: Tick = try directory.locked {
            var state = try directory.load()
            guard state.enabled else { return .disabled }
            if let run = state.latest, state.held { return .held(run) }
            let time = try clock()
            guard let slot = Self.latestDue(state.plan, after: state.handledThrough, now: time) else { return .idle }
            var run = Run(id: UUID(), slot: slot, claimedAt: time)
            if time - slot > Self.grace {
                run.outcome = .missed
                run.finishedAt = time
                run.detail = "First seen \(time - slot) seconds after the slot. The limit is \(Self.grace). Not run."
            }
            state.latest = run
            state.handledThrough = slot
            try directory.publish(state)
            if run.outcome == nil { claimed = (run, state.plan) }
            return .recorded(run)
        }
        // Nothing launches unless the claim was published without an error.
        guard let claimed else { return early }
        do {
            let result = try worker(claimed.plan)
            return .recorded(try settle(claimed.run, result, in: directory))
        } catch {
            throw SchedulerError("Could not confirm the result of the run claimed for \(timestamp(claimed.run.slot)): \(error) "
                                 + "Check status. Unless it shows a result, this schedule is held and will not run again.")
        }
    }

    /// Changes only the matching open claim. A disable made during the run is kept.
    private func settle(_ claim: Run, _ result: WorkerResult, in directory: StateDirectory) throws -> Run {
        try directory.locked {
            var state = try directory.load()
            guard state.latest == claim else { throw SchedulerError("The stored claim no longer matches this run.") }
            var run = claim
            run.finish(result, at: try clock())
            state.latest = run
            try directory.publish(state)
            return run
        }
    }
}

// MARK: - Worker

enum WorkerResult: Equatable {
    case exited(Int32)
    case signaled(Int32)
    /// How the direct child ended after it was told to stop. Exit 0 here is still a timeout.
    case timedOut(exit: Int32?, signal: Int32?)
    case notStarted(String)
}

/// Runs one program in its own process group and returns only after the direct child is reaped.
/// Throws when the result is unknown, which leaves the claim held.
enum ForegroundWorker {
    /// Seconds awake. Stops while the Mac sleeps and ignores clock changes.
    static func uptime() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }

    static func run(_ plan: Plan, stopGrace: Double = 5) throws -> WorkerResult {
        do { try plan.checkFiles() } catch { return .notStarted("\(error)") }
        let pid: pid_t
        switch spawn(plan) {
        case .success(let child): pid = child
        case .failure(let error): return .notStarted("\(error)")
        }
        // Until the child is reaped its process and group numbers cannot be reused, so signals stay on target.
        let timedOut = try !waitForExit(pid, seconds: Double(plan.timeoutSeconds))
        if timedOut {
            send(SIGTERM, to: pid)
            _ = try waitForExit(pid, seconds: stopGrace)
            send(SIGKILL, to: pid)
        }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) != pid {
            guard errno == EINTR else { throw SchedulerError.posix("Cannot read the exit status") }
        }
        let number = status & 0x7f
        let code = (status >> 8) & 0xff
        if timedOut { return .timedOut(exit: number == 0 ? code : nil, signal: number == 0 ? nil : number) }
        return number == 0 ? .exited(code) : .signaled(number)
    }

    private static func spawn(_ plan: Plan) -> Result<pid_t, SchedulerError> {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return .failure(SchedulerError("Cannot prepare the launch.")) }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { return .failure(SchedulerError("Cannot prepare the launch.")) }
        defer { posix_spawnattr_destroy(&attributes) }

        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        var defaults = sigset_t()
        sigfillset(&defaults)
        sigdelset(&defaults, SIGKILL)
        sigdelset(&defaults, SIGSTOP)
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        let setup = [
            posix_spawn_file_actions_addchdir_np(&actions, plan.workingDirectory),
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0),
            posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0),
            posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0),
            posix_spawnattr_setpgroup(&attributes, 0),
            posix_spawnattr_setsigmask(&attributes, &noSignals),
            posix_spawnattr_setsigdefault(&attributes, &defaults),
            posix_spawnattr_setflags(&attributes, Int16(flags))
        ]
        guard setup.allSatisfy({ $0 == 0 }) else { return .failure(SchedulerError("Cannot prepare the launch.")) }

        // Nothing is inherited. HOME comes from the account record, not from this process.
        var environment = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin"]
        if let account = getpwuid(getuid()), let home = account.pointee.pw_dir {
            environment.append("HOME=" + String(cString: home))
        }
        let argv = cStrings([plan.executable] + plan.arguments)
        let envp = cStrings(environment)
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        let code = posix_spawn(&pid, plan.executable, &actions, &attributes, argv, envp)
        return code == 0 ? .success(pid) : .failure(SchedulerError.posix("Cannot start \(plan.executable)", code))
    }

    private static func cStrings(_ strings: [String]) -> [UnsafeMutablePointer<CChar>?] {
        var result: [UnsafeMutablePointer<CChar>?] = []
        for string in strings { result.append(strdup(string)) }
        result.append(nil)
        return result
    }

    /// True once the child has exited. Leaves it unreaped.
    private static func waitForExit(_ pid: pid_t, seconds: Double) throws -> Bool {
        let started = uptime()
        while true {
            var info = siginfo_t()
            if waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT | WNOHANG) != 0 {
                guard errno == EINTR else { throw SchedulerError.posix("Cannot watch the child") }
            } else if info.si_pid == pid {
                return true
            }
            if uptime() - started >= seconds { return false }
            usleep(20_000)
        }
    }

    /// The child's original group, plus the child itself if it moved to another group.
    private static func send(_ number: Int32, to pid: pid_t) {
        if getpgid(pid) != pid { kill(pid, number) }
        kill(-pid, number)
    }
}

// MARK: - Reports

private func timestamp(_ seconds: Int64) -> String {
    Date(timeIntervalSince1970: Double(seconds)).formatted(.iso8601)
}

struct RunReport: Codable, Equatable {
    let slot, result, claimedAt: String
    let finishedAt: String?
    let exitCode, signal: Int32?
    let detail: String?

    init(_ run: Run) {
        slot = timestamp(run.slot)
        result = run.outcome?.rawValue ?? "pending"
        claimedAt = timestamp(run.claimedAt)
        finishedAt = run.finishedAt.map(timestamp)
        exitCode = run.exitCode
        signal = run.signal
        detail = run.outcome == nil
            ? "No result is recorded. The run may be in progress or its runner may have been interrupted. This does not show which."
            : run.detail
    }
}

struct StatusReport: Codable, Equatable {
    let enabled, held: Bool
    let plan: Plan
    let enabledAt: String
    let disabledAt: String?
    /// Absent while disabled or held, because nothing new will run.
    let nextSlot: String?
    /// A due slot that no tick has handled. Persistent values mean nothing is ticking.
    let unhandledSlot: String?
    let clockBehind: Bool
    let latestRun: RunReport?

    init(_ state: State, now: Int64) {
        enabled = state.enabled
        held = state.held
        plan = state.plan
        enabledAt = timestamp(state.enabledAt)
        disabledAt = state.disabledAt.map(timestamp)
        clockBehind = now < state.handledThrough
        latestRun = state.latest.map(RunReport.init)
        let active = state.enabled && !state.held
        nextSlot = !active ? nil : state.plan.schedule?
            .nextThree(after: Date(timeIntervalSince1970: Double(now)),
                       claimedThrough: Date(timeIntervalSince1970: Double(state.handledThrough)))
            .first.map { timestamp(Int64($0.timeIntervalSince1970.rounded())) }
        unhandledSlot = !active ? nil : Scheduler.latestDue(state.plan, after: state.handledThrough, now: now).map(timestamp)
    }
}

struct TickReport: Codable, Equatable {
    /// idle, disabled, held or recorded.
    let tick: String
    let run: RunReport?
}

// MARK: - Command line

enum SchedulerCLI {
    static let usage = """
    Run one program once a day on this Mac.

      freehand-script-scheduler enable STATE MANIFEST.json   approve a copy of the manifest in a new directory
      freehand-script-scheduler disable STATE                stop new runs; safe to repeat
      freehand-script-scheduler status STATE                 print the recorded state
      freehand-script-scheduler tick STATE                   run the program now if a slot is due
      freehand-script-scheduler agent-plist STATE LABEL      print a launchd agent; installs nothing

    Manifest (timeoutSeconds is optional, 1 to 3600, default 60):
      {"time": "09:00", "zone": "Etc/UTC", "executable": "/usr/bin/true",
       "arguments": [], "workingDirectory": "/Users/me/example", "timeoutSeconds": 60}

    Enable
      STATE is an absolute path that does not exist yet, on a local volume, with no symbolic links. Its parent must
      exist. The plan is copied. Later manifest edits have no effect; to change a plan, disable it and enable a new
      STATE. The program file itself is not copied or pinned. The first slot is the first one after enable.
      Use one STATE per job. Two STATE directories, or a copied one, are independent and will both run.

    Timing
      Nothing runs unless something calls tick, for example the launchd agent every 60 seconds while you are logged in
      and the Mac is awake. A slot seen up to 10 minutes late still runs. Later than that, the newest slot is recorded
      as missed and not run. Older slots are skipped. A time removed by a clock change is skipped that day, and a
      repeated time runs once. Turning the clock back never repeats a handled slot.

    Runs
      The program runs directly, without a shell, with literal arguments, no input, discarded output and only PATH and
      HOME set. It must stay in the foreground and write its own logs. The timeout counts awake time. At the limit its
      process group gets TERM, then KILL 5 seconds later, and the run is recorded as timedOut. Processes it leaves in
      the background or detaches are not tracked. Disable does not stop a run that has already been claimed.

    Held
      Each slot is claimed on disk before launch. If the runner is interrupted, or the result cannot be saved, the
      claim stays pending and the schedule is held: it never retries or clears itself. Pending does not show whether
      the program is still running. Check the program's own effects, then disable and enable a new STATE.
      Missing or damaged state stops everything and is not repaired. At most one launch per slot holds while STATE
      is intact. It is not guaranteed across power loss or restored copies.

    Output is JSON on standard output, times in UTC, absent fields meaning none. Errors go to standard error.
    Exit codes: 0 done, idle, disabled or succeeded; 1 error; 2 tick recorded a miss or an unsuccessful run;
    3 tick found a pending or held claim; 64 wrong usage.

    """

    static func run(_ arguments: [String], scheduler: Scheduler = Scheduler(),
                    runner: () throws -> String = { try SchedulerCLI.currentRunner() }) -> (code: Int32, out: String, err: String) {
        do {
            switch (arguments.first ?? "", arguments.count) {
            case ("enable", 3):
                try scheduler.enable(arguments[1], plan: Plan.manifest(at: arguments[2]))
                return (0, try json(scheduler.status(arguments[1])), "")
            case ("disable", 2):
                try scheduler.disable(arguments[1])
                return (0, try json(scheduler.status(arguments[1])), "")
            case ("status", 2):
                return (0, try json(scheduler.status(arguments[1])), "")
            case ("tick", 2):
                switch try scheduler.tick(arguments[1]) {
                case .idle: return (0, try json(TickReport(tick: "idle", run: nil)), "")
                case .disabled: return (0, try json(TickReport(tick: "disabled", run: nil)), "")
                case .held(let run): return (3, try json(TickReport(tick: "held", run: RunReport(run))), "")
                case .recorded(let run):
                    return (run.outcome == .succeeded ? 0 : 2, try json(TickReport(tick: "recorded", run: RunReport(run))), "")
                }
            case ("agent-plist", 3):
                // Refuse a mistyped or damaged STATE instead of describing an agent that can only fail.
                _ = try scheduler.status(arguments[1])
                let path = try runner()
                let note = path.contains("/.build/")
                    ? "note: the runner is a build product. Copy it to a permanent place and run agent-plist from there.\n" : ""
                return (0, try agentPlist(state: arguments[1], label: arguments[2], runner: path), note)
            case ("help", 1), ("--help", 1), ("-h", 1):
                return (0, usage, "")
            default:
                return (64, "", usage)
            }
        } catch {
            return (1, "", "error: \(error)\n")
        }
    }

    static func agentPlist(state: String, label: String, runner: String) throws -> String {
        guard label.utf8.count <= 128, label.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9._\-]*/#) != nil else {
            throw SchedulerError("LABEL must start with a letter or digit and use only letters, digits, '.', '-' and '_', up to 128.")
        }
        guard Plan.validPath(state), Plan.validPath(runner) else {
            throw SchedulerError("The state and runner must both have plain absolute paths.")
        }
        let agent: [String: Any] = ["Label": label, "ProgramArguments": [runner, "tick", state],
                                    "RunAtLoad": true, "StartInterval": 60]
        let data = try PropertyListSerialization.data(fromPropertyList: agent, format: .xml, options: 0)
        return String(decoding: data, as: UTF8.self)
    }

    static func currentRunner() throws -> String {
        var size = UInt32(PATH_MAX)
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard _NSGetExecutablePath(&buffer, &size) == 0, let resolved = realpath(buffer, nil) else {
            throw SchedulerError("Cannot determine the path of this program.")
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func json(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self) + "\n"
    }
}
