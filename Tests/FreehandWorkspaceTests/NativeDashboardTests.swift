import CryptoKit
import XCTest
@testable import FreehandWorkspace

final class NativeDashboardTests: XCTestCase {
    private let plan = NativePlan(name: "Morning Brief", project: "/private/Harbor", time: "08:00",
                                  zone: "Asia/Ho_Chi_Minh", access: .read, model: "example", prompt: "Do not display")
    private final class Keys: NativeDraftKeys, @unchecked Sendable {
        // Synchronous file tests only.
        var items: [String: SymmetricKey] = [:]
        var seeding = false
        func read(account: String) throws -> SymmetricKey {
            guard let key = items[account] else { throw NativeDraftAccess.keyUnavailable }
            return key
        }
        func insert(_ key: SymmetricKey, account: String) throws {
            if seeding { items[account] = key; return }
            XCTFail("Browsing must not insert a key")
            throw NativeDraftAccess.keyUnavailable
        }
    }

    func testKeychainSnapshotSeesExternalSaveAndDeletionWithoutWriting() throws {
        let home = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        let keys = Keys()
        let library = try NativeDraftStore.automatic(home: home.path, allowNew: true, keys: keys)
        let review = try XCTUnwrap(NativeReview(plan, editing: nil, projects: [plan.project], now: Date()))
        keys.seeding = true
        let receipt = try NativeScheduleCLI.prepare(.create(plan), in: library, projects: [plan.project], now: Date())
            .approve(in: library)
        keys.seeding = false
        let path = home.appendingPathComponent("workspace-native-drafts/drafts.v1")
        let original = try Data(contentsOf: path)
        let rows = try NativeDraftStore.dashboard(home: home.path, keys: keys)
        XCTAssertEqual(rows.count, 1)
        let row = try XCTUnwrap(rows.first)
        XCTAssertTrue(String(decoding: receipt, as: UTF8.self).contains(row.id.uuidString))
        XCTAssertEqual(row.name, review.draft.plan.name)
        XCTAssertThrowsError(try NativeDraftStore.dashboard(home: home.path, keys: Keys())) { error in
            guard case NativeDraftAccess.keyUnavailable = error else { return XCTFail() }
        }
        XCTAssertEqual(try Data(contentsOf: path), original)
        let writer = try NativeDraftStore.automatic(home: home.path, allowNew: false, keys: keys)
        _ = try writer.deleting(XCTUnwrap(writer.drafts.first))
        XCTAssertTrue(try NativeDraftStore.dashboard(home: home.path, keys: keys).isEmpty)
    }

    func testReadDoesNotCreateDirectoryOrTreatErrorsAsEmpty() throws {
        let home = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        let keys = Keys()
        func read(_ password: String? = nil) throws -> [NativeDashboardRow] {
            try NativeDraftStore.dashboard(home: home.path, password: password, keys: keys)
        }
        XCTAssertEqual(try read(), [])
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: home.path).isEmpty)
        _ = try NativeDraftStore.automatic(home: home.path, allowNew: true, keys: keys)
        XCTAssertEqual(try read(), [])
        let password = "example test only"
        let review = try XCTUnwrap(NativeReview(plan, editing: nil, projects: [plan.project], now: Date()))
        let saved = try NativeDraftStore.openLibrary(home: home.path, password: password, create: true).saving(review)
        var changed = plan
        changed.name = "New title"
        let edit = try XCTUnwrap(NativeReview(changed, editing: review.draft, projects: [plan.project], now: Date()))
        _ = try saved.saving(edit)
        let path = home.appendingPathComponent("workspace-native-drafts/drafts.v1")
        let original = try Data(contentsOf: path)
        XCTAssertThrowsError(try read()) { error in
            guard case NativeDraftAccess.passphraseRequired = error else { return XCTFail() }
        }
        XCTAssertThrowsError(try read("wrong passphrase"))
        XCTAssertEqual(try read(password), [NativeDashboardRow(edit.draft)])
        XCTAssertEqual(try Data(contentsOf: path), original)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path.path)
        XCTAssertThrowsError(try read())
    }

    func testMetadataAndCalendarAreNotExecutionEvidence() throws {
        let row = NativeDashboardRow(.init(id: UUID(), revision: 2, plan: plan))
        XCTAssertEqual(row.project, "Harbor")
        XCTAssertEqual(row.model, "example · medium")
        XCTAssertFalse(String(reflecting: row).contains(plan.prompt))
        XCTAssertFalse(String(reflecting: row).contains(plan.project))
        let now = Date(timeIntervalSince1970: 1_735_689_600)
        XCTAssertEqual(row.preview(after: now).map { $0.timeIntervalSince(now) }, [3600, 90000, 176400])
        var script = plan
        script.kind = .script
        script.executable = "/sensitive/command"
        script.arguments = "secret-argument"
        let other = NativeDashboardRow(.init(id: UUID(), revision: 1, plan: script.effective))
        XCTAssertNil(other.model)
        for text in [script.executable, script.arguments] { XCTAssertFalse(String(reflecting: other).contains(text)) }
    }

    @MainActor func testSearchRefreshAndClose() async throws {
        let first = NativeDashboardRow(.init(id: UUID(), revision: 1, plan: plan))
        let other = NativeDashboardRow(.init(id: UUID(), revision: 1, plan: plan))
        let dashboard = NativeDashboard { _, _ in [first, other] }
        await dashboard.refresh(home: "fixture")?.value
        dashboard.select(other.id)
        for search in ["morning", "Harbor", "AI agent", "08:00", other.id.uuidString] {
            dashboard.query = search
            XCTAssertEqual(dashboard.selectedRow, other)
        }
        await dashboard.refresh(home: "fixture")?.value
        XCTAssertEqual(dashboard.visible, [other])
        XCTAssertEqual(dashboard.selectedRow, other)
        dashboard.query = plan.prompt
        XCTAssertNil(dashboard.selectedRow)
        XCTAssertTrue(dashboard.visible.isEmpty)
        dashboard.close()
        XCTAssertEqual(dashboard.state, .idle)
        XCTAssertEqual(dashboard.query, "")
        XCTAssertTrue(dashboard.rows.isEmpty)
    }

    @MainActor func testFailedRefreshClearsSnapshotAndDistinguishesLocks() async throws {
        let row = NativeDashboardRow(.init(id: UUID(), revision: 1, plan: plan))
        let dashboard = NativeDashboard { mode, _ in
            switch mode {
            case "key": throw NativeDraftAccess.keyUnavailable
            case "legacy": throw NativeDraftAccess.passphraseRequired
            case "failure": throw NativeDraftStore.Failure.unavailable
            default: return [row]
            }
        }
        for (mode, expected) in [("key", NativeDashboard.State.keyUnavailable), ("legacy", .locked), ("failure", .unavailable)] {
            await dashboard.refresh(home: "ok")?.value
            dashboard.select(row.id)
            await dashboard.refresh(home: mode)?.value
            XCTAssertEqual(dashboard.state, expected)
            XCTAssertTrue(dashboard.rows.isEmpty)
            XCTAssertNil(dashboard.selected)
        }
    }

    @MainActor func testLateReadCannotUndoCloseOrReplaceNewerSnapshot() async throws {
        let old = NativeDashboardRow(.init(id: UUID(), revision: 1, plan: plan))
        let current = NativeDashboardRow(.init(id: old.id, revision: 2, plan: plan))
        for close in [false, true] {
            let dashboard = NativeDashboard { source, _ in
                if source == "late" { try? await Task.sleep(for: .seconds(2)); return [old] }
                return [current]
            }
            let late = dashboard.refresh(home: "late")
            await Task.yield()
            if close { dashboard.close() } else { await dashboard.refresh(home: "new")?.value }
            await late?.value
            XCTAssertEqual(dashboard.rows, close ? [] : [current])
        }
    }
}
