import XCTest
@testable import FreehandWorkspace

final class NativeHelperTests: XCTestCase {
    private func fixture() throws -> (URL, Data) {
        guard let path = ProcessInfo.processInfo.environment["WORKSPACE_TEST_PREVIEW"] else {
            throw XCTSkip("Set WORKSPACE_TEST_PREVIEW to a trusted staged Preview app")
        }
        let app = try XCTUnwrap(Bundle(path: path))
        XCTAssertEqual(app.bundleIdentifier, NativeHelper.previewID)
        let pin = try XCTUnwrap(app.infoDictionary?["ScheduleHelperCDHash"] as? Data)
        return (app.bundleURL, pin)
    }

    private func scratch() throws -> URL {
        let tmp = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        let root = URL(fileURLWithPath: tmp).resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Contents/Helpers"),
                                                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    private let relative = "Contents/Helpers/freehand-schedule-helper"

    func testPinnedHelperWaitsForFixedChild() throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("Needs launch constraints") }
        let (app, pin) = try fixture()
        let helper = try NativeHelper(bundle: app, pin: pin)
        let start = ContinuousClock.now
        XCTAssertEqual(try helper.probe(), .passed)
        XCTAssertGreaterThanOrEqual(start.duration(to: .now), .seconds(2))
    }

    func testMissingBadPinAndLinkedHelperRejected() throws {
        let (app, pin) = try fixture()
        let root = try scratch(), path = root.appendingPathComponent(relative)
        XCTAssertThrowsError(try NativeHelper(bundle: root, pin: pin))
        XCTAssertThrowsError(try NativeHelper(bundle: app, pin: Data(repeating: 0, count: 20)))
        try FileManager.default.createSymbolicLink(at: path, withDestinationURL: app.appendingPathComponent(relative))
        XCTAssertThrowsError(try NativeHelper(bundle: root, pin: pin))
    }

    func testSubstitutionAfterStaticCheckFailsAtLaunch() throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("Needs launch constraints") }
        let (app, pin) = try fixture()
        let root = try scratch(), path = root.appendingPathComponent(relative)
        try FileManager.default.copyItem(at: app.appendingPathComponent(relative), to: path)
        let helper = try NativeHelper(bundle: root, pin: pin)
        try FileManager.default.removeItem(at: path)
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: path.path)
        XCTAssertThrowsError(try NativeHelper(bundle: root, pin: pin))
        // This fixture normally exits zero. macOS may reject spawn immediately
        // or signal the process before its entry point, even though run() returned.
        do {
            let result = try helper.probe()
            XCTAssertEqual(result, .signalled(SIGKILL))
        }
        catch { XCTAssertEqual((error as NSError).domain, NSCocoaErrorDomain) }
    }
}
