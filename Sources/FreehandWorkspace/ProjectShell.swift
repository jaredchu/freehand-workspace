import AppKit
import FreehandCore

/// One shell belongs to the lifetime of a particular Freehand view, not its session ID
/// (which might be reused) or its directory (which might be shared by several tabs).
struct ProjectShell {
    let view: WorkspaceTerminalView
    let executable: String
    var state: EmbeddedTerminal.State = .running
    var visible = true
    var closeTabOnExit = false

    var live: Bool {
        if case .ended = state { return false }
        return true
    }

    enum LaunchError: LocalizedError {
        case changed, inaccessible, noShell
        var errorDescription: String? {
            switch self {
            case .changed: return "The original project folder is missing or has changed."
            case .inaccessible: return "The project folder is not accessible."
            case .noShell: return "Your login shell is not available."
            }
        }
    }

    /// Called off the main thread. Take the account's shell, not a command or a path
    /// printed by a conversation. A Finder-launched app may have no SHELL variable.
    static func loginShell() -> String? {
        var account = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 16384)
        return buffer.withUnsafeMutableBufferPointer { bytes in
            guard getpwuid_r(getuid(), &account, bytes.baseAddress!, bytes.count, &result) == 0,
                  result != nil, let shell = account.pw_shell else { return nil }
            return String(validatingUTF8: shell)
        }
    }

    static func check(cwd: String, expected: FolderIdentity?, shell: String?) throws -> String {
        guard let shell, shell.hasPrefix("/"), !shell.contains("="), !TextSafety.containsControlCharacters(shell),
              FileManager.default.isExecutableFile(atPath: shell), !FolderPath.isDirectory(shell) else {
            throw LaunchError.noShell
        }
        guard let expected, cwd.hasPrefix("/"), !TextSafety.containsControlCharacters(cwd),
              FolderIdentity(path: cwd) == expected else { throw LaunchError.changed }
        guard access(cwd, R_OK | X_OK) == 0 else { throw LaunchError.inaccessible }
        return shell
    }
}

extension EmbeddedTerminal {
    var shellKey: ObjectIdentifier { ObjectIdentifier(view) }

    var launchFolder: FolderIdentity? {
        switch launch {
        case .resume: return resumedFolder
        case .fresh(_, let plan): return plan.folder
        }
    }

    func shellEnvironment(from base: [String: String], executable: String) -> [String] {
        var base = base
        base["SHELL"] = executable
        switch launch {
        case .resume(_, let plan): return plan.embeddedEnvironment(from: base)
        case .fresh(_, let plan): return plan.embeddedEnvironment(from: base)
        }
    }
}

extension SessionStore {
    /// A refresh keeps the last catalog visible. Don't remove a focused shell during
    /// that read, but wait for a successful commit before starting a new process.
    var canLaunchShell: Bool { phase == .ready && !settingsBusy }

    /// Use the owning tab's project, never a different sidebar selection or search match.
    func permitsShell(_ entry: EmbeddedTerminal) -> Bool {
        guard configured, configWarning == nil else { return false }
        switch entry.launch {
        case .resume(let target, _):
            if isHidden(target.session) { return false }
        case .fresh:
            if let found = entry.discovered, hides(found) { return false }
        }
        let folder = projectInfo(entry.cwd)
        return !webProjects.hidden.contains { raw in
            let hidden = info(raw)
            return hidden.canonical == folder.canonical || hidden.lexical == folder.lexical ||
                (hidden.identity != nil && hidden.identity == entry.launchFolder)
        }
    }
}

/// An interactive job-control shell gives its foreground pipeline a separate process
/// group. Never target an arbitrary PID, our own group, or a job on another PTY.
enum ShellJob {
    static func foreground(shell: pid_t, descriptor: Int32) -> pid_t? {
        guard descriptor >= 0, shell > 1, TurnProbe.isDirectChild(shell), getsid(shell) == shell else { return nil }
        let group = tcgetpgrp(descriptor)
        guard group > 1, group != shell, group != getpgrp(), getsid(group) == shell,
              getpgid(group) == group else { return nil }
        return group
    }
}
