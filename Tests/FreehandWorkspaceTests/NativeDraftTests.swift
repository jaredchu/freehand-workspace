import CryptoKit
import XCTest
@testable import FreehandWorkspace

final class NativeDraftTests: XCTestCase {
    private var home: URL!
    private var library: URL { home.appendingPathComponent("workspace-native-drafts/drafts.v1") }
    private let password = "only a synthetic sample"
    private let agent = NativePlan(name: "Private notes", project: "/Projects/Harbor", access: .read,
                                   model: "example/agent", prompt: "Tóm tắt\n\tA fictional sample.")

    override func setUpWithError() throws {
        let root = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        let canonical = try XCTUnwrap(realpath(root, nil))
        defer { free(canonical) }
        home = URL(fileURLWithPath: String(cString: canonical)).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        if let home { try FileManager.default.removeItem(at: home) }
    }

    private func open(_ create: Bool = false) throws -> NativeDraftStore {
        try NativeDraftStore.openLibrary(home: home.path, password: password, create: create)
    }

    private func review(_ plan: NativePlan, editing: NativeDraft? = nil) throws -> NativeReview {
        try XCTUnwrap(NativeReview(plan, editing: editing, projects: [agent.project], now: Date()))
    }

    func testCreateEditReopenAndDeleteOnlySelectedHistory() throws {
        let blank = try open(true)
        XCTAssertTrue(try open().drafts.isEmpty)
        var plan = agent
        plan.executable = "/not/saved"
        let initial = try review(plan)
        XCTAssertEqual(initial.dates.count, 3)
        XCTAssertEqual(initial.draft.plan, agent)
        let first = try blank.saving(initial)
        let other = try review(agent)
        let two = try first.saving(other)
        XCTAssertNotEqual(initial.draft.id, other.draft.id)
        plan.kind = .script
        plan.arguments = "--name\nSample text\n$(not executed)"
        let changed = try review(plan, editing: initial.draft)
        XCTAssertEqual(changed.draft.revision, 2)
        XCTAssertEqual(changed.draft.id, initial.draft.id)
        XCTAssertEqual(changed.draft.plan.prompt, "")
        XCTAssertEqual(changed.draft.plan.model, "")
        XCTAssertEqual(changed.draft.plan.effort, "")
        _ = try two.saving(changed)
        let reopened = try open()
        XCTAssertEqual(reopened.drafts, [changed.draft, other.draft])
        let bytes = try Data(contentsOf: library)
        for value in [agent.name, agent.project, agent.model, plan.executable, password, "fictional sample"] {
            XCTAssertNil(bytes.range(of: Data(value.utf8)))
        }
        let folder = library.deletingLastPathComponent()
        let (_, clear) = try EncryptedDraftFile.unlock(.native, path: folder.path, password: password, create: false)
        XCTAssertEqual(try JSONDecoder().decode([NativeDraft].self, from: XCTUnwrap(clear)), [initial.draft, other.draft, changed.draft])
        let remaining = try reopened.deleting(changed.draft)
        XCTAssertEqual(try open().drafts, [other.draft])
        _ = try remaining.deleting(other.draft)
        XCTAssertTrue(try open().drafts.isEmpty)
    }

    func testStaleEditorAndStaleDeletionCannotOverwriteOtherWindow() throws {
        let initial = try review(agent)
        let older = try open(true).saving(initial)
        var changed = agent
        changed.name = "Edited"
        let edit = try review(changed, editing: initial.draft)
        let newer = try open().saving(edit)
        XCTAssertThrowsError(try older.saving(edit))
        XCTAssertThrowsError(try older.deleting(initial.draft))
        XCTAssertThrowsError(try newer.saving(edit))
        XCTAssertThrowsError(try newer.deleting(initial.draft))
        XCTAssertEqual(try open().drafts, [edit.draft])
    }

    func testLibraryIsolationAndTamperFailClosed() throws {
        XCTAssertThrowsError(try open())
        let created = try open(true)
        XCTAssertThrowsError(try open(true))
        XCTAssertThrowsError(try NativeDraftStore.openLibrary(home: home.path, password: "another incorrect password", create: false))
        let copy = home.appendingPathComponent("workspace-preview-drafts")
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let (sample, _) = try EncryptedDraftFile.unlock(.sample, path: copy.path, password: password, create: true)
        _ = try sample.saving(Data(#"{"drafts":[],"previous":{}}"#.utf8))
        XCTAssertTrue(try ScheduleDraftStore.openLibrary(path: copy.path, password: password, create: false).drafts.isEmpty)
        try Data(contentsOf: library).write(to: copy.appendingPathComponent("drafts.v1"))
        XCTAssertThrowsError(try ScheduleDraftStore.openLibrary(path: copy.path, password: password, create: false)) { error in
            guard case CryptoKitError.authenticationFailure = error else { return XCTFail("Expected an authentication error, got \(error)") }
        }
        var data = try Data(contentsOf: library)
        data[data.count - 1] ^= 1
        try data.write(to: library)
        XCTAssertThrowsError(try open())
        XCTAssertThrowsError(try created.saving(review(agent)))
        XCTAssertEqual(try Data(contentsOf: library), data)
    }

    func testRejectSymlinkAndInsecureModes() throws {
        let folder = library.deletingLastPathComponent()
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: home)
        XCTAssertThrowsError(try open(true))
        try FileManager.default.removeItem(at: folder)
        _ = try open(true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        XCTAssertThrowsError(try open())
    }

    func testReviewNormalizesNewlinesAndRequiresAnEffectiveChange() throws {
        var plan = agent
        plan.prompt = "First\r\nSecond\rThird"
        let initial = try review(plan)
        XCTAssertEqual(initial.draft.plan.prompt, "First\nSecond\nThird")
        plan.executable = "/inactive/input"
        XCTAssertNil(NativeReview(plan, editing: initial.draft, projects: [agent.project], now: Date()))
        plan.prompt = "New content"
        XCTAssertEqual(try review(plan, editing: initial.draft).draft.revision, 2)
    }

    func testValidationRejectsMissingProjectInvalidCalendarAndMisleadingInputs() throws {
        XCTAssertNil(NativeReview(agent, editing: nil, projects: [], now: Date()))
        for (key, value) in [(\NativePlan.model, "-model"), (\.name, "a\u{202e}b"), (\.prompt, "\0"),
                             (\.effort, "unsupported"), (\.time, "24:00"), (\.zone, "unknown"), (\.timeout, "0")] {
            var plan = agent
            plan[keyPath: key] = value
            XCTAssertNil(NativeReview(plan, editing: nil, projects: [agent.project], now: Date()))
        }
        var script = agent
        script.kind = .script
        for path in ["", "relative", "/bin/../other", "/bin/", "/bin/a\ncmd"] {
            script.executable = path
            XCTAssertNil(NativeReview(script, editing: nil, projects: [agent.project], now: Date()))
        }
        script.executable = "/fictional/bin/report"
        script.arguments = "one\n\ntwo"
        XCTAssertNil(NativeReview(script, editing: nil, projects: [agent.project], now: Date()))
    }
}
