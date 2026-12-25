import Foundation

public struct ResumePlan: Equatable, Sendable {
    public let sessionID: String
    public let cwd: String
    public let executable: String
    public let freehandHome: String

    /// Values travel only as argv items; the script text never changes.
    public var osascriptArguments: [String] {
        ["-e", ResumeLauncher.appleScript, cwd, executable, freehandHome, sessionID]
    }

    /// Embedded terminal: the PTY child is `/usr/bin/env -C <cwd> <freehand> --resume <id>`, with no shell.
    /// `env -C` exits 125 without running Freehand if it cannot enter the folder.
    public static let embeddedLauncher = "/usr/bin/env"

    public var embeddedArguments: [String] { ["-C", cwd, executable, "--resume", sessionID] }

    /// Variables set by the terminal the app was started from. They would describe the wrong terminal.
    static let staleTerminalVariables: Set<String> = [
        "TERM_PROGRAM", "TERM_PROGRAM_VERSION", "TERM_SESSION_ID", "TERMINFO", "TERMCAP", "COLORTERM", "COLUMNS",
        "LINES", "LC_TERMINAL", "LC_TERMINAL_VERSION", "VTE_VERSION", "WT_SESSION", "TMUX", "TMUX_PANE", "STY",
        "INSIDE_EMACS", "OLDPWD"
    ]
    static let staleTerminalPrefixes = ["ITERM_", "KITTY_", "WEZTERM_", "ALACRITTY_", "GHOSTTY_", "KONSOLE_"]

    /// The app's environment (including credentials and path precedence) minus stale terminal
    /// variables, with `PWD`, `FREEHAND_HOME` and `TERM` set. Sorted `NAME=value` items.
    public func embeddedEnvironment(from base: [String: String]) -> [String] {
        Self.environment(from: base, cwd: cwd, freehandHome: freehandHome)
    }

    /// Shared by resumed and new sessions.
    static func environment(from base: [String: String], cwd: String, freehandHome: String) -> [String] {
        var environment = base.filter { key, _ in
            !key.isEmpty && !key.contains("=") && !Self.staleTerminalVariables.contains(key)
                && !Self.staleTerminalPrefixes.contains(where: { key.hasPrefix($0) })
        }
        // Finder may omit ~/.local/bin, where users install Freehand and companion tools.
        let bin = (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin")
        if bin.hasPrefix("/"), !bin.contains(":") {
            let path = environment["PATH"] ?? ""
            if !path.split(separator: ":").contains(Substring(bin)) {
                let basePath = path.isEmpty ? "/usr/bin:/bin:/usr/sbin:/sbin" : path
                environment["PATH"] = basePath + ":" + bin
            }
        }
        environment["PWD"] = cwd
        environment["FREEHAND_HOME"] = freehandHome
        environment["TERM"] = "xterm-256color"
        return environment.map { "\($0.key)=\($0.value)" }.sorted()
    }
}

public enum LockState: Equatable, Sendable { case noLockFile, free, held }

public enum ResumeLauncher {
    /// Constant script. Each argv item is shell-quoted with `quoted form of` before Terminal's
    /// interactive shell sees it, and Terminal opens a new window for `do script`.
    public static let appleScript = """
    on run argv
        set targetDirectory to item 1 of argv
        set freehandPath to item 2 of argv
        set freehandHome to item 3 of argv
        set sessionID to item 4 of argv
        set shellLine to "cd " & quoted form of targetDirectory & " && /usr/bin/env FREEHAND_HOME=" & quoted form of freehandHome & " " & quoted form of freehandPath & " --resume " & quoted form of sessionID
        tell application "Terminal"
            activate
            do script shellLine
        end tell
    end run
    """

    /// First executable `freehand` in absolute PATH entries, then common install folders.
    public static func locateExecutable(environment: [String: String], userHome: String) -> String? {
        var folders = (environment["PATH"] ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        folders += [(userHome as NSString).appendingPathComponent(".local/bin"), "/opt/homebrew/bin", "/usr/local/bin"]
        for folder in folders {
            let candidate = (folder as NSString).appendingPathComponent("freehand")
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate, isDirectory: &isDirectory), !isDirectory.boolValue,
               FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    /// Best effort: Freehand holds an exclusive `flock` on `.state/session.lock` during a turn.
    /// This opens the existing file read-only, tries a non-blocking shared lock and releases it at
    /// once. It never creates the file or folder, and cannot see an idle CLI window.
    public static func lockState(sessionDirectory: String) throws -> LockState {
        let fd: Int32
        do {
            fd = try SafeFS.openSessionFile(sessionDirectory, [".state", "session.lock"]).fd
        } catch WorkspaceError.missingFile(_) {
            return .noLockFile
        }
        defer { close(fd) }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return .free
        }
        let code = errno
        if code == EWOULDBLOCK { return .held }
        throw WorkspaceError.unreadable("session lock", SafeFS.describe(code))
    }

    /// Re-reads metadata and checks every value before anything is launched.
    public static func prepare(session: LocalSession, home: FreehandHome, executable: String?) throws -> ResumePlan {
        guard SessionID.isValid(session.id) else { throw WorkspaceError.invalidSessionID(session.id) }
        if TextSafety.containsControlCharacters(session.cwd) { throw WorkspaceError.controlCharacters("working directory") }
        if TextSafety.containsControlCharacters(home.path) { throw WorkspaceError.controlCharacters("FREEHAND_HOME path") }
        guard home.path.hasPrefix("/") else { throw WorkspaceError.homeNotAbsolute(home.path) }
        let directory = home.sessionDirectory(session.id)
        guard Array(session.directory.utf8) == Array(directory.utf8) else {
            throw WorkspaceError.staleSession("the session belongs to a different FREEHAND_HOME")
        }
        let current = try SessionDiscovery.load(home: home, id: session.id)
        guard Array(current.cwd.utf8) == Array(session.cwd.utf8) else {
            throw WorkspaceError.staleSession("its working directory is now \(TextSafety.singleLine(current.cwd))")
        }
        // `cd` resolves `..` logically (before symlinks) while the filesystem resolves it physically,
        // so the two can name different existing folders.
        if session.cwd.split(separator: "/").contains("..") { throw WorkspaceError.cwdParentComponent(session.cwd) }
        var isDirectory: ObjCBool = false
        guard session.cwd.hasPrefix("/"), FileManager.default.fileExists(atPath: session.cwd, isDirectory: &isDirectory),
              isDirectory.boolValue else { throw WorkspaceError.cwdUnavailable(session.cwd) }
        let executable = try checkExecutable(executable)
        if try lockState(sessionDirectory: directory) == .held { throw WorkspaceError.sessionBusy(session.id) }
        return ResumePlan(sessionID: session.id, cwd: session.cwd, executable: executable, freehandHome: home.path)
    }

    /// Absolute, no `=` (env would read it as an assignment), no control characters, an executable regular file.
    static func checkExecutable(_ executable: String?) throws -> String {
        guard let executable else { throw WorkspaceError.executableNotFound }
        guard executable.hasPrefix("/"), !executable.contains("="), !TextSafety.containsControlCharacters(executable) else {
            throw WorkspaceError.executableUnsafe(TextSafety.singleLine(executable))
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: executable, isDirectory: &isDirectory), !isDirectory.boolValue,
              FileManager.default.isExecutableFile(atPath: executable) else { throw WorkspaceError.executableNotFound }
        return executable
    }

    public static func prepareFromEnvironment(session: LocalSession, home: FreehandHome) throws -> ResumePlan {
        let executable = locateExecutable(environment: ProcessInfo.processInfo.environment, userHome: NSHomeDirectory())
        return try prepare(session: session, home: home, executable: executable)
    }

    /// Runs `/usr/bin/osascript` and waits; call off the main thread.
    public static func launch(_ plan: ResumePlan) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = plan.osascriptArguments
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { throw WorkspaceError.launchFailed(error.localizedDescription) }
        let output = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(decoding: output.prefix(2_000), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw WorkspaceError.launchFailed(message.isEmpty ? "osascript exited with \(process.terminationStatus)" : message)
        }
    }
}
