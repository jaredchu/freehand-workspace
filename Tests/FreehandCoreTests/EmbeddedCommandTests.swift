import XCTest
@testable import FreehandCore

final class EmbeddedCommandTests: XCTestCase {
    let bin = (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin")
    let plan = ResumePlan(sessionID: "20261216-140312-a1b2c3", cwd: "/work/Client's Project", executable: "/opt/bin dir/freehand",
                          freehandHome: "/srv/fh home")

    func testExactCommandWithoutShell() {
        XCTAssertEqual(ResumePlan.embeddedLauncher, "/usr/bin/env")
        XCTAssertEqual(plan.embeddedArguments,
                       ["-C", "/work/Client's Project", "/opt/bin dir/freehand", "--resume", "20261216-140312-a1b2c3"])
    }

    func testEnvironmentKeepsCLIValuesAndReplacesTerminalOnes() {
        let base = [
            "PATH": "/usr/bin:/bin", "HOME": "/Users/x", "SYNTHETIC_TOKEN": "keep-me", "FREEHAND_HOME": "/old",
            "PWD": "/old", "OLDPWD": "/older", "TERM": "dumb", "TERM_PROGRAM": "Apple_Terminal", "TERM_SESSION_ID": "1",
            "COLORTERM": "truecolor", "ITERM_SESSION_ID": "2", "KITTY_WINDOW_ID": "3", "COLUMNS": "80", "LINES": "24",
            "TMUX": "/tmp/t", "LC_TERMINAL": "iTerm2"
        ]
        XCTAssertEqual(plan.embeddedEnvironment(from: base), [
            "FREEHAND_HOME=/srv/fh home", "HOME=/Users/x", "PATH=/usr/bin:/bin:\(bin)", "PWD=/work/Client's Project",
            "SYNTHETIC_TOKEN=keep-me", "TERM=xterm-256color"
        ])
    }

    func testLocalBinAlreadyPresentKeepsItsPosition() {
        let path = "/custom tools:\(bin):/usr/bin"
        XCTAssertTrue(plan.embeddedEnvironment(from: ["PATH": path]).contains("PATH=\(path)"))
    }

    func testMissingOrEmptyPathDoesNotAddCurrentDirectory() {
        for base in [[:], ["PATH": ""]] {
            let environment = plan.embeddedEnvironment(from: base)
            XCTAssertTrue(environment.contains("PATH=/usr/bin:/bin:/usr/sbin:/sbin:\(bin)"))
        }
    }
}
