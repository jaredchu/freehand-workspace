import CryptoKit
import XCTest
@testable import FreehandWorkspace

final class NativeDraftKeychainTests: XCTestCase {
    // Each fake is confined to a single synchronous test. Never call the user's Keychain.
    private final class Keys: NativeDraftKeys, @unchecked Sendable {
        var items: [String: SymmetricKey] = [:]
        var reject = false
        var denyRead = false
        var reads = 0
        func insert(_ key: SymmetricKey, account: String) throws {
            guard !reject, items[account] == nil else { throw NativeDraftAccess.keyUnavailable }
            items[account] = key
        }
        func read(account: String) throws -> SymmetricKey {
            reads += 1
            guard !denyRead, let key = items[account] else { throw NativeDraftAccess.keyUnavailable }
            return key
        }
    }
    private var home: URL!
    private let keys = Keys()
    private let plan = NativePlan(name: "Harbor sample", project: "/fiction", model: "example", prompt: "Private body")
    private var file: URL { home.appendingPathComponent("workspace-native-drafts/drafts.v1") }
    private var exists: Bool { FileManager.default.fileExists(atPath: file.path) }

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

    private func open(_ new: Bool = true) throws -> NativeDraftStore {
        try NativeDraftStore.automatic(home: home.path, allowNew: new, keys: keys)
    }
    private func review() throws -> NativeReview {
        try XCTUnwrap(NativeReview(plan, editing: nil, projects: [plan.project], now: Date()))
    }

    func testReviewWritesNothingUntilApprovedAndReopensWithoutPassphrase() throws {
        XCTAssertThrowsError(try open(false))
        let library = try open()
        let decision = try NativeScheduleCLI.prepare(.create(plan), in: library, projects: [plan.project], now: Date())
        XCTAssertTrue(keys.items.isEmpty)
        XCTAssertFalse(exists)
        let receipt = try decision.approve(in: library)
        XCTAssertEqual(keys.items.count, 1)
        let key = try XCTUnwrap(keys.items.values.first)
        XCTAssertEqual(key.bitCount, 256)
        let encrypted = try Data(contentsOf: file)
        for data in [encrypted, receipt] {
            XCTAssertNil(data.range(of: Data(plan.prompt.utf8)))
            XCTAssertNil(data.range(of: key.withUnsafeBytes { Data($0) }))
        }
        let item = try XCTUnwrap(open(false).drafts.first)
        XCTAssertEqual(item.plan, plan)
        var changed = plan
        changed.name = "Updated"
        let edit = try XCTUnwrap(NativeReview(changed, editing: item, projects: [plan.project], now: Date()))
        _ = try open().saving(edit)
        XCTAssertEqual(try open().drafts, [edit.draft])
        _ = try open().deleting(edit.draft)
        XCTAssertTrue(try open().drafts.isEmpty)
        XCTAssertEqual(Array(keys.items.values), [key])
    }

    func testCompetingFirstSavesAndLibraryIsolation() throws {
        let first = try open(), second = try open()
        _ = try first.saving(review())
        XCTAssertThrowsError(try second.saving(review()))
        XCTAssertEqual(keys.items.count, 1)
        let other = home.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        _ = try NativeDraftStore.automatic(home: other.path, allowNew: true, keys: keys).saving(review())
        XCTAssertEqual(keys.items.count, 2)
        XCTAssertNotEqual(Array(keys.items.values)[0], Array(keys.items.values)[1])
        XCTAssertEqual(try open(false).drafts.count, 1)
    }

    func testOldLibraryStaysPassphraseProtectedAndWinsRace() throws {
        let blank = try open()
        let password = "synthetic test only"
        let old = try NativeDraftStore.openLibrary(home: home.path, password: password, create: true).saving(review())
        let original = try Data(contentsOf: file)
        XCTAssertThrowsError(try open()) { error in
            guard case NativeDraftAccess.passphraseRequired = error else { return XCTFail("Expected original password route") }
        }
        XCTAssertThrowsError(try blank.saving(review()))
        XCTAssertThrowsError(try NativeDraftStore.openLibrary(home: home.path, password: "incorrect password", create: false))
        XCTAssertEqual(try NativeDraftStore.openLibrary(home: home.path, password: password, create: false).drafts, old.drafts)
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(keys.reads, 0)
        XCTAssertTrue(keys.items.isEmpty)
    }

    func testDeniedInsertAndFailedReadbackNeverPublish() throws {
        keys.reject = true
        XCTAssertThrowsError(try open().saving(review()))
        XCTAssertFalse(exists)
        keys.reject = false
        keys.denyRead = true
        XCTAssertThrowsError(try open().saving(review()))
        XCTAssertFalse(exists)
        XCTAssertEqual(keys.items.count, 1) // Inaccessible orphan, never overwrite or delete it.
        XCTAssertEqual(NativeScheduleCLI.issue(for: NativeDraftAccess.keyUnavailable), .keyUnavailable)
    }

    func testLostChangedOrDeniedKeyCannotReplaceLibraryEvenFromOpenWindow() throws {
        let opened = try open().saving(review())
        let original = try Data(contentsOf: file)
        let id = try XCTUnwrap(keys.items.keys.first)
        keys.denyRead = true
        XCTAssertThrowsError(try open())
        XCTAssertThrowsError(try opened.saving(review()))
        keys.denyRead = false
        keys.items[id] = nil
        XCTAssertThrowsError(try open())
        XCTAssertThrowsError(try opened.saving(review()))
        XCTAssertTrue(keys.items.isEmpty)
        keys.items[id] = SymmetricKey(size: .bits256)
        XCTAssertThrowsError(try open())
        XCTAssertThrowsError(try opened.saving(review()))
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testCorruptionAndChangedAccountCannotPublish() throws {
        let opened = try open().saving(review())
        var data = try Data(contentsOf: file)
        let initial = try XCTUnwrap(keys.items.values.first)
        data[16] ^= 1
        keys.items[data[16..<32].map { String(format: "%02x", $0) }.joined()] = initial
        try data.write(to: file)
        XCTAssertThrowsError(try open())
        XCTAssertThrowsError(try opened.saving(review()))
        XCTAssertEqual(try Data(contentsOf: file), data)
    }
}
