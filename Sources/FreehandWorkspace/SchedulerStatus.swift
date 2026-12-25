import Foundation
import FreehandCore
import SQLite3

/// The last state Freehand Scheduler recorded for one scheduled run (FW-013). `running` is the recorded state, not a
/// liveness check; `completed` is the Scheduler's recorded success, not a check of what the run did.
struct ScheduledRun: Hashable, Sendable {
    enum Outcome: String, Hashable, Sendable {
        case running, completed, failed, interrupted

        /// One distinct symbol per outcome, unlike the live terminal glyphs.
        var symbol: String {
            switch self {
            case .running: return "calendar.badge.clock"
            case .completed: return "checkmark.seal"
            case .failed: return "xmark.octagon"
            case .interrupted: return "stop.circle"
            }
        }

        var title: String {
            switch self {
            case .running: return "Running"
            case .completed: return "Completed"
            case .failed: return "Failed"
            case .interrupted: return "Interrupted"
            }
        }

        var note: String {
            switch self {
            case .running: return "Last recorded state; not checked live."
            case .completed: return "The Scheduler recorded success; results are not verified."
            case .failed, .interrupted: return "As recorded by Freehand Scheduler."
            }
        }
    }

    let jobID: String
    let outcome: Outcome
    let started: Date
    let finished: Date?

    var duration: TimeInterval? { finished.map { max(0, $0.timeIntervalSince(started)) } }

    /// Tooltip lines: outcome, job, start, and finish and duration when recorded.
    var details: [String] {
        func time(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .standard) }
        var lines = ["Scheduled run \(outcome.title.lowercased()). \(outcome.note)", "Job \(jobID)", "Started \(time(started))"]
        if let finished { lines.append("Finished \(time(finished))") }
        if let duration { lines.append("Duration \(Self.format(duration))") }
        return lines
    }

    /// The same facts, spoken with the row.
    var spoken: String {
        var parts = ["scheduled run \(outcome.title.lowercased())", "job \(jobID)",
                     "started \(started.formatted(date: .abbreviated, time: .shortened))"]
        if let finished { parts.append("finished \(finished.formatted(date: .abbreviated, time: .shortened))") }
        if let duration { parts.append("took \(Self.format(duration))") }
        return parts.joined(separator: ", ")
    }

    static func format(_ seconds: TimeInterval) -> String {
        Duration.seconds(Int64(seconds.rounded(.down)))
            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
    }
}

/// Only a successful scheduled result changes color on reading. A session's later interactive
/// activity does not change the result identity. Keep receipts through missing/partial ledger reads.
struct ScheduledReads {
    private let defaults: UserDefaults
    private let key: String
    private var receipts: [String: String]

    init(home: FreehandHome, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        key = "FreehandWorkspace.ReadScheduledResults.v1:" + home.path
        receipts = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
    }

    private func identity(_ run: ScheduledRun) -> String {
        // Keep existing successful-run receipts. A corrected outcome needs a fresh review.
        let key = "\(run.jobID):\(run.started.timeIntervalSinceReferenceDate.bitPattern)"
        return run.outcome == .completed ? key : "\(key):\(run.outcome.rawValue)"
    }

    func isUnread(_ run: ScheduledRun, sessionID: String) -> Bool {
        run.outcome != .running && receipts[sessionID] != identity(run)
    }

    mutating func acknowledge(_ run: ScheduledRun, sessionID: String) {
        acknowledge([sessionID: run])
    }

    /// Write one preferences update even when clearing a backlog.
    mutating func acknowledge(_ runs: [String: ScheduledRun]) {
        var changed = false
        for (id, run) in runs where isUnread(run, sessionID: id) {
            receipts[id] = identity(run)
            changed = true
        }
        if changed { defaults.set(receipts, forKey: key) }
    }
}

/// Scheduled runs by exact session ID, and which of those session folders exist under `FREEHAND_HOME`.
struct SchedulerSnapshot: Equatable, Sendable {
    var runs: [String: ScheduledRun] = [:]
    var onDisk: Set<String> = []
}

/// Reads Freehand Scheduler's run ledgers for this `FREEHAND_HOME`, offline and read-only. Only generated launch agents
/// (`io.freehand-scheduler.<suffix>.plist`) whose label, `FREEHAND_HOME` and `launchd-tick` arguments match are
/// followed, and only to the default ledger next to their config (`.freehand-scheduler/runs.sqlite3`); a config that
/// declares `state_directory` is skipped. Symlinked leaves are refused. Nothing is created, written, run or probed;
/// report and error columns are never read. Anything unexpected yields no status rather than a guess.
enum SchedulerStatus {
    static let agentPrefix = "io.freehand-scheduler."
    static let maxAgents = 32
    static let plistLimit = 64 * 1024
    static let configLimit = 256 * 1024
    static let ledgerLimit: off_t = 256 * 1024 * 1024
    static let rowLimit = 4096
    static let textLimit = 256
    static let ledgerComponents = [".freehand-scheduler", "runs.sqlite3"]

    static func launchAgentsPath(userHome: String) -> String {
        (userHome as NSString).appendingPathComponent("Library/LaunchAgents")
    }

    /// Off the main thread only. Bounded: at most `maxAgents` agents and `rowLimit` rows per ledger.
    static func read(home: FreehandHome, launchAgents: String) -> SchedulerSnapshot {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: launchAgents)) ?? [])
            .filter { agentLabel($0) != nil }
        guard names.count <= maxAgents else { return SchedulerSnapshot() }
        var ledgers: [String] = []
        var identities = Set<[UInt64]>()
        for name in names {
            guard let label = agentLabel(name), let data = readSmall(launchAgents, [name], limit: plistLimit),
                  let config = configPath(plist: data, label: label, home: home),
                  let folder = defaultStateFolder(config: config), let identity = ledgerIdentity(folder) else { continue }
            if identities.insert(identity).inserted { ledgers.append(folder) }
        }
        var counts: [String: Int] = [:]
        var eligible: [String: ScheduledRun] = [:]
        for folder in ledgers {
            guard let rows = readLedger(folder) else { return SchedulerSnapshot() }
            for (id, run) in rows {
                counts[id, default: 0] += 1
                if let run { eligible[id] = run }
            }
        }
        // A session ID recorded more than once, in any ledger or by any trigger, is ambiguous: no status.
        let runs = eligible.filter { counts[$0.key] == 1 }
        guard !runs.isEmpty else { return SchedulerSnapshot() }
        let present = (try? SessionDiscovery.sessionIDs(home: home)) ?? []
        return SchedulerSnapshot(runs: runs, onDisk: present.intersection(runs.keys))
    }

    // MARK: Launch agents

    /// `io.freehand-scheduler.<suffix>.plist` → its label, when the suffix is a valid slug.
    static func agentLabel(_ name: String) -> String? {
        guard name.hasPrefix(agentPrefix), name.hasSuffix(".plist") else { return nil }
        let label = String(name.dropLast(".plist".count))
        return isSlug(String(label.dropFirst(agentPrefix.count))) ? label : nil
    }

    /// `[a-z0-9][a-z0-9-]{0,63}`, ASCII only.
    static func isSlug(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard (1...64).contains(bytes.count) else { return false }
        return bytes.enumerated().allSatisfy { index, byte in
            (0x61...0x7A).contains(byte) || (0x30...0x39).contains(byte) || (index > 0 && byte == UInt8(ascii: "-"))
        }
    }

    static func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

    /// The absolute config path of a generated agent for this home, or nil.
    static func configPath(plist data: Data, label: String, home: FreehandHome) -> String? {
        guard let fields = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let declared = fields["Label"] as? String, same(declared, label),
              let environment = fields["EnvironmentVariables"] as? [String: Any],
              let agentHome = environment["FREEHAND_HOME"] as? String, sameHome(agentHome, home.path),
              let arguments = fields["ProgramArguments"] as? [String], arguments.count == 7,
              safeAbsolute(arguments[0]) != nil, arguments[1...4] == ["-B", "-m", "freehand_scheduler", "--config"],
              arguments[6] == "launchd-tick"
        else { return nil }
        return safeAbsolute(arguments[5])
    }

    /// The same bytes, or both resolve to the same existing folder (a symlinked home).
    static func sameHome(_ declared: String, _ home: String) -> Bool {
        guard declared.hasPrefix("/"), !TextSafety.containsControlCharacters(declared) else { return false }
        if same(declared, home) { return true }
        guard let left = realPath(declared), let right = realPath(home) else { return false }
        return same(left, right)
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(validatingUTF8: resolved)
    }

    /// Absolute, no empty, `.` or `..` components, no control characters.
    static func safeAbsolute(_ path: String) -> String? {
        guard path.hasPrefix("/"), path.utf8.count <= 1024, !TextSafety.containsControlCharacters(path) else { return nil }
        let parts = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
        return path
    }

    // MARK: Files

    /// Opens `base` (its ancestors may be symlinks), then each component with `O_NOFOLLOW`: a regular file at the end.
    static func openFile(_ base: String, _ components: [String]) -> (fd: Int32, info: stat)? {
        var fd = open(base, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        for (index, name) in components.enumerated() {
            let last = index == components.count - 1
            let next = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (last ? 0 : O_DIRECTORY))
            close(fd)
            guard next >= 0 else { return nil }
            fd = next
        }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            return nil
        }
        return (fd, info)
    }

    static func readSmall(_ base: String, _ components: [String], limit: Int) -> Data? {
        guard let (fd, info) = openFile(base, components) else { return nil }
        defer { close(fd) }
        guard info.st_size <= off_t(limit) else { return nil }
        var data = Data(count: Int(info.st_size))
        let count = data.count
        let got = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, 0) }
        return got == count ? data : nil
    }

    /// The config's folder (ancestors resolved, the config itself not followed) when the config is a regular UTF-8
    /// file that names no `state_directory` outside comments. A deliberately small check, not a TOML parser.
    static func defaultStateFolder(config: String) -> String? {
        let ns = config as NSString
        guard let folder = realPath(ns.deletingLastPathComponent),
              let data = readSmall(folder, [ns.lastPathComponent], limit: configLimit),
              let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            if trimmed.hasPrefix("#") { continue }
            // A quoted TOML key can hide a custom path in a Unicode escape.
            if trimmed.contains("state_directory") || trimmed.contains("\\u") || trimmed.contains("\\U") { return nil }
        }
        return folder
    }

    /// Device and inode of a regular, non-symlinked ledger within the size limit.
    static func ledgerIdentity(_ folder: String) -> [UInt64]? {
        guard let (fd, info) = openFile(folder, ledgerComponents) else { return nil }
        defer { close(fd) }
        // Scheduler uses SQLite's default rollback journal. Even a read-only WAL
        // connection can create -shm or -wal, so reject other formats before open.
        var header = [UInt8](repeating: 0, count: 20)
        guard info.st_size <= ledgerLimit, pread(fd, &header, 20, 0) == 20,
              header[18] == 1, header[19] == 1 else { return nil }
        return [UInt64(UInt32(bitPattern: info.st_dev)), UInt64(info.st_ino)]
    }

    // MARK: Ledger

    /// Every row with a valid session ID: its eligible run, or nil when the row is manual or malformed (it still makes
    /// that ID ambiguous). Nil when the ledger cannot be read safely.
    static func readLedger(_ folder: String) -> [(String, ScheduledRun?)]? {
        guard let before = ledgerIdentity(folder) else { return nil }
        let path = folder + "/" + ledgerComponents.joined(separator: "/")
        var db: OpaquePointer?
        defer { sqlite3_close_v2(db) }
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK,
              let db else { return nil }
        sqlite3_busy_timeout(db, 200)
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 1_048_576)
        guard sqlite3_exec(db, "PRAGMA trusted_schema = OFF", nil, nil, nil) == SQLITE_OK else { return nil }
        var budget = 200_000  // progress callbacks, 100 VM steps each
        let rows: [(String, ScheduledRun?)]? = withUnsafeMutablePointer(to: &budget) { counter in
            sqlite3_progress_handler(db, 100, { context in
                guard let left = context?.assumingMemoryBound(to: Int.self) else { return 1 }
                left.pointee -= 1
                return left.pointee < 0 ? 1 : 0
            }, counter)
            defer { sqlite3_progress_handler(db, 0, nil, nil) }
            return isTable(db) ? query(db) : nil
        }
        // What was read must still be the file checked before opening.
        guard let rows, ledgerIdentity(folder) == before else { return nil }
        return rows
    }

    private static func isTable(_ db: OpaquePointer) -> Bool {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "SELECT type FROM sqlite_master WHERE name = 'runs'", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW, text(statement, 0) == "table" else { return false }
        return sqlite3_step(statement) == SQLITE_DONE
    }

    private static func query(_ db: OpaquePointer) -> [(String, ScheduledRun?)]? {
        let sql = """
            SELECT session_id, job_id, "trigger", started_at, finished_at, status FROM runs
            WHERE session_id IS NOT NULL LIMIT \(rowLimit + 1)
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        var rows: [(String, ScheduledRun?)] = []
        var remaining = rowLimit
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                // Never infer a unique match from a truncated ledger.
                guard remaining > 0 else { return nil }
                remaining -= 1
                guard let id = text(statement, 0), SessionID.isValid(id) else { continue }
                rows.append((id, run(statement)))
            case SQLITE_DONE:
                return rows
            default:
                return nil
            }
        }
    }

    private static func run(_ statement: OpaquePointer?) -> ScheduledRun? {
        guard let job = text(statement, 1), isSlug(job), text(statement, 2) == "scheduled",
              let started = text(statement, 3).flatMap(parseTimestamp), let status = text(statement, 5) else { return nil }
        let finishedNull = sqlite3_column_type(statement, 4) == SQLITE_NULL
        let finished = text(statement, 4).flatMap(parseTimestamp)
        guard finishedNull || finished != nil, (finished ?? started) >= started else { return nil }
        let outcome: ScheduledRun.Outcome
        switch status {
        case "running" where finishedNull: outcome = .running
        case "succeeded" where finished != nil: outcome = .completed
        case "failed" where finished != nil: outcome = .failed
        case "interrupted": outcome = .interrupted
        default: return nil
        }
        return ScheduledRun(jobID: job, outcome: outcome, started: started, finished: finished)
    }

    /// A TEXT column as valid UTF-8 of at most `textLimit` bytes; nil for any other type.
    private static func text(_ statement: OpaquePointer?, _ column: Int32) -> String? {
        guard sqlite3_column_type(statement, column) == SQLITE_TEXT, let bytes = sqlite3_column_text(statement, column) else {
            return nil
        }
        let count = Int(sqlite3_column_bytes(statement, column))
        guard count <= textLimit else { return nil }
        return String(bytes: UnsafeBufferPointer(start: bytes, count: count), encoding: .utf8)
    }

    /// Exactly `YYYY-MM-DDTHH:MM:SS.ffffff+00:00` (UTC), as the Scheduler writes it.
    static func parseTimestamp(_ value: String) -> Date? {
        let bytes = Array(value.utf8)
        guard bytes.count == 32 else { return nil }
        let fixed: [Int: Character] = [4: "-", 7: "-", 10: "T", 13: ":", 16: ":", 19: ".", 26: "+", 27: "0", 28: "0",
                                       29: ":", 30: "0", 31: "0"]
        for (index, byte) in bytes.enumerated() {
            if let expected = fixed[index] {
                guard byte == expected.asciiValue else { return nil }
            } else {
                guard (0x30...0x39).contains(byte) else { return nil }
            }
        }
        func number(_ range: Range<Int>) -> Int { bytes[range].reduce(0) { $0 * 10 + Int($1 - 0x30) } }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let parts = DateComponents(year: number(0..<4), month: number(5..<7), day: number(8..<10),
                                   hour: number(11..<13), minute: number(14..<16), second: number(17..<19))
        guard let date = calendar.date(from: parts),
              calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date) == parts else { return nil }
        return date.addingTimeInterval(Double(number(20..<26)) / 1_000_000)
    }
}

/// When a Scheduler poll should reload the session list: a scheduled session folder appeared that the catalog does not
/// list (asked at most `attemptsPerSession` times, as its metadata may not be written yet), or a run recorded as running
/// has ended (its title and last activity change). Unchanged data never asks again.
struct SchedulerRefreshPolicy {
    static let attemptsPerSession = 3
    /// Remember running IDs across missed polls, even if one ledger disappears while another remains available.
    /// Only for detecting transitions: never restore a badge from this set.
    private var running: Set<String> = []
    private var attempts: [String: Int] = [:]

    /// `listed`: IDs in the committed raw catalog (hidden ones included), or nil while no catalog is committed or a
    /// Refresh is running: an ended run still asks (the store coalesces), unlisted sessions wait without using attempts.
    mutating func shouldRefresh(_ snapshot: SchedulerSnapshot, listed: Set<String>?) -> Bool {
        var refresh = false
        for (id, run) in snapshot.runs {
            if run.outcome == .running {
                running.insert(id)
            } else if running.remove(id) != nil {
                refresh = true
            }
        }
        // Dropped configurations must not accumulate unbounded history over the lifetime of the window.
        if running.count > SchedulerStatus.maxAgents * SchedulerStatus.rowLimit {
            running = Set(snapshot.runs.compactMap { $0.value.outcome == .running ? $0.key : nil })
        }
        guard let listed else { return refresh }
        var nextAttempts: [String: Int] = [:]
        for id in snapshot.onDisk where snapshot.runs[id] != nil && !listed.contains(id) {
            let tried = attempts[id, default: 0]
            if tried < Self.attemptsPerSession { refresh = true }
            nextAttempts[id] = min(tried + 1, Self.attemptsPerSession)
        }
        attempts = nextAttempts
        return refresh
    }
}
