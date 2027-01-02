import Darwin
import XCTest
@testable import FreehandWorkspace

/// An in-memory launchd over a disposable folder, with an optional trusted staged runner.
private final class FakeMac: @unchecked Sendable {
    private struct Registration { let path: String; let arguments: [String] }
    private let lock = NSLock()
    private var states: [String: [String: Any]] = [:]
    private var registration: Registration?
    private var recorded: [[String]] = []
    private var items: [NativeDraft] = []

    let root, folder, agents, runner: String
    private let realRunner: Bool
    // Set only between calls.
    var printCode: Int32?
    var bootstrapCode: Int32 = 0
    var unloads = true
    var runnerAvailable = true
    var draftFailure: (any Error)?

    init(runner real: String? = nil) throws {
        let tmp = try XCTUnwrap(realpath(ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory(), nil))
        defer { free(tmp) }
        root = String(cString: tmp) + "/" + UUID().uuidString
        folder = root + "/Freehand Workspace/DailyScriptPilot"
        agents = root + "/LaunchAgents"
        runner = real ?? (root + "/runner")
        realRunner = real != nil
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        if !realRunner {
            XCTAssertTrue(FileManager.default.createFile(atPath: runner, contents: Data(), attributes: [.posixPermissions: 0o700]))
        }
    }

    func remove() { try? FileManager.default.removeItem(atPath: root) }

    func sync<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// A new value over the same files, as after reopening the app.
    var pilot: NativeScriptPilot {
        NativeScriptPilot(folder: folder, agents: agents, runner: { [self] in
            guard runnerAvailable else { throw NativeScriptPilotError("The bundled script runner is missing.") }
            return runner
        }, launch: { [self] in try launch($0, $1) }, drafts: { [self] _ in
            if let draftFailure { throw draftFailure }
            return sync { items }
        }, lockWait: 0.1)
    }

    var drafts: [NativeDraft] {
        get { sync { items } }
        set { sync { items = newValue } }
    }
    /// Verbs in order, without read-only queries.
    var changes: [String] {
        sync { recorded.map { $0[1] }.filter { $0 != "print" && $0 != "status" } }
    }
    var verbs: [String] { sync { recorded.map { $0[1] } } }
    func forgetCalls() { sync { recorded = [] } }

    var loaded: Bool { sync { registration != nil } }
    func load(path: String, arguments: [String]) { sync { registration = Registration(path: path, arguments: arguments) } }
    func unload() { sync { registration = nil } }

    func edit(_ state: String, _ change: (inout [String: Any]) -> Void) { sync { change(&states[state]!) } }
    func plan(_ state: String) -> NSDictionary? { sync { states[state]?["plan"] as? NSDictionary } }

    private func launch(_ executable: String, _ arguments: [String]) throws -> NativeScriptPilot.Output {
        try sync {
            recorded.append([executable] + arguments)
            if executable == NativeScriptPilot.launchctl { return try launchd(arguments) }
            XCTAssertEqual(executable, runner)
            if realRunner { return try NativeScriptPilot.subprocess(executable, arguments) }
            return try run(arguments)
        }
    }

    private func launchd(_ arguments: [String]) throws -> NativeScriptPilot.Output {
        let domain = "gui/\(getuid())", service = domain + "/" + NativeScriptPilot.label
        switch arguments[0] {
        case "print":
            XCTAssertEqual(arguments, ["print", service])
            if let printCode { return .init(code: printCode) }
            guard let registration else { return .init(code: 113) }
            return .init(code: 0, out: """
            \(service) = {
            \tactive count = 0
            \tpath = \(registration.path)
            \ttype = LaunchAgent
            \tstate = not running

            \tprogram = \(registration.arguments[0])
            \targuments = {
            \(registration.arguments.map { "\t\t" + $0 }.joined(separator: "\n"))
            \t}

            \tdefault environment = {
            \t\tPATH => /usr/bin:/bin
            \t}

            \truns = 1
            }

            """)
        case "bootstrap":
            XCTAssertEqual(arguments, ["bootstrap", domain, agents + "/" + NativeScriptPilot.label + ".plist"])
            guard bootstrapCode == 0 else { return .init(code: bootstrapCode) }
            let data = try Data(contentsOf: URL(fileURLWithPath: arguments[2]))
            let agent = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            registration = Registration(path: arguments[2], arguments: agent?["ProgramArguments"] as? [String] ?? [])
            return .init(code: 0)
        case "bootout":
            XCTAssertEqual(arguments, ["bootout", service])
            if unloads { registration = nil }
            return .init(code: unloads ? 0 : 5)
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
            guard (plan as? [String: Any])?["executable"] as? String != "/refused" else {
                return .init(code: 1, err: "error: /refused is not an executable file.\n")
            }
            try FileManager.default.createDirectory(atPath: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            XCTAssertTrue(FileManager.default.createFile(atPath: state + "/state.json", contents: Data()))
            states[state] = ["enabled": true, "held": false, "clockBehind": false, "plan": plan,
                             "enabledAt": "2027-01-02T00:00:00Z", "nextSlot": "2027-01-02T09:00:00Z"]
        case "disable":
            guard states[state] != nil else { return .init(code: 1, err: "error: no state\n") }
            states[state]?["enabled"] = false
            states[state]?["nextSlot"] = nil
        case "status":
            break
        case "agent-plist":
            let agent: [String: Any] = ["Label": arguments[2], "ProgramArguments": [runner, "tick", state],
                                        "RunAtLoad": true, "StartInterval": 60]
            let data = try PropertyListSerialization.data(fromPropertyList: agent, format: .xml, options: 0)
            return .init(code: 0, out: String(decoding: data, as: UTF8.self))
        default:
            XCTFail("Unexpected runner command \(arguments)")  // In particular, never tick.
            return .init(code: 64)
        }
        guard let value = states[state] else { return .init(code: 1, err: "error: no state\n") }
        return .init(code: 0, out: String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self))
    }
}

final class NativeScriptPilotTests: XCTestCase {
    private func draft(_ name: String = "Daily report", id: UUID = UUID(), revision: Int = 1,
                       _ change: (inout NativePlan) -> Void = { _ in }) -> NativeDraft {
        var plan = NativePlan(name: name, project: "/Projects/Harbor", kind: .script, time: "09:00", zone: "Etc/UTC",
                              timeout: "90", executable: "/Projects/Harbor/report", arguments: "--title\nTwo words; $HOME")
        change(&plan)
        return NativeDraft(id: id, revision: revision, plan: plan.effective)
    }

    private func makeMac(_ drafts: NativeDraft...) throws -> FakeMac {
        let mac = try FakeMac()
        addTeardownBlock { mac.remove() }
        mac.drafts = drafts
        return mac
    }

    private func enable(_ item: NativeDraft, on mac: FakeMac) throws {
        try mac.pilot.enable(NativeScriptApproval(item), home: "home")
    }

    private func problem(_ body: () throws -> Void) -> String {
        do { try body() } catch { return NativeScriptPilotError.text(error) }
        XCTFail("Expected an error")
        return ""
    }

    func testEnableBindsReviewedDraftToOneRegistrationAndReopens() throws {
        let item = draft(), mac = try makeMac(item)
        try enable(item, on: mac)
        XCTAssertEqual(mac.changes, ["enable", "agent-plist", "bootstrap"])

        let status = try mac.pilot.status()
        XCTAssertEqual(status.phase, .enabled)
        XCTAssertEqual(status.cadence, "Daily · 09:00 · Etc/UTC")
        XCTAssertEqual(status.job?.nextSlot, "2027-01-02T09:00:00Z")
        XCTAssertFalse(status.canEnable)
        let receipt = try XCTUnwrap(status.receipt)
        XCTAssertEqual(receipt.draft, item.id)
        XCTAssertEqual(receipt.revision, 1)
        XCTAssertEqual(mac.plan(receipt.state), [
            "time": "09:00", "zone": "Etc/UTC", "executable": "/Projects/Harbor/report",
            "arguments": ["--title", "Two words; $HOME"], "workingDirectory": "/Projects/Harbor", "timeoutSeconds": 90
        ] as NSDictionary)
        let plist = try Data(contentsOf: URL(fileURLWithPath: mac.pilot.plist))
        XCTAssertEqual(try PropertyListSerialization.propertyList(from: plist, format: nil) as? NSDictionary, [
            "Label": "com.jaredchu.FreehandWorkspace.DailyScriptPilot", "ProgramArguments": [mac.runner, "tick", receipt.state],
            "RunAtLoad": true, "StartInterval": 60
        ] as NSDictionary)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: mac.folder)),
                       ["receipt.json", "state-" + receipt.generation.uuidString])
        // The published status keeps neither the command nor its arguments.
        for text in ["/Projects/Harbor", "Two words"] { XCTAssertFalse(String(reflecting: status).contains(text)) }

        // Deleting the draft changes nothing. Another script cannot replace the enabled one.
        let other = draft("Other")
        mac.drafts = [other]
        mac.forgetCalls()
        XCTAssertThrowsError(try enable(other, on: mac))
        XCTAssertEqual(mac.changes, [])
        XCTAssertEqual(try mac.pilot.status(), status)
    }

    func testStatusIsReadOnly() throws {
        let item = draft(), mac = try makeMac(item)
        XCTAssertEqual(try mac.pilot.status().phase, .empty)
        XCTAssertEqual(mac.verbs, ["print"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: mac.root), ["runner"])
        XCTAssertEqual(try mac.pilot.approval(home: "home", draft: item.id, revision: 1), try NativeScriptApproval(item))
        XCTAssertEqual(mac.changes, [])
        mac.printCode = 125
        XCTAssertEqual(try mac.pilot.status().phase, .unknown)
        XCTAssertFalse(try mac.pilot.status().canEnable)
    }

    func testStaleMissingOrUnreadableDraftIsRefused() throws {
        let item = draft(), mac = try makeMac(item)
        let edited = draft(id: item.id, revision: 2) { $0.arguments = "--changed" }
        let swapped = draft(id: item.id) { $0.executable = "/Projects/Harbor/other" }
        for drafts in [[edited], [swapped], [], [draft()]] {
            mac.drafts = drafts
            XCTAssertThrowsError(try enable(item, on: mac))
        }
        mac.drafts = [item]
        mac.draftFailure = NativeDraftAccess.passphraseRequired
        XCTAssertTrue(problem { try enable(item, on: mac) }.contains("passphrase"))
        mac.draftFailure = NativeDraftAccess.keyUnavailable
        XCTAssertEqual(problem { try enable(item, on: mac) }, NativeDraftAccess.keyMessage)
        XCTAssertEqual(mac.changes, [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: mac.folder), [])
    }

    func testOnlyDailyScriptsWithinTheRunnersTimeout() throws {
        let agent = draft { $0.kind = .agent; $0.model = "example"; $0.prompt = "Summarize" }
        let weekly = draft { $0.weekdays = ["Mon"] }
        let slow = draft { $0.timeout = "3601" }
        for item in [agent, weekly, slow] {
            XCTAssertNotNil(NativeDashboardRow(item).enableProblem)
            XCTAssertThrowsError(try NativeScriptApproval(item))
        }
        let longest = draft { $0.timeout = "3600"; $0.arguments = "" }
        XCTAssertNil(NativeDashboardRow(longest).enableProblem)
        XCTAssertEqual(try NativeScriptApproval(longest).command.arguments, [])
    }

    func testFailedRegistrationStaysVisibleAndCanBeDisabledThenReplaced() throws {
        let item = draft(), next = draft("Next"), mac = try makeMac(item, next)
        mac.bootstrapCode = 5
        XCTAssertTrue(problem { try enable(item, on: mac) }.contains("launchctl exit 5"))
        XCTAssertEqual(mac.changes, ["enable", "agent-plist", "bootstrap"])  // No retry.
        let failed = try mac.pilot.status()
        XCTAssertEqual(failed.phase, .incomplete)
        XCTAssertThrowsError(try enable(next, on: mac))

        // Independent of the draft library.
        mac.draftFailure = NativeDraftAccess.keyUnavailable
        let old = try XCTUnwrap(failed.receipt)
        try mac.pilot.disable(old.generation)
        XCTAssertEqual(try mac.pilot.status().phase, .disabled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: mac.pilot.plist))

        mac.draftFailure = nil
        mac.bootstrapCode = 0
        try enable(next, on: mac)
        let current = try mac.pilot.status()
        XCTAssertEqual(current.phase, .enabled)
        XCTAssertEqual(current.receipt?.draft, next.id)
        XCTAssertNotEqual(current.receipt?.state, old.state)
        for name in ["state-" + old.generation.uuidString, "receipt-" + old.generation.uuidString + ".json"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: mac.folder + "/" + name))
        }
        // A control left over from the earlier status cannot disable the new activation.
        XCTAssertThrowsError(try mac.pilot.disable(old.generation))
        XCTAssertEqual(try mac.pilot.status().phase, .enabled)
    }

    func testRefusedPlanIsNotStartedAndDoesNotBlockAnotherAttempt() throws {
        let refused = draft { $0.executable = "/refused" }, good = draft("Good"), mac = try makeMac(refused, good)
        XCTAssertTrue(problem { try enable(refused, on: mac) }.contains("/refused is not an executable file."))
        XCTAssertEqual(mac.changes, ["enable"])
        let status = try mac.pilot.status()
        XCTAssertEqual(status.phase, .notStarted)
        XCTAssertFalse(status.canDisable)
        try enable(good, on: mac)
        XCTAssertEqual(try mac.pilot.status().phase, .enabled)
    }

    func testUnknownOrDifferentRegistrationIsNeverEnabledOrUnloaded() throws {
        let item = draft(), mac = try makeMac(item)
        try enable(item, on: mac)
        let generation = try XCTUnwrap(mac.pilot.status().receipt).generation
        mac.printCode = 125
        XCTAssertEqual(try mac.pilot.status().phase, .incomplete)
        mac.printCode = nil
        mac.load(path: mac.pilot.plist, arguments: [mac.runner, "tick", "/other/state"])
        XCTAssertEqual(try mac.pilot.status().phase, .incomplete)

        mac.forgetCalls()
        XCTAssertTrue(problem { try mac.pilot.disable(generation) }.contains("New runs are stopped"))
        XCTAssertEqual(mac.changes, ["disable"])
        XCTAssertTrue(mac.loaded)
        XCTAssertTrue(FileManager.default.fileExists(atPath: mac.pilot.plist))
        let status = try mac.pilot.status()
        XCTAssertEqual(status.phase, .stopping)
        XCTAssertFalse(status.canEnable)
    }

    func testDisableNeverUnloadsAClaimedRun() throws {
        let item = draft(), mac = try makeMac(item)
        try enable(item, on: mac)
        let receipt = try XCTUnwrap(mac.pilot.status().receipt)
        mac.edit(receipt.state) {
            $0["held"] = true
            $0["nextSlot"] = nil
            $0["latestRun"] = ["slot": "2027-01-02T09:00:00Z", "result": "pending", "claimedAt": "2027-01-02T09:00:05Z"]
        }
        XCTAssertEqual(try mac.pilot.status().phase, .held)
        mac.forgetCalls()
        try mac.pilot.disable(receipt.generation)
        XCTAssertEqual(mac.changes, ["disable"])
        XCTAssertTrue(mac.loaded)
        var status = try mac.pilot.status()
        XCTAssertEqual(status.phase, .stopping)
        XCTAssertFalse(status.canEnable)
        XCTAssertTrue(status.canDisable)

        mac.edit(receipt.state) {
            $0["held"] = false
            $0["latestRun"] = ["slot": "2027-01-02T09:00:00Z", "result": "failed", "claimedAt": "2027-01-02T09:00:05Z",
                               "finishedAt": "2027-01-02T09:01:00Z", "exitCode": 3] as [String: Any]
        }
        try mac.pilot.disable(receipt.generation)
        XCTAssertEqual(mac.changes, ["disable", "disable", "bootout"])
        status = try mac.pilot.status()
        XCTAssertEqual(status.phase, .disabled)
        XCTAssertEqual(status.job?.latestRun?.exitCode, 3)
    }

    func testUnconfirmedUnloadKeepsTheAgentFileAndBlocksEnable() throws {
        let item = draft(), mac = try makeMac(item)
        try enable(item, on: mac)
        mac.unloads = false
        let generation = try XCTUnwrap(mac.pilot.status().receipt).generation
        XCTAssertTrue(problem { try mac.pilot.disable(generation) }.contains("did not confirm unloading"))
        XCTAssertEqual(mac.changes.filter { $0 == "bootout" }.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: mac.pilot.plist))
        XCTAssertEqual(try mac.pilot.status().phase, .stopping)
        XCTAssertThrowsError(try enable(item, on: mac))
    }

    func testUnmanagedLabelOrFileIsLeftAlone() throws {
        let item = draft(), mac = try makeMac(item)
        mac.load(path: "/elsewhere.plist", arguments: ["/usr/bin/true"])
        XCTAssertEqual(try mac.pilot.status().phase, .collision)
        XCTAssertThrowsError(try enable(item, on: mac))
        mac.unload()

        try FileManager.default.createDirectory(atPath: mac.agents, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let original = Data("unmanaged".utf8), file = URL(fileURLWithPath: mac.pilot.plist)
        try original.write(to: file)
        XCTAssertEqual(try mac.pilot.status().phase, .collision)
        XCTAssertThrowsError(try enable(item, on: mac))
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(mac.changes, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: mac.folder + "/receipt.json"))
    }

    func testMissingRunnerAndDamagedReceiptAreNotReportedAsDisabled() throws {
        let item = draft(), mac = try makeMac(item)
        mac.runnerAvailable = false
        XCTAssertThrowsError(try enable(item, on: mac))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: mac.root), ["runner"])

        mac.runnerAvailable = true
        try enable(item, on: mac)
        mac.runnerAvailable = false
        let status = try mac.pilot.status()
        XCTAssertEqual(status.phase, .unknown)
        XCTAssertEqual(status.explanation, "The bundled script runner is missing.")
        XCTAssertFalse(status.canEnable)

        // launchd would keep using the recorded path, so losing that copy is not "enabled".
        mac.runnerAvailable = true
        try FileManager.default.removeItem(atPath: mac.runner)
        XCTAssertEqual(try mac.pilot.status().phase, .incomplete)

        try Data("{}".utf8).write(to: URL(fileURLWithPath: mac.folder + "/receipt.json"))
        XCTAssertThrowsError(try mac.pilot.status())
        XCTAssertThrowsError(try enable(item, on: mac))
    }

    func testStagedRunnerRoundTripWithoutRegisteringOrRunningAnything() throws {
        guard let app = ProcessInfo.processInfo.environment["WORKSPACE_TEST_PREVIEW"] else {
            throw XCTSkip("Set WORKSPACE_TEST_PREVIEW to a trusted staged Preview app")
        }
        let runner = URL(fileURLWithPath: app).resolvingSymlinksInPath()
            .appendingPathComponent("Contents/Helpers/freehand-script-scheduler").path
        let mac = try FakeMac(runner: runner)
        defer { mac.remove() }
        let item = draft {
            $0.executable = "/usr/bin/true"
            $0.arguments = "Two words; $HOME"
            $0.project = mac.root
        }
        mac.drafts = [item]
        try enable(item, on: mac)
        let reopened = try mac.pilot.status()
        XCTAssertEqual(reopened.phase, .enabled)
        XCTAssertNotNil(reopened.job?.nextSlot)
        XCTAssertNil(reopened.job?.latestRun)
        let receipt = try XCTUnwrap(reopened.receipt)
        mac.drafts = []
        try mac.pilot.disable(receipt.generation)
        let disabled = try mac.pilot.status()
        XCTAssertEqual(disabled.phase, .disabled)
        XCTAssertNil(disabled.job?.nextSlot)
        XCTAssertFalse(mac.verbs.contains("tick"))
    }

    func testProductionRunnerMustBeBundled() throws {
        let mac = try makeMac(), bundle = URL(fileURLWithPath: mac.root)
        XCTAssertTrue(problem { _ = try NativeScriptPilot.bundledRunner(bundle, identifier: nil) }.contains("no bundled script runner"))
        XCTAssertTrue(problem { _ = try NativeScriptPilot.bundledRunner(bundle, identifier: NativeHelper.previewID) }.contains("missing"))
        // An unsigned file at the right place is not enough.
        let helpers = mac.root + "/Contents/Helpers"
        try FileManager.default.createDirectory(atPath: helpers, withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(atPath: helpers + "/freehand-script-scheduler", contents: Data("#!/bin/sh\n".utf8),
                                                     attributes: [.posixPermissions: 0o700]))
        XCTAssertTrue(problem { _ = try NativeScriptPilot.bundledRunner(bundle, identifier: NativeHelper.previewID) }.contains("not the one signed"))
    }

    func testRegistrationParserRefusesAmbiguousOutput() throws {
        let head = "gui/\(getuid())/\(NativeScriptPilot.label) = {\n"
        let body = "\tpath = /a b.plist\n\tprogram = /run\n\targuments = {\n\t\t/run\n\t\ttick\n\t}\n"
        let found = try XCTUnwrap(NativeScriptPilot.registration(head + body + "}\n"))
        XCTAssertEqual(found.path, "/a b.plist")
        XCTAssertEqual(found.program, "/run")
        XCTAssertEqual(found.arguments, ["/run", "tick"])
        for text in ["", body, head + body, "other = {\n" + body + "}\n", head + body + body + "}\n", head + "\tpath = /a\n}\n",
                     head + body + "\tpath = /second\n}\n"] {
            XCTAssertNil(NativeScriptPilot.registration(text), text)
        }
    }

    func testAnotherOwnerOfTheLockBlocksChanges() throws {
        let item = draft(), mac = try makeMac(item)
        try enable(item, on: mac)
        let generation = try XCTUnwrap(mac.pilot.status().receipt).generation
        let fd = open(mac.folder, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        mac.forgetCalls()
        XCTAssertThrowsError(try mac.pilot.disable(generation))
        XCTAssertThrowsError(try mac.pilot.status())
        XCTAssertEqual(mac.verbs, [])
        close(fd)
        XCTAssertEqual(try mac.pilot.status().phase, .enabled)
    }

    @MainActor func testModelIsSingleFlightAndLabelsOnlyTheApprovedRevision() async throws {
        let item = draft(), mac = try makeMac(item)
        let model = NativeScriptPilotModel { mac.pilot }
        let row = NativeDashboardRow(item)
        XCTAssertEqual(model.label(for: row), "Not checked")
        await model.refresh()?.value
        XCTAssertEqual(model.label(for: row), "Not enabled")

        let approval = try await model.review(home: "home", draft: item.id, revision: 1)
        let running = model.enable(approval, home: "home")
        XCTAssertNotNil(running)
        XCTAssertNil(model.enable(approval, home: "home"))
        XCTAssertNil(model.refresh())
        await running?.value
        XCTAssertNil(model.message)
        XCTAssertEqual(mac.changes, ["enable", "agent-plist", "bootstrap"])
        XCTAssertEqual(model.label(for: row), "Enabled")
        XCTAssertEqual(model.label(for: NativeDashboardRow(draft(id: item.id, revision: 2))), "Revision 1: Enabled")
        XCTAssertEqual(model.label(for: NativeDashboardRow(draft())), "Not enabled")

        // A second window or a reopened app reads the same activation and can stop it without the draft.
        mac.drafts = []
        let reopened = NativeScriptPilotModel { mac.pilot }
        await reopened.refresh()?.value
        XCTAssertEqual(reopened.snapshot, model.snapshot)
        await reopened.disable()?.value
        XCTAssertNil(reopened.message)
        XCTAssertEqual(reopened.snapshot?.phase, .disabled)
        XCTAssertNil(reopened.disable())

        // The first window still shows its old status. Its action ends with the truth.
        await model.enable(approval, home: "home")?.value
        XCTAssertNotNil(model.message)
        XCTAssertEqual(model.snapshot?.phase, .disabled)
    }

    @MainActor func testUnreadableStatusIsUnknown() async {
        let model = NativeScriptPilotModel { throw NativeScriptPilotError("No access") }
        await model.refresh()?.value
        XCTAssertNil(model.snapshot)
        XCTAssertEqual(model.message, "No access")
        XCTAssertEqual(model.title, "Status unknown")
        XCTAssertEqual(model.label(for: NativeDashboardRow(draft())), "Status unknown")
    }
}
