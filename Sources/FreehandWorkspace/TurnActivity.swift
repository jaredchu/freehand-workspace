import Darwin
import Foundation
import FreehandCore

/// One look at whether a tab's own Freehand child has its session lock open.
///
/// Freehand 0.1.5 runs each turn (`Agent.submit`) inside `open(<session>/.state/session.lock)` plus an exclusive `flock`,
/// and closes the file when the turn ends (finished or interrupted), before it prints its final summary. So the file being
/// open in the child means a turn is running. The lock itself is never taken or tested here.
enum TurnSample: Equatable, Sendable {
    /// The child has `<FREEHAND_HOME>/sessions/<id>/.state/session.lock` open.
    case held
    /// The child was listed completely and has no such file open.
    case released
    /// Could not tell (not our direct child, exited, too many descriptors, a failed call). Never a completion.
    case unknown
}

/// Turn state of one terminal tab, driven only by samples, visibility and the tab's lifetime. Pure, so tests can drive it.
///
/// A turn counts as finished after two `released` samples in a row following a `held` one, so a child that closes its files
/// while it exits is not reported as a completed turn (its exit ends the tab first). A finished turn is unread unless the
/// tab was shown (selected while the app is active) at either of those samples or acknowledged in between. `unknown`
/// leaves the lock phase unchanged. A banner can change independently. Turns shorter than the sample interval can be missed.
struct TurnActivity: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case idle
        case running
        /// One `released` sample after running. `seen`: the tab was shown at that sample or since.
        case settling(seen: Bool)
    }

    private(set) var phase = Phase.idle
    /// A turn finished while the tab was not shown, and the tab has not been shown since.
    private(set) var unread = false

    /// Independent of the lock phase and of whether a finished turn has been seen.
    private(set) var question: QuestionPrompt?

    /// Running, or not yet confirmed finished.
    var isRunning: Bool { phase != .idle }

    /// Applies one sample. `seen`: the tab was shown when the sample was taken or is shown now. Returns whether anything
    /// changed, so unchanged state is not republished.
    @discardableResult
    mutating func observe(_ sample: TurnSample, seen: Bool, question: QuestionPrompt? = nil) -> Bool {
        let before = self
        self.question = question
        switch (sample, phase) {
        case (.unknown, _), (.released, .idle):
            break
        case (.held, _):
            phase = .running
        case (.released, .running):
            phase = .settling(seen: seen)
        case (.released, .settling(let earlier)):
            phase = .idle
            if !earlier && !seen { unread = true }
        }
        return self != before
    }

    /// The tab is shown: clears the unread mark, and a turn that is settling counts as seen.
    @discardableResult
    mutating func acknowledge() -> Bool {
        let before = self
        unread = false
        if case .settling = phase { phase = .settling(seen: true) }
        return self != before
    }

    /// Stop or exit: no turn is running and nothing is unread. An exit is never a completion.
    @discardableResult
    mutating func end() -> Bool {
        let before = self
        self = TurnActivity()
        return self != before
    }
}

/// One badge per live session, shared by the sidebar, project headers and Activity.
enum TerminalStatus: Equatable, Sendable {
    /// Process open, no turn seen running.
    case live
    /// Freehand holds its session lock: a turn is running.
    case running
    case waiting, question
    /// A turn finished (or was interrupted) while the tab was not shown.
    case unread
    case stopping
    case ended

    var label: String {
        switch self {
        case .live: return "LIVE"
        case .running: return "RUNNING"
        case .waiting: return "WAITING"
        case .question: return "QUESTION"
        case .unread: return "UNREAD"
        case .stopping: return "STOPPING…"
        case .ended: return "ENDED"
        }
    }

    var spoken: String {
        switch self {
        case .live: return "Freehand open"
        case .running: return "turn running"
        case .waiting: return "waiting for your answer"
        case .question: return "question for you"
        case .unread: return "turn finished, unread"
        case .stopping: return "stopping"
        case .ended: return "ended"
        }
    }

    var help: String {
        switch self {
        case .live: return "LIVE: Freehand's process is open and no turn is seen running."
        case .running: return "RUNNING: Freehand is working on a turn (its session lock is open). Best effort: very short turns can be missed."
        case .waiting: return "WAITING: Freehand has paused for your answer. Press F2 in the live terminal to respond."
        case .question: return "QUESTION: Freehand asked a question and can continue working. Press F2 in the live terminal to respond."
        case .unread: return "Turn finished · unread. Cleared when this conversation's live terminal is shown. Finished also covers an interrupted turn."
        case .stopping: return "STOPPING…: Freehand is being stopped from the app."
        case .ended: return "ENDED: Freehand's process has ended."
        }
    }
}

/// Read-only Darwin check of the app's own direct child. Never enumerates other processes, never opens, reads or locks a
/// file, and keeps nothing: it returns only a `TurnSample`. Blocking: call it off the main thread.
enum TurnProbe {
    struct Request: Equatable, Sendable {
        let pid: Int32
        /// `<FREEHAND_HOME>/sessions` as given and resolved (see `sessionRoots`).
        let sessionRoots: [String]
    }

    /// More open descriptors than this are not listed; the sample is then `unknown`.
    static let maxDescriptors = 4096

    /// The sessions folder in lexical and physical form, or no roots when resolution fails. The kernel
    /// reports open files by their real path (for example `/private/var/…` for `/var/…`).
    static func sessionRoots(freehandHome: String) -> [String] {
        guard let home = FolderPath.normalized(freehandHome) else { return [] }
        let lexical = (home as NSString).appendingPathComponent("sessions")
        // If the home alias disappears, an open descriptor still points at its physical path. Without
        // the resolved root a negative check would falsely report that the turn finished.
        guard let physical = FolderPath.resolved(lexical) else { return [] }
        return physical == lexical ? [lexical] : [lexical, physical]
    }

    /// Exactly `<root>/<valid session ID>/.state/session.lock`, compared byte for byte.
    static func isSessionLock(_ path: String, roots: [String]) -> Bool {
        let bytes = Array(path.utf8)
        let slash = UInt8(ascii: "/")
        for root in roots where !root.isEmpty {
            var prefix = Array(root.utf8)
            if prefix.last != slash { prefix.append(slash) }
            guard bytes.count > prefix.count, bytes.starts(with: prefix) else { continue }
            let parts = bytes[prefix.count...].split(separator: slash, omittingEmptySubsequences: false)
            guard parts.count == 3, Array(parts[1]) == Array(".state".utf8),
                  Array(parts[2]) == Array("session.lock".utf8) else { continue }
            if SessionID.isValid(String(decoding: parts[0], as: UTF8.self)) { return true }
        }
        return false
    }

    /// The process exists and its parent is this app.
    static func isDirectChild(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
        return Int32(bitPattern: info.pbi_ppid) == getpid()
    }

    /// Lists the child's open descriptors and looks for a session lock among its files. The parent is checked before and
    /// after listing, so a listing that may belong to another process is `unknown`.
    static func sample(_ request: Request) -> TurnSample {
        let pid = request.pid
        guard pid > 0, !request.sessionRoots.isEmpty, isDirectChild(pid) else { return .unknown }
        let stride = MemoryLayout<proc_fdinfo>.stride
        let estimate = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard estimate > 0 else { return .unknown }
        let capacity = min(Int(estimate) / stride + 8, maxDescriptors)
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
        let filled = descriptors.withUnsafeMutableBytes { raw in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, raw.baseAddress, Int32(raw.count))
        }
        guard filled > 0 else { return .unknown }
        let count = Int(filled) / stride
        guard count < capacity else { return .unknown }  // possibly cut short

        var result = TurnSample.released
        let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        for descriptor in descriptors.prefix(count) where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            // An incomplete listing cannot prove release. A positive match still wins.
            guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else {
                result = .unknown
                continue
            }
            let matched = withUnsafeBytes(of: info.pvip.vip_path) { raw in
                isSessionLock(String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self), roots: request.sessionRoots)
            }
            if matched {
                result = .held
                break
            }
        }
        guard isDirectChild(pid) else { return .unknown }
        return result
    }
}
