import CryptoKit
import Darwin
import XCTest
@testable import FreehandWorkspace

private func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

/// The exporter's `uuid.uuid5(uuid.NAMESPACE_URL, f"io.freehand-scheduler/registry/{entry.id}")`, built without the app's own code.
private func registryID(_ id: String) -> String {
    let namespace: [UInt8] = [0x6b, 0xa7, 0xb8, 0x11, 0x9d, 0xad, 0x11, 0xd1, 0x80, 0xb4, 0x00, 0xc0, 0x4f, 0xd4, 0x30, 0xc8]
    var bytes = Array(Insecure.SHA1.hash(data: Data(namespace) + Data("io.freehand-scheduler/registry/\(id)".utf8)).prefix(16))
    bytes[6] = (bytes[6] & 0x0f) | 0x50
    bytes[8] = (bytes[8] & 0x3f) | 0x80
    return NSUUID(uuidBytes: bytes).uuidString.lowercased()
}

private func cadence(_ weekdays: [String], _ at: String, _ zone: String) -> [String: Any] {
    ["weekdays": weekdays, "at": at, "timezone": zone]
}

/// Synthetic plans, old files and timers in a disposable folder. No process is ever started.
private final class CutoverMac: @unchecked Sendable {
    static let engine = "/Applications/Preview.app/Contents/Resources/Scheduler"
    private let lock = NSLock()
    private var states: [String: [String: Any]] = [:]
    private var registered: [String: (path: String, arguments: [String])] = [:]
    private var recorded: [[String]] = []

    let root, support, agents, runner, file: String
    // Set only between calls.
    var commands: Set = ["claimed-workload", "claimed-report"]
    var runtimeMissing = false
    /// Old labels that are loaded, and those that macOS reports as disabled.
    var loaded: Set<String> = []
    var disabled: Set<String> = []

    init() throws {
        let tmp = try XCTUnwrap(realpath(ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory(), nil))
        defer { free(tmp) }
        root = String(cString: tmp) + "/" + UUID().uuidString
        support = root + "/Freehand Workspace"
        agents = root + "/LaunchAgents"
        runner = root + "/runner"
        file = root + "/plans.json"
        for folder in [root, agents] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        write(Data(), to: runner, mode: 0o700)
    }

    func remove() { try? FileManager.default.removeItem(atPath: root) }

    func write(_ data: Data, to path: String, mode: Int = 0o600) {
        XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: data, attributes: [.posixPermissions: mode]))
        XCTAssertEqual(chmod(path, mode_t(mode)), 0)
    }

    /// A clear row with its old plist and configuration in place.
    func row(_ number: Int, kind: String = "script", _ change: (inout [String: Any]) -> Void = { _ in }) -> [String: Any] {
        let id = "job-\(number)", label = "io.freehand-scheduler.\(id)", config = root + "/\(id) $HOME;.toml"
        let plist = Data("plist \(number)".utf8), settings = Data("config \(number)".utf8)
        write(plist, to: agents + "/" + label + ".plist")
        disabled.insert(label)
        var row: [String: Any] = [
            "id": id, "migrationId": registryID(id),"label": label, "kind": kind,
            "mode": "pinned-script", "disabled": true, "graceMinutes": 15, "timeoutSeconds": 7200,
            "cadence": cadence(["fri", "mon"], "08:30", "Asia/Ho_Chi_Minh"),
            "pins": ["plist": sha(plist)], "source": ["state": "matched"], "timer": "disabled",
            "ownerApproval": "not recorded", "blockers": [String]()
        ]
        if kind == "scheduler" || kind == "script" {
            write(settings, to: config)
            row["config"] = config
            row["pins"] = ["plist": sha(plist), "config": sha(settings), "script": String(repeating: "a", count: 64)]
        }
        change(&row)
        return row
    }

    func catalog(_ rows: [[String: Any]], _ change: (inout [String: Any]) -> Void = { _ in }) throws -> Data {
        var root: [String: Any] = ["schema": 1, "purpose": "Synthetic", "holdsSupplied": true, "count": rows.count, "rows": rows]
        change(&root)
        return try JSONSerialization.data(withJSONObject: root, options: .sortedKeys)
    }

    func save(_ rows: [[String: Any]], _ change: (inout [String: Any]) -> Void = { _ in }) throws {
        write(try catalog(rows, change), to: file)
    }

    var cutover: NativeCutover {
        NativeCutover(runtime: { [self] in
            if runtimeMissing { throw NativeScriptPilotError("No engine") }
            return .init(engine: Self.engine, commands: commands)
        })
    }

    var pilot: NativeScriptPilot {
        NativeScriptPilot(support: support, agents: agents, runner: { [self] in runner }, launch: { [self] in try launch($0, $1) },
                          drafts: { _ in
                              XCTFail("A migration plan must not read the draft library")
                              return []
                          }, lockWait: 0.1)
    }

    func selection(_ id: String) throws -> NativeCutover.Selection {
        let review = try cutover.open(file)
        let item = try XCTUnwrap(review.items.first { $0.row.id == id })
        return .init(cutover: cutover, path: review.path, digest: review.digest, row: item.row)
    }

    private func sync<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// Calls that change something, in order.
    var changes: [String] {
        sync { recorded.map { $0[1] }.filter { !["print", "print-disabled", "status"].contains($0) } }
    }
    func plan(_ state: String) -> NSDictionary? { sync { states[state]?["plan"] as? NSDictionary } }

    private func launch(_ executable: String, _ arguments: [String]) throws -> NativeScriptPilot.Output {
        try sync {
            recorded.append([executable] + arguments)
            if executable == NativeScriptPilot.launchctl { return try launchd(arguments) }
            return try run(arguments)
        }
    }

    private func launchd(_ arguments: [String]) throws -> NativeScriptPilot.Output {
        let label = (arguments[1] as NSString).lastPathComponent
        if label.hasPrefix("io.freehand-scheduler.") { XCTAssertEqual(arguments[0], "print", "The old timer must never be changed") }
        switch arguments[0] {
        case "print-disabled":
            return .init(code: 0, out: "disabled services = {\n" + disabled.sorted().map { "\t\"\($0)\" => disabled\n" }.joined() + "}\n")
        case "print":
            if loaded.contains(label) { return .init(code: 0) }
            guard let job = registered[label] else { return .init(code: 113) }
            return .init(code: 0, out: "\(arguments[1]) = {\n\tpath = \(job.path)\n\tprogram = \(job.arguments[0])\n\targuments = {\n"
                         + job.arguments.map { "\t\t\($0)\n" }.joined() + "\t}\n}\n")
        case "bootstrap":
            let agent = try PropertyListSerialization.propertyList(from: Data(contentsOf: URL(fileURLWithPath: arguments[2])), format: nil)
            let values = try XCTUnwrap(agent as? [String: Any])
            registered[try XCTUnwrap(values["Label"] as? String)] = (arguments[2], values["ProgramArguments"] as? [String] ?? [])
            return .init(code: 0)
        case "bootout":
            registered[label] = nil
            return .init(code: 0)
        default:
            XCTFail("Unexpected launchctl \(arguments)")
            return .init(code: 64)
        }
    }

    private func run(_ arguments: [String]) throws -> NativeScriptPilot.Output {
        let state = arguments[1]
        switch arguments[0] {
        case "enable":
            let plan = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: arguments[2])))
            try FileManager.default.createDirectory(atPath: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            write(Data(), to: state + "/state.json")
            states[state] = ["enabled": true, "held": false, "clockBehind": false, "plan": plan]
        case "disable": states[state]?["enabled"] = false
        case "status": break
        case "agent-plist":
            let agent: [String: Any] = ["Label": arguments[2], "ProgramArguments": [runner, "tick", state],
                                        "RunAtLoad": true, "StartInterval": 60]
            let data = try PropertyListSerialization.data(fromPropertyList: agent, format: .xml, options: 0)
            return .init(code: 0, out: String(decoding: data, as: UTF8.self))
        default: XCTFail("Unexpected runner command \(arguments)")
        }
        guard let value = states[state] else { return .init(code: 1, err: "error: no state\n") }
        return .init(code: 0, out: String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self))
    }
}

final class NativeCutoverTests: XCTestCase {
    private func makeMac() throws -> CutoverMac {
        let mac = try CutoverMac()
        addTeardownBlock { mac.remove() }
        return mac
    }

    private func problem(_ body: () throws -> Void) -> String {
        do { try body() } catch { return NativeScriptPilotError.text(error) }
        XCTFail("Expected an error")
        return ""
    }

    /// The shape of the real set: six scripts, three report timers, four scheduler jobs. One has drifted, one is held.
    private func thirteen(_ mac: CutoverMac) -> [[String: Any]] {
        (1...13).map { number in
            mac.row(number, kind: number <= 6 ? "script" : number <= 9 ? "local-timer" : "scheduler") {
                if number == 2 {
                    $0["source"] = ["state": "drift", "detail": "config digest differs\u{202E} from registry"]
                    $0["timeoutSeconds"] = nil
                    $0["config"] = nil
                }
                if number == 8 { $0["ownerHold"] = "Wait for the\nowner" }
                if number >= 10 { $0["mode"] = number < 12 ? "document-agent" : "native-agent" }
            }
        }
    }

    @MainActor func testOpeningThirteenPlansListsAllAndChangesNothing() async throws {
        let mac = try makeMac()
        try mac.save(thirteen(mac))
        let before = try FileManager.default.subpathsOfDirectory(atPath: mac.root).sorted()
        let model = NativeCutoverModel(cutover: mac.cutover)
        XCTAssertNil(model.review)
        for _ in 1...2 { await model.open(mac.file).value }

        let items = try XCTUnwrap(model.review).items
        XCTAssertEqual(items.map(\.row.id), (1...13).map { "job-\($0)" })
        XCTAssertEqual(items.filter { $0.approval == nil }.map(\.row.id), ["job-2", "job-8"])
        XCTAssertEqual(model.title, "Migration plans · 13 listed · 11 clear")
        XCTAssertTrue(items[1].problems.contains { $0.contains("drift · config digest differs  from registry") })
        XCTAssertTrue(items[1].problems.contains { $0.contains("timeout") })
        XCTAssertEqual(items[7].problems, ["Owner hold: Wait for the owner"])
        XCTAssertNil(model.selection(items[1]))
        XCTAssertNotNil(model.selection(items[0]))

        let pilot = NativeScriptPilotModel { mac.pilot }
        XCTAssertEqual(pilot.label(for: items[0]), "Not checked")
        await pilot.refresh()?.value
        XCTAssertEqual(pilot.label(for: items[0]), "Not enabled")
        XCTAssertEqual(mac.changes, [])
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: mac.root).sorted(), before)
    }

    func testEachKindHasOneFixedLiteralCommand() throws {
        let mac = try makeMac()
        // Keys that the file could use to suggest a command are ignored.
        let extras: [String: Any] = ["executable": "/bin/sh", "arguments": ["-c", "true"], "environment": ["A": "B"], "authorization": ["x": 1]]
        let rows = [mac.row(1) { $0.merge(extras) { $1 } },
                    mac.row(2, kind: "scheduler") {
                        $0["label"] = "io.freehand-scheduler.user"  // An alias, unlike the ID.
                        $0["cadence"] = cadence(["mon", "tue", "wed", "thu", "fri", "sat", "sun"], "00:00", "Etc/UTC")
                    },
                    mac.row(3, kind: "local-timer") { $0["graceMinutes"] = 0 }]
        try mac.save(rows)
        let commands = try mac.cutover.open(mac.file).items.map { try XCTUnwrap($0.approval).command }
        let engine = CutoverMac.engine, root = mac.root
        let script: [String] = ["-ISB", engine, "claimed-workload", "script", "io.freehand-scheduler.job-1",
                                "\(root)/job-1 $HOME;.toml", sha(Data("config 1".utf8))]
        let scheduler: [String] = ["-ISB", engine, "claimed-workload", "scheduler", "io.freehand-scheduler.user",
                                   "\(root)/job-2 $HOME;.toml", sha(Data("config 2".utf8))]
        let report: [String] = ["-ISB", engine, "claimed-report", "job-3", sha(Data("plist 3".utf8))]
        XCTAssertEqual(commands.map(\.arguments), [script, scheduler, report])
        XCTAssertEqual(Set(commands.map(\.executable)), ["/opt/homebrew/opt/python@3.14/bin/python3.14"])
        XCTAssertEqual(Set(commands.map(\.workingDirectory)), ["/"])
        XCTAssertEqual(commands.map(\.jobID), ["job-1", "job-2", "job-3"])
        XCTAssertEqual(commands.map(\.graceMinutes), [15, 15, 0])
        XCTAssertEqual(commands.map(\.weekdays), [["Mon", "Fri"], nil, ["Mon", "Fri"]])

        // Exactly the runner's manifest keys.
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: commands[0].encoded()) as? [String: Any]).keys
        XCTAssertEqual(Set(keys), ["time", "zone", "executable", "arguments", "workingDirectory", "timeoutSeconds",
                                   "weekdays", "graceMinutes", "jobID"])
        XCTAssertEqual(try JSONDecoder().decode(NativeScriptApproval.Command.self, from: commands[0].encoded()), commands[0])
    }

    func testHeldUncertainOrUnsupportedPlansStayListedAndBlocked() throws {
        let mac = try makeMac()
        let cases: [(String, (inout [String: Any]) -> Void)] = [
            ("hold", { $0["ownerHold"] = "" }),
            ("blocker", { $0["blockers"] = ["Needs review"] }),
            ("drift", { $0["source"] = ["state": "drift"] }),
            ("unknown source", { $0["source"] = ["state": "unknown"] }),
            ("old timer active", { $0["timer"] = "active" }),
            ("old timer unknown", { $0["timer"] = "unknown" }),
            ("not disabled", { $0["disabled"] = false }),
            ("draft", { $0["kind"] = "draft" }),
            ("unknown kind", { $0["kind"] = "shell" }),
            ("no configuration", { $0["config"] = nil }),
            ("no pins", { $0["pins"] = [String: String]() }),
            ("no timeout", { $0["timeoutSeconds"] = nil }),
            ("long timeout", { $0["timeoutSeconds"] = 43_201 }),
            ("no late window", { $0["graceMinutes"] = nil }),
            ("long late window", { $0["graceMinutes"] = 61 }),
            ("other zone", { $0["cadence"] = cadence(["mon"], "08:30", "Asia/Seoul") })
        ]
        for (name, change) in cases {
            try mac.save([mac.row(1, change), mac.row(2)])
            let items = try mac.cutover.open(mac.file).items
            XCTAssertEqual(items.count, 2, name)
            XCTAssertNil(items[0].approval, name)
            XCTAssertFalse(items[0].problems.isEmpty, name)
            XCTAssertNotNil(items[1].approval, name)
            XCTAssertThrowsError(try mac.selection("job-1").approval(for: mac.pilot), name)
        }

        try mac.save([mac.row(1)]) { $0["holdsSupplied"] = false }
        XCTAssertNil(try mac.cutover.open(mac.file).items[0].approval)

        // An engine without the command, or no engine at all, blocks otherwise clear plans.
        try mac.save([mac.row(1), mac.row(2, kind: "local-timer")])
        mac.commands = ["claimed-workload"]
        XCTAssertEqual(try mac.cutover.open(mac.file).items.map { $0.approval == nil }, [false, true])
        mac.runtimeMissing = true
        XCTAssertEqual(try mac.cutover.open(mac.file).items.map(\.problems), [["No engine"], ["No engine"]])
        XCTAssertEqual(mac.changes, [])
    }

    func testInvalidFilesAreRefusedWhole() throws {
        let mac = try makeMac(), good = mac.row(1)
        XCTAssertNoThrow(try NativeCutoverCatalog(mac.catalog([good])))
        let roots: [(inout [String: Any]) -> Void] = [
            { $0["schema"] = 2 }, { $0["schema"] = nil }, { $0["count"] = 2 }, { $0["holdsSupplied"] = nil }, { $0["holdsSupplied"] = "true" },
            { $0["rows"] = [[String: Any]](); $0["count"] = 0 }, { $0["purpose"] = String(repeating: "a", count: 2001) }
        ]
        for (index, change) in roots.enumerated() {
            XCTAssertThrowsError(try NativeCutoverCatalog(mac.catalog([good], change)), "root \(index)")
        }
        let many = (1...65).map { mac.row($0) }
        XCTAssertThrowsError(try NativeCutoverCatalog(mac.catalog(many)))
        XCTAssertNoThrow(try NativeCutoverCatalog(mac.catalog(Array(many.prefix(64)))))

        let rows: [(String, Any?)] = [
            ("id", "Job"), ("id", "job\n"), ("id", ""), ("migrationId", "job-1"), ("migrationId", UUID().uuidString),
            ("migrationId", registryID("job-2")), ("migrationId", "00000000-0000-5000-8000-000000000001"), ("label", "com.other.job"),
            ("label", "io.freehand-scheduler."), ("label", "io.freehand-scheduler.a b"), ("kind", ""), ("kind", "script\u{202E}"),
            ("mode", "a\nb"), ("mode", nil), ("disabled", "true"), ("disabled", nil), ("timeoutSeconds", "60"), ("graceMinutes", 1.5),
            ("config", "relative.toml"), ("config", "/a/../b"), ("config", "/a\nb"), ("pins", ["config": "ABC"]),
            ("pins", ["other": String(repeating: "a", count: 64)]), ("pins", ["config": String(repeating: "A", count: 64)]),
            ("source", "matched"), ("timer", nil), ("ownerApproval", nil), ("blockers", nil), ("blockers", "none"),
            ("blockers", Array(repeating: "a", count: 33)), ("ownerHold", String(repeating: "a", count: 2001)),
            ("cadence", cadence(["Mon"], "08:30", "Etc/UTC")), ("cadence", cadence(["mon", "mon"], "08:30", "Etc/UTC")),
            ("cadence", cadence([], "08:30", "Etc/UTC")), ("cadence", cadence(["mon"], "8:30", "Etc/UTC")),
            ("cadence", cadence(["mon"], "08:30", "../UTC"))
        ]
        for (key, value) in rows {
            XCTAssertThrowsError(try NativeCutoverCatalog(mac.catalog([mac.row(1) { $0[key] = value }])), "\(key): \(String(describing: value))")
        }
        for keys in [["id", "migrationId"], ["label"]] {
            let copy = mac.row(2) { for key in keys { $0[key] = good[key] } }
            let text = problem { _ = try NativeCutoverCatalog(mac.catalog([good, copy])) }
            XCTAssertTrue(text.contains("twice"), "\(keys): \(text)")
        }
        for text in ["", "[]", "null", "{"] { XCTAssertThrowsError(try NativeCutoverCatalog(Data(text.utf8)), text) }
    }

    func testOnlyASmallPrivateRegularFileIsRead() throws {
        let mac = try makeMac()
        try mac.save([mac.row(1)])
        let link = mac.root + "/link.json"
        XCTAssertEqual(symlink(mac.file, link), 0)
        for path in [link, mac.root, mac.root + "/missing.json"] { XCTAssertThrowsError(try mac.cutover.open(path), path) }
        XCTAssertEqual(chmod(mac.file, 0o644), 0)
        XCTAssertTrue(problem { _ = try mac.cutover.open(mac.file) }.contains("chmod 600"))
        mac.write(Data(repeating: 0x20, count: NativeCutoverCatalog.limit + 1), to: mac.file)
        XCTAssertTrue(problem { _ = try mac.cutover.open(mac.file) }.contains("too large"))
    }

    func testEnableReadsEverythingAgainAndRefusesAnyDifference() throws {
        let mac = try makeMac(), good = mac.row(1), other = mac.row(2)
        let config = try XCTUnwrap(good["config"] as? String), label = try XCTUnwrap(good["label"] as? String)
        let plist = mac.agents + "/" + label + ".plist"
        let cases: [(String, String, () throws -> Void)] = [
            ("row", "changed since", { try mac.save([mac.row(1) { $0["timeoutSeconds"] = 60 }, other]) }),
            ("hold", "changed since", { try mac.save([mac.row(1) { $0["ownerHold"] = "Stop" }, other]) }),
            ("holds left out", "changed since", { try mac.save([good, other]) { $0["holdsSupplied"] = false } }),
            ("another row", "changed since", { try mac.save([good]) }),
            ("file gone", "Cannot open", { XCTAssertEqual(unlink(mac.file), 0) }),
            ("file shared", "chmod 600", { XCTAssertEqual(chmod(mac.file, 0o644), 0) }),
            ("config edited", "no longer matches its pin", { mac.write(Data("edited".utf8), to: config) }),
            ("config gone", "Cannot open", { XCTAssertEqual(unlink(config), 0) }),
            ("plist edited", "no longer matches its pin", { mac.write(Data("edited".utf8), to: plist) }),
            ("old timer loaded", "still loaded", { mac.loaded = [label] }),
            ("old timer not disabled", "isn't confirmed as disabled", { mac.disabled.remove(label) }),
            ("engine replaced", "doesn't support", { mac.commands = [] }),
        ]
        for (name, expected, change) in cases {
            _ = mac.row(1)  // Restores the old plist, configuration and disabled timer.
            mac.loaded = []
            mac.commands = ["claimed-workload", "claimed-report"]
            try mac.save([good, other])
            let plan = try mac.selection("job-1"), approval = try plan.approval(for: mac.pilot)
            try change()
            let job = mac.pilot.at(.init(draft: approval.draft))
            let text = problem { try job.enable(approval) { try plan.approval(for: mac.pilot) } }
            XCTAssertTrue(text.contains(expected), "\(name): \(text)")
            XCTAssertEqual(try job.status().phase, .empty, name)
        }
        XCTAssertEqual(mac.changes, [])

        // An approval also never lands in another job's schedule, or passes for a different one.
        _ = mac.row(1)
        mac.commands = ["claimed-workload", "claimed-report"]
        try mac.save([good, other])
        let first = try mac.selection("job-1"), second = try mac.selection("job-2")
        let approval = try first.approval(for: mac.pilot)
        XCTAssertThrowsError(try mac.pilot.at(.init(draft: second.row.migrationId)).enable(approval) { approval })
        XCTAssertThrowsError(try mac.pilot.at(.init(draft: approval.draft)).enable(approval) { try second.approval(for: mac.pilot) })
        XCTAssertEqual(mac.changes, [])
    }

    @MainActor func testOneApprovedPlanIsEnabledAloneAndDisabledWithoutTheFile() async throws {
        let mac = try makeMac()
        try mac.save([mac.row(1), mac.row(2), mac.row(3, kind: "local-timer")])
        let cutover = NativeCutoverModel(cutover: mac.cutover), pilot = NativeScriptPilotModel { mac.pilot }
        await cutover.open(mac.file).value
        await pilot.refresh()?.value
        let items = try XCTUnwrap(cutover.review).items
        let plan = try XCTUnwrap(cutover.selection(items[0]))
        let approval = try await pilot.review(plan)
        XCTAssertEqual(approval, items[0].approval)
        XCTAssertEqual(mac.changes, [])

        await pilot.enable(approval, plan: plan)?.value
        XCTAssertNil(pilot.message)
        XCTAssertEqual(mac.changes, ["enable", "agent-plist", "bootstrap"])
        XCTAssertEqual(items.map { pilot.label(for: $0) }, ["Enabled", "Not enabled", "Not enabled"])
        XCTAssertEqual(items.map { pilot.canEnable($0.id) }, [false, true, true])
        let receipt = try XCTUnwrap(pilot.job(for: items[0].id)?.snapshot?.receipt)
        XCTAssertEqual(receipt.name, "job-1")
        XCTAssertEqual(mac.plan(receipt.state), try JSONSerialization.jsonObject(with: approval.command.encoded()) as? NSDictionary)

        // Opening a changed file again neither enables nor changes the job. It only says that the plan differs.
        try mac.save([mac.row(1) { $0["timeoutSeconds"] = 60 }, mac.row(2)])
        await cutover.open(mac.file).value
        let changed = try XCTUnwrap(cutover.review).items[0]
        XCTAssertEqual(pilot.label(for: changed), "Earlier plan: Enabled")
        await pilot.enable(approval, plan: plan)?.value
        XCTAssertNotNil(pilot.message)
        XCTAssertEqual(mac.changes, ["enable", "agent-plist", "bootstrap"])

        // Status and Disable don't need the file.
        cutover.close()
        XCTAssertEqual(unlink(mac.file), 0)
        let reopened = NativeScriptPilotModel { mac.pilot }
        await reopened.refresh()?.value
        XCTAssertEqual(reopened.title, "1 enabled")
        await reopened.disable(.init(draft: approval.draft))?.value
        XCTAssertNil(reopened.message)
        XCTAssertEqual(reopened.job(for: approval.draft)?.snapshot?.phase, .disabled)
        XCTAssertEqual(mac.changes, ["enable", "agent-plist", "bootstrap", "disable", "bootout"])
    }

    func testMigrationIDsAreThoseOfPythonsUUID5() {
        // A fixed value from CPython's own tests: uuid.uuid5(uuid.NAMESPACE_URL, "http://python.org/").
        XCTAssertEqual(UUID(version5URL: "http://python.org/").uuidString.lowercased(), "4c565f0d-3f5a-5890-b41b-20cf47701c5e")
        for id in ["job-1", "job-13", "a"] {
            XCTAssertEqual(NativeCutoverCatalog.Row.migrationID(for: id).uuidString.lowercased(), registryID(id))
        }
    }

    @MainActor func testASecondFileCannotGiveTheSameJobAnotherID() async throws {
        let mac = try makeMac(), second = mac.root + "/second.json"
        try mac.save([mac.row(1)])
        let cutover = NativeCutoverModel(cutover: mac.cutover), pilot = NativeScriptPilotModel { mac.pilot }
        await cutover.open(mac.file).value
        await pilot.refresh()?.value
        let item = try XCTUnwrap(cutover.review).items[0]
        let plan = try XCTUnwrap(cutover.selection(item))
        let approval = try await pilot.review(plan)
        await pilot.enable(approval, plan: plan)?.value
        XCTAssertNil(pilot.message)
        XCTAssertEqual(mac.changes, ["enable", "agent-plist", "bootstrap"])

        // Both are valid version 5 UUIDs: another job's ID, and one from another namespace.
        for other in [registryID("job-2"), "886313e1-3b8a-5372-9b90-0c9aee199e5d"] {
            XCTAssertNotEqual(other, registryID("job-1"))
            try mac.write(mac.catalog([mac.row(1) { $0["migrationId"] = other }]), to: second)
            await cutover.open(second).value
            XCTAssertNil(cutover.review, other)
            XCTAssertEqual(cutover.problem, "Plan 1 in the migration file has a migration ID that doesn't match its job ID.")
        }

        // With the right ID, a second file finds the job that is already enabled.
        try mac.write(mac.catalog([mac.row(1)]), to: second)
        await cutover.open(second).value
        let same = try XCTUnwrap(cutover.review).items[0]
        XCTAssertEqual(pilot.label(for: same), "Enabled")
        XCTAssertFalse(pilot.canEnable(same.id))
        XCTAssertEqual(mac.changes, ["enable", "agent-plist", "bootstrap"])
    }

    @MainActor func testUnreadableFileIsReportedAndReplacesTheEarlierList() async throws {
        let mac = try makeMac()
        try mac.save([mac.row(1)])
        let model = NativeCutoverModel(cutover: mac.cutover)
        await model.open(mac.file).value
        let item = try XCTUnwrap(model.review).items[0]
        mac.write(Data("{}".utf8), to: mac.file)
        await model.open(mac.file).value
        XCTAssertNil(model.review)
        XCTAssertEqual(model.problem, "This is not a migration plans file.")
        XCTAssertNil(model.selection(item))
        // Closing wins over a read that is still under way.
        try mac.save([mac.row(1)])
        let reading = model.open(mac.file)
        model.close()
        await reading.value
        XCTAssertNil(model.review)
        XCTAssertFalse(model.loading)
    }

    func testEngineMustBePackagedAndHaveTheCommand() throws {
        let mac = try makeMac(), engine = mac.root + "/Scheduler", files = FileManager.default
        XCTAssertThrowsError(try NativeCutover.Runtime(engineAt: engine))
        try files.createDirectory(atPath: engine + "/freehand_scheduler", withIntermediateDirectories: true)
        mac.write(Data("main".utf8), to: engine + "/__main__.py")
        mac.write(Data("parser.add_parser(\"script-tick\")  # claimed-report".utf8), to: engine + "/freehand_scheduler/__main__.py")
        XCTAssertEqual(try NativeCutover.Runtime(engineAt: engine).commands, [])
        mac.write(Data("ACTIONS = {\"claimed-workload\"}".utf8), to: engine + "/freehand_scheduler/claimed.py")
        XCTAssertEqual(try NativeCutover.Runtime(engineAt: engine), .init(engine: engine, commands: ["claimed-workload"]))

        // Neither an unpackaged build nor an unsigned copy can supply it.
        let bundle = URL(fileURLWithPath: mac.root)
        for identifier in [nil, NativeHelper.previewID] {
            XCTAssertThrowsError(try NativeCutover.Runtime.bundled(bundle, identifier: identifier))
        }
    }

    func testOldTimerMustBeListedAsDisabled() {
        let text = "disabled services = {\n\t\"a.b\" => disabled\n\t\"a.c\" => enabled\n\t\"a.d\" => true\n\t\"a.e\" => disabled\n\t\"a.e\" => enabled\n}\n"
        XCTAssertEqual(["a.b", "a.c", "a.d", "a.e", "a", "b"].map { NativeCutover.isDisabled($0, in: text) },
                       [true, false, true, false, false, false])
    }
}
