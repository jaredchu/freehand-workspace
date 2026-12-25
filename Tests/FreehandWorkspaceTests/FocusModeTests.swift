import SwiftUI
import XCTest
@testable import FreehandCore
@testable import FreehandWorkspace

/// Focus Mode's pure status filter, section paging and constants (FW-011). Synthetic rows only; no views, files,
/// processes or preferences.
final class FocusModeTests: XCTestCase {
    private func session(_ id: String, title: String, cwd: String = "/tmp/focus/App") -> LocalSession {
        LocalSession(id: id, cwd: cwd, project: nil, title: title, interactive: true, lastActivity: nil,
                     directory: "/tmp/focus/home/sessions/" + id)
    }

    private static func id(_ n: Int) -> String { String(format: "20261217-1000%02d-abc%03d", n, n) }

    func testKeepsOnlyLiveRunningAndUnread() {
        XCTAssertTrue(FocusMode.keeps(.live))
        XCTAssertTrue(FocusMode.keeps(.running))
        XCTAssertTrue(FocusMode.keeps(.unread))
        XCTAssertFalse(FocusMode.keeps(.stopping), "a process being stopped is not working")
        XCTAssertFalse(FocusMode.keeps(.ended))
        XCTAssertFalse(FocusMode.keeps(nil), "History only: no terminal here")
    }

    func testScheduledRowsKeepProjectWithoutTerminalsButNeverOverrideStopping() {
        func visible(_ scheduled: Set<Int>) -> [Int]? {
            FocusMode.rows(top: [Int](), rest: Array(1...9), topStatus: { _ in nil },
                           restStatus: { $0 == 2 ? .stopping : nil }, scheduled: scheduled.contains)?.rest
        }
        XCTAssertNil(visible([]))
        XCTAssertNil(visible([2]))
        XCTAssertEqual(visible([1, 2, 9]), [1, 9])
    }

    func testRowsKeepOrderAndEveryMatchBeyondOnePage() {
        let sessions = (0..<12).map { session(Self.id($0), title: "Task \($0)") }
        // Eight active sessions, scattered: more than one page of five.
        let active: Set<Int> = [0, 2, 3, 5, 6, 8, 10, 11]
        let cycle: [TerminalStatus] = [.live, .running, .unread]
        var statuses: [String: TerminalStatus] = [:]
        for (i, s) in sessions.enumerated() { statuses[s.id] = active.contains(i) ? cycle[i % 3] : .stopping }
        let lookup: (LocalSession) -> TerminalStatus? = { statuses[$0.id] }
        let kept = FocusMode.rows(top: [String](), rest: sessions, topStatus: { _ in nil }, restStatus: lookup)
        XCTAssertEqual(kept?.rest.map(\.id), active.sorted().map { Self.id($0) }, "all matches, in catalog order")
        XCTAssertEqual(kept?.top, [])
        // Stopping rows only, or saved History only: the project is not listed.
        XCTAssertNil(FocusMode.rows(top: [String](), rest: sessions, topStatus: { _ in nil }, restStatus: { _ in .stopping }))
        XCTAssertNil(FocusMode.rows(top: [String](), rest: sessions, topStatus: { _ in nil }, restStatus: { _ in nil }))
        XCTAssertNil(FocusMode.rows(top: [String](), rest: [LocalSession](), topStatus: { _ in nil }, restStatus: lookup),
                     "an empty or pinned-only project is not listed")
    }

    /// The filter on synthetic top rows (stand-ins for new-session rows) by the status supplied for each. The production
    /// status lookup and the placeholder-to-found-session transformation are not exercised here.
    func testTopRowsFilteredBySuppliedStatus() {
        let tabs: [(id: String, status: TerminalStatus)] = [("new-3", .running), ("new-2", .stopping), ("new-1", .unread)]
        let saved = [session(Self.id(1), title: "Saved")]
        let kept = FocusMode.rows(top: tabs, rest: saved, topStatus: { $0.status }, restStatus: { _ in nil })
        XCTAssertEqual(kept?.top.map { $0.id }, ["new-3", "new-1"])
        XCTAssertEqual(kept?.rest, [], "saved History without a terminal is left out")
        let onlyNew = FocusMode.rows(top: [tabs[0]], rest: [LocalSession](), topStatus: { $0.status }, restStatus: { _ in nil })
        XCTAssertEqual(onlyNew?.top.map { $0.id }, ["new-3"], "a new session alone keeps its project listed")
    }

    /// Focus Mode filters what the search already matched (project, title, ID or folder); it never widens it.
    func testSearchIntersectsFocus() {
        let a = session(Self.id(1), title: "Fix the cache", cwd: "/tmp/focus/Harbor")
        let b = session(Self.id(2), title: "Fix the build", cwd: "/tmp/focus/Orchard")
        let c = session(Self.id(3), title: "Write notes", cwd: "/tmp/focus/Harbor")
        let running: Set<String> = [a.id, c.id]
        let status: (LocalSession) -> TerminalStatus? = { running.contains($0.id) ? .running : nil }
        func shown(_ query: String) -> [String] {
            ProjectGroup.groups([a, b, c], matching: query).flatMap { group -> [String] in
                let rows = NewSessionRows.split(tabs: [], sessions: group.sessions, listed: [], query: query)
                return FocusMode.rows(top: rows.top, rest: rows.rest, topStatus: { _ in nil }, restStatus: status)?
                    .rest.map(\.id) ?? []
            }
        }
        XCTAssertEqual(shown(""), [a.id, c.id])
        XCTAssertEqual(shown("fix"), [a.id], "title match that is also running")
        XCTAssertEqual(shown("orchard"), [], "a folder match with nothing running lists nothing")
        XCTAssertEqual(shown(String(c.id.suffix(6))), [c.id], "session ID")
        XCTAssertEqual(shown("harbor"), [a.id, c.id], "folder")
    }

    func testFocusSectionsAreNotPaged() {
        XCTAssertEqual(SectionPaging.limit(page: 1, paged: true), 5)
        XCTAssertEqual(SectionPaging.limit(page: 2, paged: true), 10)
        XCTAssertEqual(SectionPaging.limit(page: 1, paged: false), .max)
        XCTAssertTrue(SectionPaging.showsControls(count: 6, paged: true))
        XCTAssertFalse(SectionPaging.showsControls(count: 5, paged: true))
        XCTAssertFalse(SectionPaging.showsControls(count: 12, paged: false), "no Show more in Focus Mode")
    }

    /// The preference key and shortcut constants only. Persistence is checked natively (relaunch with the saved value).
    func testPreferenceKeyAndShortcut() {
        XCTAssertEqual(FocusMode.preference, "FreehandWorkspace.FocusMode", "the app's own key, not config.json")
        XCTAssertEqual(FocusMode.shortcut.key, "f")
        XCTAssertEqual(FocusMode.shortcut.modifiers, [.command, .shift])
        XCTAssertEqual(FocusMode.shortcutHint, "⇧⌘F")
    }
}
