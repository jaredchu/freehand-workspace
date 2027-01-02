import Darwin
import SwiftUI
import FreehandCore
import XCTest
@testable import FreehandWorkspace

/// An in-memory launchd over a disposable folder, with an optional trusted staged runner.
private final class FakeMac: @unchecked Sendable {
    private struct Registration { let path: String; let arguments: [String] }
    private let lock = NSLock()
    private var states: [String: [String: Any]] = [:]
    private var registrations: [String: Registration] = [:]
    private var recorded: [[String]] = []
    private var items: [NativeDraft] = []

    let root, support, agents, runner: String
    private let realRunner: Bool
    // Set only between calls.
    var printCode: Int32?
    /// Labels that launchctl can't report on, while it still answers for the others.
    var unprintable: Set<String> = []
    var bootstrapCode: Int32 = 0
    var unloads = true
    var runnerAvailable = true
    var draftFailure: (any Error)?

    init(runner real: String? = nil) throws {
        let tmp = try XCTUnwrap(realpath(ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory(), nil))
        defer { free(tmp) }
        root = String(cString: tmp) + "/" + UUID().uuidString
        support = root + "/Freehand Workspace"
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
        NativeScriptPilot(support: support, agents: agents, runner: { [self] in
            guard runnerAvailable else { throw NativeScriptPilotError("The bundled script runner is missing.") }
            return runner
        }, launch: { [self] in try launch($0, $1) }, drafts: { [self] _ in
            if let draftFailure { throw draftFailure }
            return sync { items }
        }, lockWait: 0.1)
    }

    /// The draft's own schedule.
    func job(_ item: NativeDraft) -> NativeScriptPilot { pilot.at(.init(draft: item.id)) }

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

    var loaded: Set<String> { sync { Set(registrations.keys) } }
    func load(_ label: String, path: String, arguments: [String]) {
        sync { registrations[label] = Registration(path: path, arguments: arguments) }
    }
    func unload(_ label: String) { sync { registrations[label] = nil } }

    func edit(_ state: String, _ change: (inout [String: Any]) -> Void) { sync { change(&states[state]!) } }
    func plan(_ state: String) -> NSDictionary? { sync { states[state]?["plan"] as? NSDictionary } }

    /// What the single-script version left behind after enabling this draft.
    func installOriginalPilot(_ item: NativeDraft) throws {
        let command = try NativeScriptApproval(item).command, generation = UUID(), label = pilot.identity.label
        let receipt = NativeScriptPilot.Receipt(
            format: 1, owner: getuid(), label: label, generation: generation, draft: item.id, revision: item.revision,
            name: item.plan.name, digest: try command.digest(), runner: runner,
            state: pilot.folder + "/state-" + generation.uuidString, prepared: true)
        for folder in [pilot.folder, agents] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let manifest = root + "/manifest.json"
        try command.encoded().write(to: URL(fileURLWithPath: manifest))
        defer { unlink(manifest) }
        _ = try launch(runner, ["enable", receipt.state, manifest])
        let agent = try launch(runner, ["agent-plist", receipt.state, label])
        for (path, data) in [(pilot.folder + "/receipt.json", try JSONEncoder().encode(receipt)), (pilot.plist, Data(agent.out.utf8))] {
            XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: data, attributes: [.posixPermissions: 0o600]))
        }
        _ = try launch(NativeScriptPilot.launchctl, ["bootstrap", "gui/\(getuid())", pilot.plist])
        forgetCalls()
    }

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
        let domain = "gui/\(getuid())"
        let service = arguments[1], label = (service as NSString).lastPathComponent
        if arguments[0] != "bootstrap" {
            XCTAssertEqual(service, domain + "/" + label)
            XCTAssertTrue(label.hasPrefix("com.jaredchu.FreehandWorkspace."))
        }
        switch arguments[0] {
        case "print":
            XCTAssertEqual(arguments.count, 2)
            if let printCode { return .init(code: printCode) }
            if unprintable.contains(label) { return .init(code: 125) }
            guard let registration = registrations[label] else { return .init(code: 113) }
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
            XCTAssertEqual(arguments.count, 3)
            XCTAssertEqual(arguments[1], domain)
            guard bootstrapCode == 0 else { return .init(code: bootstrapCode) }
            let data = try Data(contentsOf: URL(fileURLWithPath: arguments[2]))
            let agent = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            let name = try XCTUnwrap(agent?["Label"] as? String)
            XCTAssertEqual(arguments[2], agents + "/" + name + ".plist")
            XCTAssertNil(registrations[name])
            registrations[name] = Registration(path: arguments[2], arguments: agent?["ProgramArguments"] as? [String] ?? [])
            return .init(code: 0)
        case "bootout":
            XCTAssertEqual(arguments.count, 2)
            if unloads { registrations[label] = nil }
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
        try mac.job(item).enable(NativeScriptApproval(item), home: "home")
    }

    private func entry(_ item: NativeDraft, on mac: FakeMac) throws -> NativeScriptPilot.Entry {
        try XCTUnwrap(mac.pilot.jobs().first { $0.id.draft == item.id })
    }

    private func problem(_ body: () throws -> Void) -> String {
        do { try body() } catch { return NativeScriptPilotError.text(error) }
        XCTFail("Expected an error")
        return ""
    }

    /// Only the window and scroll views are real. No system runner, keychain, or LaunchAgents.
    @MainActor func testCompactSchedulesKeepScriptControlsScrollable() throws {
        _ = NSApplication.shared
        let mac = try makeMac()
        let items = (1...8).map { draft("Sample report \($0)") }
        mac.drafts = items
        for item in items { try enable(item, on: mac) }
        let before = mac.changes
        let rows = items.map(NativeDashboardRow.init)
        let store = SessionStore(environment: ["FREEHAND_HOME": mac.root], storage: MemoryPinStorage())
        for mode in ["empty", "locked", "saved"] {
            let dashboard = NativeDashboard { _, _ in
                if mode == "locked" { throw NativeDraftAccess.passphraseRequired }
                return mode == "empty" ? [] : rows
            }
            let pilot = NativeScriptPilotModel { mac.pilot }
            let view = NativeScheduleDetail(dashboard: dashboard, store: store, draftRoute: .constant(nil), pilot: pilot, watch: .constant(.off))
            let host = NSHostingView(rootView: view)
            host.sizingOptions = []
            let window = NSWindow(contentRect: .init(x: -6000, y: -6000, width: 420, height: 340),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = host
            window.orderBack(nil)
            for _ in 0..<150 where pilot.checked == nil || [.idle, .loading].contains(dashboard.state) {
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
            XCTAssertEqual(pilot.title, "8 enabled")
            if mode == "locked" { XCTAssertEqual(dashboard.state, .locked) }
            else { XCTAssertEqual(dashboard.rows.count, mode == "empty" ? 0 : rows.count) }
            func scrolls(in view: NSView) -> [NSScrollView] {
                if let scroll = view as? NSScrollView { return [scroll] }
                return view.subviews.flatMap { scrolls(in: $0) }
            }
            func checkViewport() throws {
                host.layoutSubtreeIfNeeded()
                let panes = scrolls(in: host)
                XCTAssertEqual(panes.count, 1)
                let scroll = try XCTUnwrap(panes.first)
                let doc = try XCTUnwrap(scroll.documentView)
                XCTAssertGreaterThan(scroll.contentSize.height, 120)
                XCTAssertGreaterThan(doc.bounds.height, scroll.contentSize.height)
                XCTAssertLessThanOrEqual(scroll.convert(scroll.bounds, to: host).maxX, host.bounds.width + 1)
                doc.scroll(.init(x: 0, y: doc.bounds.height - scroll.contentSize.height))
                XCTAssertEqual(scroll.documentVisibleRect.maxY, doc.bounds.maxY, accuracy: 1)
            }
            try checkViewport()
            if mode == "saved" {
                dashboard.select(rows.last?.id)
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
                try checkViewport()
            }
            XCTAssertEqual(mac.changes, before)
        }
    }

    func testEnableBindsReviewedDraftToItsOwnRegistrationAndReopens() throws {
        let item = draft(), mac = try makeMac(item)
        try enable(item, on: mac)
        XCTAssertEqual(mac.changes, ["enable", "agent-plist", "bootstrap"])

        let status = try mac.job(item).status()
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
        let label = "com.jaredchu.FreehandWorkspace.Schedule." + item.id.uuidString.lowercased()
        let folder = mac.support + "/Schedule-" + item.id.uuidString
        let plist = try Data(contentsOf: URL(fileURLWithPath: mac.agents + "/" + label + ".plist"))
        XCTAssertEqual(try PropertyListSerialization.propertyList(from: plist, format: nil) as? NSDictionary, [
            "Label": label, "ProgramArguments": [mac.runner, "tick", receipt.state], "RunAtLoad": true, "StartInterval": 60
        ] as NSDictionary)
        XCTAssertEqual(receipt.state, folder + "/state-" + receipt.generation.uuidString)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder)),
                       ["receipt.json", "state-" + receipt.generation.uuidString])
        // The published status keeps neither the command nor its arguments.
        for text in ["/Projects/Harbor", "Two words"] { XCTAssertFalse(String(reflecting: status).contains(text)) }

        // Editing, deleting or locking the draft changes nothing, and the job is still listed.
        mac.drafts = []
        mac.draftFailure = NativeDraftAccess.keyUnavailable
        XCTAssertEqual(try entry(item, on: mac).snapshot, status)
    }

    func testTwoJobsEnableReadAndDisableIndependently() throws {
        let first = draft("First"), second = draft("Second") { $0.weekdays = ["Fri", "Mon"] }, third = draft("Third")
        let mac = try makeMac(first, second, third)
        try enable(first, on: mac)
        try enable(second, on: mac)
        XCTAssertEqual(try mac.pilot.jobs().map(\.name), ["Earlier daily script", "First", "Second"])
        XCTAssertEqual(try mac.pilot.jobs().map { $0.snapshot?.phase }, [.empty, .enabled, .enabled])
        XCTAssertEqual(mac.loaded, [mac.job(first).identity.label, mac.job(second).identity.label])
        let one = try XCTUnwrap(entry(first, on: mac).snapshot?.receipt), other = try entry(second, on: mac)
        XCTAssertEqual(other.snapshot?.cadence, "Mon, Fri · 09:00 · Etc/UTC")

        // One job's generation cannot disable another.
        XCTAssertThrowsError(try mac.job(second).disable(one.generation))
        XCTAssertEqual(try entry(second, on: mac), other)

        // Without any drafts, disabling one leaves every part of the other.
        mac.drafts = []
        try mac.job(first).disable(one.generation)
        XCTAssertEqual(try entry(first, on: mac).snapshot?.phase, .disabled)
        XCTAssertEqual(try entry(second, on: mac), other)
        XCTAssertEqual(mac.loaded, [mac.job(second).identity.label])

        // A damaged job is reported as itself and holds back no other.
        try Data("{}".utf8).write(to: URL(fileURLWithPath: mac.job(first).folder + "/receipt.json"))
        let damaged = try entry(first, on: mac)
        XCTAssertNil(damaged.snapshot)
        XCTAssertTrue(damaged.problem?.contains("damaged") == true)
        XCTAssertEqual(try entry(second, on: mac), other)
        mac.drafts = [first, third]
        XCTAssertThrowsError(try enable(first, on: mac))
        try enable(third, on: mac)
        try mac.job(second).disable(XCTUnwrap(other.snapshot?.receipt).generation)
        XCTAssertEqual(mac.loaded, [mac.job(third).identity.label])
        XCTAssertEqual(try entry(third, on: mac).snapshot?.phase, .enabled)
    }

    func testReceiptCopiedFromAnotherJobIsNotAccepted() throws {
        let first = draft("First"), second = draft("Second"), mac = try makeMac(first, second)
        try enable(first, on: mac)
        try FileManager.default.copyItem(atPath: mac.job(first).folder, toPath: mac.job(second).folder)
        XCTAssertNotNil(try entry(second, on: mac).problem)
        XCTAssertThrowsError(try enable(second, on: mac))
        XCTAssertEqual(try entry(first, on: mac).snapshot?.phase, .enabled)
    }

    func testOriginalPilotIsShownAndDisabledButNeverEnabled() throws {
        let item = draft(), other = draft("Other"), mac = try makeMac(item, other)
        try mac.installOriginalPilot(item)
        let old = try XCTUnwrap(mac.pilot.jobs().first)
        XCTAssertEqual(old.id, .pilot)
        XCTAssertEqual(old.snapshot?.identity.label, "com.jaredchu.FreehandWorkspace.DailyScriptPilot")
        XCTAssertEqual(old.snapshot?.phase, .enabled)

        // The same draft cannot run twice. A different one is not held back.
        XCTAssertTrue(problem { try enable(item, on: mac) }.contains("earlier daily script"))
        for item in [item, other] {
            XCTAssertThrowsError(try mac.pilot.enable(NativeScriptApproval(item), home: "home"))
        }
        XCTAssertEqual(mac.changes, [])
        try enable(other, on: mac)
        XCTAssertEqual(try mac.pilot.jobs().first, old)

        try mac.pilot.disable(XCTUnwrap(old.snapshot?.receipt).generation)
        XCTAssertEqual(try mac.pilot.status().phase, .disabled)
        XCTAssertEqual(try entry(other, on: mac).snapshot?.phase, .enabled)
        // Nothing is opened for reuse there, but the draft can now have its own schedule.
        XCTAssertThrowsError(try mac.pilot.enable(NativeScriptApproval(item), home: "home"))
        try enable(item, on: mac)
        XCTAssertEqual(mac.loaded, [mac.job(item).identity.label, mac.job(other).identity.label])
    }

    @MainActor func testUnreadableOriginalPilotBlocksEnableUntilItIsGone() async throws {
        let item = draft(), other = draft("Other"), mac = try makeMac(item, other)
        try enable(other, on: mac)
        try mac.installOriginalPilot(item)
        try Data("{}".utf8).write(to: URL(fileURLWithPath: mac.pilot.folder + "/receipt.json"))
        XCTAssertNotNil(try mac.pilot.jobs().first?.problem)
        XCTAssertTrue(problem { try enable(item, on: mac) }.contains("earlier daily script"))

        // A damaged receipt alone neither names its draft nor shows that it is disabled.
        mac.unload(mac.pilot.identity.label)
        try FileManager.default.removeItem(atPath: mac.pilot.plist)
        XCTAssertTrue(problem { try enable(item, on: mac) }.contains("damaged"))
        XCTAssertEqual(mac.changes, [])
        let model = NativeScriptPilotModel { mac.pilot }
        await model.refresh()?.value
        XCTAssertEqual(model.label(for: NativeDashboardRow(item)), "Status unknown")
        XCTAssertFalse(model.canEnable(item.id))
        XCTAssertEqual(model.label(for: NativeDashboardRow(other)), "Enabled")

        try FileManager.default.removeItem(atPath: mac.pilot.folder)
        try enable(item, on: mac)
        XCTAssertEqual(try entry(item, on: mac).snapshot?.phase, .enabled)
    }

    @MainActor func testOriginalPilotWithoutReceiptHoldsBackEveryInactiveDraft() async throws {
        let active = draft("Active"), stopped = draft("Stopped"), item = draft()
        let mac = try makeMac(active, stopped, item), old = mac.pilot, label = old.identity.label
        for item in [active, stopped] { try enable(item, on: mac) }
        try mac.job(stopped).disable(XCTUnwrap(mac.job(stopped).status().receipt).generation)
        try mac.installOriginalPilot(item)
        let agent = try Data(contentsOf: URL(fileURLWithPath: old.plist))
        try FileManager.default.removeItem(atPath: old.folder)

        let model = NativeScriptPilotModel { mac.pilot }
        let cases: [(file: Bool, loaded: Bool, readable: Bool, phase: NativeScriptPilot.Phase)] = [
            (true, true, true, .collision), (true, false, true, .collision), (false, true, true, .collision),
            (true, false, false, .collision), (false, false, false, .unknown)
        ]
        for (file, loaded, readable, phase) in cases {
            unlink(old.plist)
            if file {
                XCTAssertTrue(FileManager.default.createFile(atPath: old.plist, contents: agent, attributes: [.posixPermissions: 0o600]))
            }
            mac.unload(label)
            if loaded { mac.load(label, path: old.plist, arguments: [mac.runner, "tick", "/old/state"]) }
            mac.unprintable = readable ? [] : [label]
            XCTAssertEqual(try old.status().phase, phase)

            for draft in [stopped, item] {
                XCTAssertTrue(problem { try enable(draft, on: mac) }.contains("earlier daily script"))
            }
            await model.refresh()?.value
            XCTAssertEqual([active, stopped, item].map { model.label(for: NativeDashboardRow($0)) },
                           ["Enabled", "Status unknown", "Status unknown"])
            for draft in [active, stopped, item] { XCTAssertFalse(model.canEnable(draft.id)) }
            // The leftover itself is never touched.
            XCTAssertNil(model.disable(.pilot))
            XCTAssertEqual(mac.changes, [])
            XCTAssertEqual(mac.loaded.contains(label), loaded)
            XCTAssertEqual(FileManager.default.fileExists(atPath: old.plist), file)
        }

        // A draft's own job can still be disabled meanwhile. Then it is held back too.
        await model.disable(.init(draft: active.id))?.value
        XCTAssertNil(model.message)
        XCTAssertEqual(try entry(active, on: mac).snapshot?.phase, .disabled)
        XCTAssertEqual(model.label(for: NativeDashboardRow(active)), "Status unknown")
        XCTAssertFalse(model.canEnable(active.id))

        mac.unprintable = []
        await model.refresh()?.value
        XCTAssertEqual([active, stopped, item].map { model.label(for: NativeDashboardRow($0)) },
                       ["Disabled", "Disabled", "Not enabled"])
        for draft in [active, stopped, item] { XCTAssertTrue(model.canEnable(draft.id)) }
        try enable(item, on: mac)
        XCTAssertEqual(mac.loaded, [mac.job(item).identity.label])
    }

    func testStatusIsReadOnlyAndListsOnlyOwnedFolders() throws {
        let item = draft(), mac = try makeMac(item)
        XCTAssertEqual(try mac.pilot.jobs().map { $0.snapshot?.phase }, [.empty])
        XCTAssertEqual(try mac.job(item).status().phase, .empty)
        XCTAssertEqual(mac.verbs, ["print", "print"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: mac.root), ["runner"])
        XCTAssertEqual(try mac.pilot.approval(home: "home", draft: item.id, revision: 1), try NativeScriptApproval(item))
        XCTAssertEqual(mac.changes, [])
        mac.printCode = 125
        XCTAssertEqual(try mac.job(item).status().phase, .unknown)
        XCTAssertFalse(try mac.job(item).status().canEnable)

        for name in ["Schedule-", "Schedule-other", "Schedule-abcdef00-0000-4000-8000-000000000000", UUID().uuidString, "Other"] {
            try FileManager.default.createDirectory(atPath: mac.support + "/" + name, withIntermediateDirectories: true)
        }
        XCTAssertEqual(try mac.pilot.jobs().map(\.id), [.pilot])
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
        // An approval never lands in another draft's schedule.
        mac.draftFailure = nil
        XCTAssertThrowsError(try mac.job(draft()).enable(NativeScriptApproval(item), home: "home"))
        XCTAssertEqual(mac.changes, [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: mac.job(item).folder), [])
    }

    func testOnlyScriptsWithinTheTimeoutLimits() throws {
        let agent = draft { $0.kind = .agent; $0.model = "example"; $0.prompt = "Summarize" }
        XCTAssertNotNil(NativeDashboardRow(agent).enableProblem)
        XCTAssertThrowsError(try NativeScriptApproval(agent))
        for timeout in ["0", "43201", "", "1.5"] {
            XCTAssertThrowsError(try NativeScriptApproval(draft { $0.timeout = timeout }), timeout)
        }
        for timeout in [1, 3601, 43200] {
            let item = draft { $0.timeout = String(timeout); $0.arguments = "" }
            XCTAssertNil(NativeDashboardRow(item).enableProblem)
            XCTAssertEqual(try NativeScriptApproval(item).command.timeoutSeconds, timeout)
            XCTAssertEqual(try NativeScriptApproval(item).command.arguments, [])
        }
    }

    func testWeekdaysAreOrderedAndAbsentWhenDaily() throws {
        // Exactly the bytes that earlier receipts were hashed from.
        let daily = try NativeScriptApproval(draft()).command
        let bytes = #"{"arguments":["--title","Two words; $HOME"],"executable":"/Projects/Harbor/report","time":"09:00","#
            + #""timeoutSeconds":90,"workingDirectory":"/Projects/Harbor","zone":"Etc/UTC"}"#
        XCTAssertEqual(String(decoding: try daily.encoded(), as: UTF8.self), bytes)
        XCTAssertEqual(try JSONDecoder().decode(NativeScriptApproval.Command.self, from: Data(bytes.utf8)), daily)

        let item = draft { $0.weekdays = ["Sun", "Wed", "Mon"] }, mac = try makeMac(item)
        XCTAssertNil(NativeDashboardRow(item).enableProblem)
        let weekly = try NativeScriptApproval(item).command
        XCTAssertEqual(weekly.weekdays, ["Mon", "Wed", "Sun"])
        XCTAssertNotEqual(try weekly.digest(), try daily.digest())
        XCTAssertThrowsError(try NativeScriptApproval(draft { $0.weekdays = [] }))

        try enable(item, on: mac)
        let status = try mac.job(item).status()
        XCTAssertEqual(status.phase, .enabled)
        XCTAssertEqual(status.cadence, "Mon, Wed, Sun · 09:00 · Etc/UTC")
        let receipt = try XCTUnwrap(status.receipt)
        XCTAssertEqual(mac.plan(receipt.state)?["weekdays"] as? [String], ["Mon", "Wed", "Sun"])

        // A runner that stored other days is not running the approved plan.
        mac.edit(receipt.state) {
            var plan = $0["plan"] as? [String: Any] ?? [:]
            plan["weekdays"] = nil
            $0["plan"] = plan
        }
        XCTAssertEqual(try mac.job(item).status().phase, .unknown)
    }

    func testFailedRegistrationStaysVisibleAndCanBeDisabledThenReplaced() throws {
        let item = draft(), next = draft("Next", id: item.id, revision: 2), mac = try makeMac(item)
        mac.bootstrapCode = 5
        XCTAssertTrue(problem { try enable(item, on: mac) }.contains("launchctl exit 5"))
        XCTAssertEqual(mac.changes, ["enable", "agent-plist", "bootstrap"])  // No retry.
        let failed = try mac.job(item).status()
        XCTAssertEqual(failed.phase, .incomplete)
        mac.drafts = [next]
        XCTAssertThrowsError(try enable(next, on: mac))

        // Independent of the draft library.
        mac.draftFailure = NativeDraftAccess.keyUnavailable
        let old = try XCTUnwrap(failed.receipt)
        try mac.job(item).disable(old.generation)
        XCTAssertEqual(try mac.job(item).status().phase, .disabled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: mac.job(item).plist))

        mac.draftFailure = nil
        mac.bootstrapCode = 0
        try enable(next, on: mac)
        let current = try mac.job(item).status()
        XCTAssertEqual(current.phase, .enabled)
        XCTAssertEqual(current.receipt?.revision, 2)
        XCTAssertNotEqual(current.receipt?.state, old.state)
        for name in ["state-" + old.generation.uuidString, "receipt-" + old.generation.uuidString + ".json"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: mac.job(item).folder + "/" + name))
        }
        // A control left over from the earlier status cannot disable the new activation.
        XCTAssertThrowsError(try mac.job(item).disable(old.generation))
        XCTAssertEqual(try mac.job(item).status().phase, .enabled)
    }

    func testRefusedPlanIsNotStartedAndDoesNotBlockAnotherAttempt() throws {
        let refused = draft { $0.executable = "/refused" }, good = draft("Good", id: refused.id, revision: 2)
        let mac = try makeMac(refused)
        XCTAssertTrue(problem { try enable(refused, on: mac) }.contains("/refused is not an executable file."))
        XCTAssertEqual(mac.changes, ["enable"])
        let status = try mac.job(refused).status()
        XCTAssertEqual(status.phase, .notStarted)
        XCTAssertFalse(status.canDisable)
        mac.drafts = [good]
        try enable(good, on: mac)
        XCTAssertEqual(try mac.job(good).status().phase, .enabled)
    }

    func testUnknownOrDifferentRegistrationIsNeverEnabledOrUnloaded() throws {
        let item = draft(), mac = try makeMac(item), job = mac.job(item)
        try enable(item, on: mac)
        let generation = try XCTUnwrap(job.status().receipt).generation
        mac.printCode = 125
        XCTAssertEqual(try job.status().phase, .incomplete)
        mac.printCode = nil
        mac.load(job.identity.label, path: job.plist, arguments: [mac.runner, "tick", "/other/state"])
        XCTAssertEqual(try job.status().phase, .incomplete)

        mac.forgetCalls()
        XCTAssertTrue(problem { try job.disable(generation) }.contains("New runs are stopped"))
        XCTAssertEqual(mac.changes, ["disable"])
        XCTAssertEqual(mac.loaded, [job.identity.label])
        XCTAssertTrue(FileManager.default.fileExists(atPath: job.plist))
        let status = try job.status()
        XCTAssertEqual(status.phase, .stopping)
        XCTAssertFalse(status.canEnable)
    }

    func testDisableNeverUnloadsAClaimedRun() throws {
        let item = draft(), mac = try makeMac(item), job = mac.job(item)
        try enable(item, on: mac)
        let receipt = try XCTUnwrap(job.status().receipt)
        mac.edit(receipt.state) {
            $0["held"] = true
            $0["nextSlot"] = nil
            $0["latestRun"] = ["slot": "2027-01-02T09:00:00Z", "result": "pending", "claimedAt": "2027-01-02T09:00:05Z"]
        }
        XCTAssertEqual(try job.status().phase, .held)
        mac.forgetCalls()
        try job.disable(receipt.generation)
        XCTAssertEqual(mac.changes, ["disable"])
        XCTAssertEqual(mac.loaded, [job.identity.label])
        var status = try job.status()
        XCTAssertEqual(status.phase, .stopping)
        XCTAssertFalse(status.canEnable)
        XCTAssertTrue(status.canDisable)
        // The manual way out names this job, not another.
        for name in [job.identity.label, job.identity.folder] { XCTAssertTrue(status.explanation?.contains(name) == true) }

        mac.edit(receipt.state) {
            $0["held"] = false
            $0["latestRun"] = ["slot": "2027-01-02T09:00:00Z", "result": "failed", "claimedAt": "2027-01-02T09:00:05Z",
                               "finishedAt": "2027-01-02T09:01:00Z", "exitCode": 3] as [String: Any]
        }
        try job.disable(receipt.generation)
        XCTAssertEqual(mac.changes, ["disable", "disable", "bootout"])
        status = try job.status()
        XCTAssertEqual(status.phase, .disabled)
        XCTAssertEqual(status.job?.latestRun?.exitCode, 3)
    }

    func testUnconfirmedUnloadKeepsTheAgentFileAndBlocksEnable() throws {
        let item = draft(), mac = try makeMac(item), job = mac.job(item)
        try enable(item, on: mac)
        mac.unloads = false
        let generation = try XCTUnwrap(job.status().receipt).generation
        XCTAssertTrue(problem { try job.disable(generation) }.contains("did not confirm unloading"))
        XCTAssertEqual(mac.changes.filter { $0 == "bootout" }.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: job.plist))
        XCTAssertEqual(try job.status().phase, .stopping)
        XCTAssertThrowsError(try enable(item, on: mac))
    }

    func testUnmanagedLabelOrFileIsLeftAlone() throws {
        let item = draft(), mac = try makeMac(item), job = mac.job(item)
        mac.load(job.identity.label, path: "/elsewhere.plist", arguments: ["/usr/bin/true"])
        XCTAssertEqual(try job.status().phase, .collision)
        XCTAssertThrowsError(try enable(item, on: mac))
        mac.unload(job.identity.label)

        try FileManager.default.createDirectory(atPath: mac.agents, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let original = Data("unmanaged".utf8), file = URL(fileURLWithPath: job.plist)
        try original.write(to: file)
        XCTAssertEqual(try job.status().phase, .collision)
        XCTAssertThrowsError(try enable(item, on: mac))
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(mac.changes, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.folder + "/receipt.json"))
    }

    func testMissingRunnerAndDamagedReceiptAreNotReportedAsDisabled() throws {
        let item = draft(), mac = try makeMac(item), job = mac.job(item)
        mac.runnerAvailable = false
        XCTAssertThrowsError(try enable(item, on: mac))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: mac.root), ["runner"])

        mac.runnerAvailable = true
        try enable(item, on: mac)
        mac.runnerAvailable = false
        let status = try job.status()
        XCTAssertEqual(status.phase, .unknown)
        XCTAssertEqual(status.explanation, "The bundled script runner is missing.")
        XCTAssertFalse(status.canEnable)

        // launchd would keep using the recorded path, so losing that copy is not "enabled".
        mac.runnerAvailable = true
        try FileManager.default.removeItem(atPath: mac.runner)
        XCTAssertEqual(try job.status().phase, .incomplete)

        try Data("{}".utf8).write(to: URL(fileURLWithPath: job.folder + "/receipt.json"))
        XCTAssertThrowsError(try job.status())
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
        let daily = draft {
            $0.executable = "/usr/bin/true"
            $0.arguments = "Two words; $HOME"
            $0.project = mac.root
        }
        // Needs the runner that accepts weekdays and long timeouts.
        let weekly = draft("Weekly") {
            $0.executable = "/usr/bin/true"
            $0.project = mac.root
            $0.weekdays = ["Sat", "Tue"]
            $0.timeout = "43200"
        }
        mac.drafts = [daily, weekly]
        for item in [daily, weekly] {
            try enable(item, on: mac)
            let reopened = try mac.job(item).status()
            XCTAssertEqual(reopened.phase, .enabled)
            XCTAssertNotNil(reopened.job?.nextSlot)
            XCTAssertNil(reopened.job?.latestRun)
        }
        mac.drafts = []
        for item in [daily, weekly] {
            try mac.job(item).disable(XCTUnwrap(mac.job(item).status().receipt).generation)
            let disabled = try mac.job(item).status()
            XCTAssertEqual(disabled.phase, .disabled)
            XCTAssertNil(disabled.job?.nextSlot)
        }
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
        let service = "gui/\(getuid())/" + NativeScriptPilot.Identity(draft: UUID()).label
        let head = service + " = {\n"
        let body = "\tpath = /a b.plist\n\tprogram = /run\n\targuments = {\n\t\t/run\n\t\ttick\n\t}\n"
        let found = try XCTUnwrap(NativeScriptPilot.registration(head + body + "}\n", of: service))
        XCTAssertEqual(found.path, "/a b.plist")
        XCTAssertEqual(found.program, "/run")
        XCTAssertEqual(found.arguments, ["/run", "tick"])
        for text in ["", body, head + body, "other = {\n" + body + "}\n", head + body + body + "}\n", head + "\tpath = /a\n}\n",
                     head + body + "\tpath = /second\n}\n"] {
            XCTAssertNil(NativeScriptPilot.registration(text, of: service), text)
        }
    }

    func testAnotherOwnerOfTheLockBlocksOnlyThatJob() throws {
        let item = draft(), other = draft("Other"), mac = try makeMac(item, other), job = mac.job(item)
        try enable(item, on: mac)
        let generation = try XCTUnwrap(job.status().receipt).generation
        let fd = open(job.folder, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        mac.forgetCalls()
        XCTAssertThrowsError(try job.disable(generation))
        XCTAssertThrowsError(try job.status())
        XCTAssertEqual(mac.verbs, [])
        try enable(other, on: mac)
        XCTAssertEqual(try entry(other, on: mac).snapshot?.phase, .enabled)
        XCTAssertNotNil(try entry(item, on: mac).problem)
        close(fd)
        XCTAssertEqual(try job.status().phase, .enabled)
    }

    @MainActor func testModelIsSingleFlightAndLabelsOnlyTheApprovedRevision() async throws {
        let item = draft(), other = draft("Other"), mac = try makeMac(item, other)
        let model = NativeScriptPilotModel { mac.pilot }
        let row = NativeDashboardRow(item), id = NativeScriptPilot.Identity(draft: item.id)
        XCTAssertEqual(model.label(for: row), "Not checked")
        XCTAssertFalse(model.canEnable(item.id))
        await model.refresh()?.value
        XCTAssertEqual(model.label(for: row), "Not enabled")
        XCTAssertTrue(model.canEnable(item.id))

        let approval = try await model.review(home: "home", draft: item.id, revision: 1)
        let running = model.enable(approval, home: "home")
        XCTAssertNotNil(running)
        XCTAssertNil(model.enable(approval, home: "home"))
        XCTAssertNil(model.refresh())
        await running?.value
        XCTAssertNil(model.message)
        XCTAssertEqual(mac.changes, ["enable", "agent-plist", "bootstrap"])
        XCTAssertEqual(model.title, "1 enabled")
        XCTAssertEqual(model.label(for: row), "Enabled")
        XCTAssertFalse(model.canEnable(item.id))
        XCTAssertEqual(model.label(for: NativeDashboardRow(draft(id: item.id, revision: 2))), "Revision 1: Enabled")
        XCTAssertEqual(model.label(for: NativeDashboardRow(other)), "Not enabled")
        XCTAssertTrue(model.canEnable(other.id))
        await model.enable(try NativeScriptApproval(other), home: "home")?.value
        XCTAssertEqual(model.title, "2 enabled")

        // A second window or a reopened app reads the same jobs and can stop one without its draft.
        mac.drafts = []
        let reopened = NativeScriptPilotModel { mac.pilot }
        await reopened.refresh()?.value
        XCTAssertEqual(reopened.jobs, model.jobs)
        await reopened.disable(id)?.value
        XCTAssertNil(reopened.message)
        XCTAssertEqual(reopened.label(for: row), "Disabled")
        XCTAssertEqual(reopened.label(for: NativeDashboardRow(other)), "Enabled")
        XCTAssertNil(reopened.disable(id))

        // The first window still shows its old status. Its action ends with the truth, named for its own job.
        await model.enable(approval, home: "home")?.value
        XCTAssertNotNil(model.message)
        XCTAssertEqual(model.subject, id)
        XCTAssertEqual(model.label(for: row), "Disabled")
        XCTAssertEqual(model.label(for: NativeDashboardRow(other)), "Enabled")
    }

    @MainActor func testModelShowsTheOriginalPilotForItsDraftOnly() async throws {
        let item = draft(), other = draft("Other"), mac = try makeMac(item, other)
        try mac.installOriginalPilot(item)
        let model = NativeScriptPilotModel { mac.pilot }
        await model.refresh()?.value
        XCTAssertEqual(model.label(for: NativeDashboardRow(item)), "Enabled")
        XCTAssertFalse(model.canEnable(item.id))
        XCTAssertEqual(model.label(for: NativeDashboardRow(other)), "Not enabled")
        XCTAssertTrue(model.canEnable(other.id))
        await model.disable(.pilot)?.value
        XCTAssertNil(model.message)
        XCTAssertEqual(model.label(for: NativeDashboardRow(item)), "Disabled")
        XCTAssertTrue(model.canEnable(item.id))
    }

    @MainActor func testUnreadableStatusIsUnknown() async {
        let model = NativeScriptPilotModel { throw NativeScriptPilotError("No access") }
        await model.refresh()?.value
        XCTAssertNil(model.jobs)
        XCTAssertEqual(model.message, "No access")
        XCTAssertEqual(model.title, "Status unknown")
        XCTAssertEqual(model.label(for: NativeDashboardRow(draft())), "Status unknown")
    }
}
