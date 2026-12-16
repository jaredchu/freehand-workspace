import AppKit
import FreehandCore
import SwiftTerm
import SwiftUI

/// Coalesces SwiftTerm's per-chunk output notifications into at most one main-thread hop per arming. The controller
/// arms it only while the tab is alive, not shown and not yet marked, so a busy shown terminal costs one lock per
/// chunk and no main-thread work. No output data is seen or kept.
///
/// Each notification carries the visibility generation it fired in. The controller starts a new generation whenever
/// the tab is shown or its lifetime ends, so a notification still queued from before then is discarded, even if the
/// tab has been hidden (and re-armed) again meanwhile. Re-arming alone, as unrelated tab updates do, keeps the generation.
final class OutputActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    private var current: UInt64 = 0

    func setArmed(_ value: Bool) {
        lock.lock()
        armed = value
        lock.unlock()
    }

    var isArmed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return armed
    }

    /// The visibility generation that pending notifications must match.
    var generation: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    /// Disarms and starts a new generation: every notification fired before this call is stale.
    func invalidate() {
        lock.lock()
        current &+= 1
        armed = false
        lock.unlock()
    }

    func isCurrent(_ generation: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return current == generation
    }

    /// The current generation, once per arming (nil otherwise); callable from any thread.
    func fire() -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        guard armed else { return nil }
        armed = false
        return current
    }
}

/// SwiftTerm's PTY view with exit and output callbacks. Keyboard, mouse, selection, copy/paste and resize are SwiftTerm's.
final class FreehandTerminalView: LocalProcessTerminalView {
    var onExit: ((Int32?) -> Void)?
    var onLaunchFailure: ((LocalProcessError) -> Void)?
    /// Main thread, at most once per arming of `activity`, with the generation the notification fired in.
    var onBackgroundOutput: ((UInt64) -> Void)?
    let activity = OutputActivity()

    /// Emil Löfquist's Kitty Adwaita Dark palette (MIT, see docs/kitty-adwaita-LICENSE.txt).
    /// https://github.com/ewal/kitty-adwaita/blob/main/adwaita_dark.conf
    func applyAdwaitaDark() {
        func rgb(_ hex: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                    blue: CGFloat(hex & 255) / 255, alpha: 1)
        }

        nativeBackgroundColor = rgb(0x1d1d20)
        nativeForegroundColor = rgb(0xdeddda)
        caretColor = nativeForegroundColor
        caretTextColor = nativeBackgroundColor
        selectedTextBackgroundColor = rgb(0x303030)
        selectedTextForegroundColor = rgb(0xc0bfbc)
        linkColor = rgb(0x1a5fb4)
        installColors([
            "#1d1d20", "#ed333b", "#57e389", "#ff7800", "#62a0ea", "#9141ac", "#5bc8af", "#deddda",
            "#9a9996", "#f66151", "#8ff0a4", "#ffa348", "#99c1f1", "#dc8add", "#93ddc2", "#f6f5f4"
        ].compactMap(SwiftTerm.Color.parse))
        // Lift low-contrast text (including explicit CLI colors) without changing the installed palette.
        minimumContrastRatio = 4.5
    }

    override func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        super.processTerminated(source, exitCode: exitCode)
        onExit?(exitCode)
    }

    override func processFailedToStart(_ source: LocalProcess, error: LocalProcessError) {
        super.processFailedToStart(source, error: error)
        onLaunchFailure?(error)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    /// Registers SwiftTerm's output notification (no data is passed). The view is captured weakly, so a late
    /// notification after the tab is closed does nothing.
    func watchOutput() {
        let activity = activity
        setProcessOutputHandler { [weak self] in
            guard let generation = activity.fire() else { return }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.onBackgroundOutput?(generation) }
            }
        }
    }

    func stopWatchingOutput() {
        activity.invalidate()
        onBackgroundOutput = nil
        setProcessOutputHandler(nil)
    }
}

/// One embedded Freehand child. The view (and with it the PTY, its output and any typed draft) is owned by the
/// controller, not by SwiftUI, so switching tabs never stops or relaunches it.
struct EmbeddedTerminal: Identifiable {
    enum State: Equatable {
        case running
        case stopping
        case ended(String)
    }

    enum Launch: Equatable {
        /// `freehand --resume <id>`; the tab ID is the full session ID.
        case resume(ResumeController.Target, ResumePlan)
        /// Bare `freehand` in a folder; the tab ID is a local `new-N`, never a session ID and never passed to the CLI.
        case fresh(ResumeController.NewTarget, NewSessionPlan)
    }

    /// Full session ID for a resume, or a local `new-N` for a new session. Never changes.
    let id: String
    let launch: Launch
    let view: FreehandTerminalView
    fileprivate(set) var state: State
    /// Output arrived while this tab was not shown; cleared when it is shown. It does not mean a turn is running.
    fileprivate(set) var unseenOutput = false

    var isAlive: Bool { ended == nil }
    var ended: String? {
        if case .ended(let message) = state { return message }
        return nil
    }

    var isNew: Bool {
        if case .fresh = launch { return true }
        return false
    }

    /// The official session ID, only for a resumed session.
    var sessionID: String? {
        if case .resume(_, let plan) = launch { return plan.sessionID }
        return nil
    }

    var cwd: String {
        switch launch {
        case .resume(_, let plan): return plan.cwd
        case .fresh(_, let plan): return plan.cwd
        }
    }

    var freehandHome: String {
        switch launch {
        case .resume(_, let plan): return plan.freehandHome
        case .fresh(_, let plan): return plan.freehandHome
        }
    }

    var projectName: String {
        switch launch {
        case .resume(let target, _): return target.session.projectName
        case .fresh(let target, _): return target.name
        }
    }

    var title: String {
        switch launch {
        case .resume(let target, _): return target.session.displayTitle
        case .fresh: return "New session"
        }
    }

    /// One line for dialogs: the session ID, or the folder of a new session.
    var summary: String {
        sessionID.map { "session \($0)" } ?? "a new session in \(TextSafety.singleLine(cwd))"
    }

    /// A new-session tab (live or ended) launched in the folder `info` names, by the launch path or the device and
    /// inode captured at launch (`NewSessionPlan.reserves`). The same rule decides reservations, so the sidebar lists a
    /// new session under exactly the projects whose actions the controller treats as reserved by it.
    func isNewSession(in info: FolderInfo) -> Bool {
        if case .fresh(_, let plan) = launch { return plan.reserves(info) }
        return false
    }
}

extension EmbeddedTerminal.State {
    /// LIVE means Freehand's process is open, not that it is working on a turn.
    var label: String {
        switch self {
        case .running: return "LIVE"
        case .stopping: return "STOPPING…"
        case .ended: return "ENDED"
        }
    }

    var spoken: String {
        switch self {
        case .running: return "Freehand open"
        case .stopping: return "stopping"
        case .ended: return "ended"
        }
    }

    var color: SwiftUI.Color {
        switch self {
        case .running: return .green
        case .stopping: return .orange
        case .ended: return .secondary
        }
    }
}

private struct ResumeRefusal: LocalizedError {
    let errorDescription: String?
}

/// The app's launch flow and its embedded terminals. Preparation, confirmation and the Terminal.app hand-off
/// are serialized: one at a time, app-wide, for resumes and new sessions alike. Embedded children are not: each
/// session ID can have one tab, and several can run at once. Owned by the app, not by a view, so navigation cannot
/// drop or duplicate a child.
@MainActor
final class ResumeController: ObservableObject {
    enum Destination: Equatable { case embedded, terminalApp }

    struct Target: Equatable {
        let session: LocalSession
        let home: FreehandHome
        let destination: Destination
    }

    /// A new session requested for a project folder (always embedded).
    struct NewTarget: Equatable {
        let folder: String
        let name: String
        let home: FreehandHome
    }

    /// The single request in progress. Running terminals live in `terminals`, not here.
    enum Phase: Equatable {
        case idle
        case checking(Target)
        case confirming(Target, ResumePlan)
        /// Re-checking after confirmation, off the main thread. Cancellable: nothing external has happened yet.
        case launching(Target, ResumePlan)
        /// Committed hand-off to Terminal.app (osascript is running). Not cancellable; quitting waits for it.
        case openingTerminal(Target, ResumePlan)
        case checkingNew(NewTarget)
        case confirmingNew(NewTarget, NewSessionPlan)
        case launchingNew(NewTarget, NewSessionPlan)
    }

    static let shared = ResumeController()
    static let externalRefusal = """
        Resume in Terminal is unavailable while Freehand runs in this window. \
        Exit or stop every embedded Freehand first, then try again.
        """

    static func reservedRefusal(_ folder: String) -> String {
        """
        A new Freehand session is open in \(TextSafety.singleLine(folder)). Until it exits, this app does not resume \
        another session or start another new one in that folder: Freehand has not told the app which session the new one \
        is, and it could be the one you chose. Use its New session tab, exit Freehand there (Ctrl+D) or stop it, then try again.
        """
    }

    @Published private(set) var phase = Phase.idle { didSet { updateWindowGuard() } }
    /// Tabs in opening order: live, stopping and ended children. An ended tab stays until it is closed.
    @Published private(set) var terminals: [EmbeddedTerminal] = [] {
        didSet {
            updateWindowGuard()
            updateActivity()
        }
    }
    /// The tab shown in the detail pane, or nil for the history of the sidebar selection. Showing a tab clears its
    /// new-output mark and starts a new visibility generation for it, so output notifications still queued from
    /// before it was shown are discarded.
    @Published private(set) var selectedID: String? {
        didSet {
            if let id = selectedID, let index = terminals.firstIndex(where: { $0.id == id }) {
                if id != oldValue { terminals[index].view.activity.invalidate() }
                if terminals[index].unseenOutput { terminals[index].unseenOutput = false }
            }
            updateActivity()
        }
    }
    /// The one child a pending Stop… confirmation is for. Pinned by tab ID, never "the selected one".
    @Published private(set) var stopConfirmation: String?
    /// A quit is waiting for children to be reaped or for the Terminal hand-off to return.
    @Published private(set) var quitPending = false
    /// Counts new-session tabs that ended, so the session list can be refreshed to show what Freehand created.
    @Published private(set) var newSessionsEnded = 0
    /// Why the last resume or new session was refused or failed. Shown inline (not as an alert) until dismissed.
    @Published var error: String?
    /// The workspace window; it is made non-closable while a child is launching or alive.
    weak var window: NSWindow? { didSet { updateWindowGuard() } }

    // Replaceable for tests.
    var prepare: @Sendable (LocalSession, FreehandHome) throws -> ResumePlan = { @Sendable session, home in
        try ResumeLauncher.prepareFromEnvironment(session: session, home: home)
    }
    var prepareNew: @Sendable (String, FreehandHome) throws -> NewSessionPlan = { @Sendable folder, home in
        try NewSessionLauncher.prepareFromEnvironment(folder: folder, home: home)
    }
    /// Resolves a requested folder (`realpath`, `stat`). Always called off the main actor, since a stalled volume
    /// could otherwise block terminal input, Stop and Quit.
    var captureFolder: @Sendable (String) -> FolderInfo = { @Sendable path in FolderInfo.capture(path) }
    var openTerminalApp: @Sendable (ResumePlan) throws -> Void = { @Sendable plan in try ResumeLauncher.launch(plan) }
    var environment: () -> [String: String] = { ProcessInfo.processInfo.environment }
    var replyToQuit: (Bool) -> Void = { NSApp?.reply(toApplicationShouldTerminate: $0) }
    /// SIGKILL follows SIGTERM if the child is still alive after this delay.
    var killDelay: TimeInterval = 5

    private var token = 0
    private var newCount = 0
    /// The latest main-actor step of the flow; tests await it instead of polling.
    private(set) var work: Task<Void, Never>?
    /// Project-list saves (Hide Project, Add Project Folder). While one runs or its failure is unacknowledged, Quit is
    /// refused and the window is not closable. One per controller, never shared between controllers.
    let settingsSaves: SettingsSaveGuard

    init() {
        settingsSaves = SettingsSaveGuard()
        settingsSaves.onChange = { [weak self] in self?.updateWindowGuard() }
        settingsSaves.isQuitting = { [weak self] in self?.quitPending ?? false }
    }

    /// A request is being checked, confirmed or handed off. Launch actions and Refresh wait for it.
    var isBusy: Bool { phase != .idle }

    /// Sidebar and tab switching are held during a request, a stop confirmation and a pending quit,
    /// so a dialog or a launch always applies to what it was shown for.
    var canSwitch: Bool { phase == .idle && stopConfirmation == nil && !quitPending }

    /// Any embedded child that has not been reaped yet.
    var hasChild: Bool { terminals.contains { $0.isAlive } }

    func entry(_ id: String) -> EmbeddedTerminal? { terminals.first { $0.id == id } }

    var selected: EmbeddedTerminal? { selectedID.flatMap(entry) }

    /// The selected tab's view.
    var terminal: FreehandTerminalView? { selected?.view }

    /// What the detail column shows instead of the history.
    var shownTerminal: EmbeddedTerminal? { selected }

    var confirmation: (target: Target, plan: ResumePlan)? {
        if case .confirming(let target, let plan) = phase { return (target, plan) }
        return nil
    }

    var newConfirmation: (target: NewTarget, plan: NewSessionPlan)? {
        if case .confirmingNew(let target, let plan) = phase { return (target, plan) }
        return nil
    }

    /// The live new-session tab launched in the folder `info` names (`NewSessionPlan.reserves`: the launch path, its
    /// canonical path, or the device and inode captured at launch). While it lives, no other new session or embedded
    /// resume starts there, because the new session's ID is unknown and could be any session recorded there.
    /// Pure: `info` is captured off the main actor (or comes from the sidebar's Refresh snapshot).
    func reservation(matching info: FolderInfo) -> EmbeddedTerminal? {
        terminals.first { $0.isAlive && $0.isNewSession(in: info) }
    }

    /// Captures a folder off the main actor.
    private func capture(_ path: String) async -> FolderInfo {
        let captureFolder = captureFolder
        return await Task.detached(priority: .userInitiated) { captureFolder(path) }.value
    }

    /// Shows a tab (nil: the history). Refused while switching is held or for an unknown tab.
    /// Explicitly choosing the tab already shown gives its attached terminal keyboard focus again, since the
    /// container does not re-attach (or refocus) an unchanged view.
    @discardableResult
    func select(_ id: String?) -> Bool {
        guard canSwitch, id.map({ entry($0) != nil }) ?? true else { return false }
        let reselected = id != nil && id == selectedID
        selectedID = id
        if reselected, let view = terminal, let window = view.window { window.makeFirstResponder(view) }
        return true
    }

    /// Explicit Resume Here / Resume in Terminal: the same checks as `request` followed by `confirm`, without waiting in
    /// between. The preflight runs first; only if it succeeds and the request is still current does the final re-check
    /// start, and only that re-check's result launches. Any failure, refusal or quit stops the request.
    func launch(_ session: LocalSession, home: FreehandHome, destination: Destination) {
        request(session, home: home, destination: destination, direct: true)
    }

    /// Explicit New Session: the same checks as `requestNew` followed by `confirm`, without waiting in between.
    func launchNew(folder: String, name: String, home: FreehandHome) {
        requestNew(folder: folder, name: name, home: home, direct: true)
    }

    /// Publishes a checked plan. For a direct action it goes straight on to the final re-check; it is never left
    /// waiting for a confirmation nobody will see.
    private func checked(_ next: Phase, direct: Bool) {
        phase = next
        guard direct else { return }
        confirm()
        switch phase {
        case .confirming, .confirmingNew: phase = .idle
        default: break
        }
    }

    /// Step 1: check the session off the main thread, then wait for `confirm` (or, with `direct`, continue at once).
    /// Never launches by itself. A session that already has a tab (running or ended, whatever its metadata now says)
    /// is only shown.
    func request(_ session: LocalSession, home: FreehandHome, destination: Destination, direct: Bool = false) {
        guard phase == .idle, canSwitch else { return }
        if destination == .embedded, entry(session.id) != nil {
            selectedID = session.id
            return
        }
        if destination == .terminalApp, hasChild {
            error = Self.externalRefusal
            return
        }
        // By path alone first (no file system access); aliases are caught below once the folder has been captured.
        if destination == .embedded, let reserved = reservation(matching: .unresolved(session.cwd)) {
            error = Self.reservedRefusal(reserved.cwd)
            return
        }
        let target = Target(session: session, home: home, destination: destination)
        phase = .checking(target)
        token += 1
        let (current, prepare) = (token, prepare)
        work = Task {
            if destination == .embedded {
                // Refused before any session check when the captured folder is reserved.
                let folder = await capture(session.cwd)
                guard current == token, phase == .checking(target) else { return }
                if let reserved = reservation(matching: folder) {
                    return fail(ResumeRefusal(errorDescription: Self.reservedRefusal(reserved.cwd)))
                }
            }
            let result = await Task.detached(priority: .userInitiated) { try prepare(session, home) }.result
            guard current == token, phase == .checking(target) else { return }
            switch result {
            case .success(let plan): checked(.confirming(target, plan), direct: direct)
            case .failure(let failure): fail(failure)
            }
        }
    }

    /// Step 1 for a new session: check the folder, `FREEHAND_HOME` and executable off the main thread, then wait for
    /// `confirm` (or, with `direct`, continue at once). A folder that already has a live new session only shows that
    /// tab: at once when the path matches its launch path, otherwise once the folder has been captured off the main
    /// thread, before any check.
    func requestNew(folder: String, name: String, home: FreehandHome, direct: Bool = false) {
        guard phase == .idle, canSwitch else { return }
        if let reserved = reservation(matching: .unresolved(folder)) {
            selectedID = reserved.id
            return
        }
        let target = NewTarget(folder: folder, name: name, home: home)
        phase = .checkingNew(target)
        token += 1
        let (current, prepareNew) = (token, prepareNew)
        work = Task {
            let info = await capture(folder)
            guard current == token, phase == .checkingNew(target) else { return }
            if let reserved = reservation(matching: info) {
                phase = .idle
                selectedID = reserved.id
                return
            }
            let result = await Task.detached(priority: .userInitiated) { try prepareNew(folder, home) }.result
            guard current == token, phase == .checkingNew(target) else { return }
            switch result {
            case .success(let plan): checked(.confirmingNew(target, plan), direct: direct)
            case .failure(let failure): fail(failure)
            }
        }
    }

    func cancelConfirmation() {
        switch phase {
        case .confirming, .confirmingNew: phase = .idle
        default: break
        }
    }

    /// Step 2: after the checked request is confirmed (directly by `launch`/`launchNew`), check everything again
    /// (including the lock for a resume) off the main thread. The re-check has no side effects and is cancellable; only back on the main actor, if it is still
    /// current and unchanged, does the controller commit.
    func confirm() {
        guard !quitPending else { return }
        switch phase {
        case .confirming(let target, let plan): confirmResume(target, plan)
        case .confirmingNew(let target, let plan): confirmNew(target, plan)
        default: return
        }
    }

    private func confirmResume(_ target: Target, _ plan: ResumePlan) {
        phase = .launching(target, plan)
        token += 1
        let (current, prepare, captureFolder) = (token, prepare, captureFolder)
        work = Task {
            let result = await Task.detached(priority: .userInitiated) { () throws -> (ResumePlan, FolderInfo) in
                let fresh = try prepare(target.session, target.home)
                guard fresh == plan else { throw WorkspaceError.staleSession("resume details changed after confirmation") }
                return (fresh, captureFolder(fresh.cwd))
            }.result
            guard current == token, phase == .launching(target, plan), !quitPending else { return }
            switch result {
            case .failure(let failure): fail(failure)
            case .success(let (fresh, folder)):
                if target.destination == .embedded {
                    phase = .idle
                    if let reserved = reservation(matching: folder) {
                        error = Self.reservedRefusal(reserved.cwd)
                        return
                    }
                    start(target, fresh, folder: folder)
                } else if hasChild {
                    fail(ResumeRefusal(errorDescription: Self.externalRefusal))
                } else {
                    await openTerminal(target, fresh)
                }
            }
        }
    }

    private func confirmNew(_ target: NewTarget, _ plan: NewSessionPlan) {
        phase = .launchingNew(target, plan)
        token += 1
        let (current, prepareNew) = (token, prepareNew)
        work = Task {
            let result = await Task.detached(priority: .userInitiated) { () throws -> NewSessionPlan in
                let fresh = try prepareNew(target.folder, target.home)
                guard fresh == plan else {
                    throw WorkspaceError.staleSession("the folder, FREEHAND_HOME or freehand executable changed after confirmation")
                }
                return fresh
            }.result
            guard current == token, phase == .launchingNew(target, plan), !quitPending else { return }
            switch result {
            case .failure(let failure): fail(failure)
            case .success(let fresh):
                phase = .idle
                startNew(target, fresh)
            }
        }
    }

    /// Committed external hand-off. Runs osascript off the main thread and always finishes, so a quit that
    /// arrived meanwhile is answered only after it has returned or failed. A failure cancels that quit, so
    /// the workspace stays open and shows the error instead of exiting without reporting it.
    /// No embedded child is alive during the hand-off (it is refused otherwise), so the quit waits for nothing else.
    private func openTerminal(_ target: Target, _ plan: ResumePlan) async {
        phase = .openingTerminal(target, plan)
        let openTerminalApp = openTerminalApp
        let result = await Task.detached(priority: .userInitiated) { try openTerminalApp(plan) }.result
        phase = .idle
        let succeeded: Bool
        if case .success = result { succeeded = true } else { succeeded = false }
        if quitPending {
            quitPending = false
            replyToQuit(succeeded)
        }
        if case .failure(let failure) = result { error = describe(failure) }
    }

    /// Spawns a resume PTY child in a new tab and shows it. Only when no flow or quit is pending, at most one tab
    /// per session ID (a duplicate just shows the existing tab), and never in a folder reserved by a live new
    /// session. `folder` is `plan.cwd` captured off the main actor; a capture of another path starts nothing.
    /// Internal so tests can run plans that the preflight would refuse.
    func start(_ target: Target, _ plan: ResumePlan, folder: FolderInfo) {
        guard phase == .idle, !quitPending else { return }
        if entry(plan.sessionID) != nil {
            selectedID = plan.sessionID
            return
        }
        guard folder.path == plan.cwd, reservation(matching: folder) == nil else { return }
        spawn(id: plan.sessionID, launch: .resume(target, plan), arguments: plan.embeddedArguments,
              environment: plan.embeddedEnvironment(from: environment()))
    }

    /// Spawns a bare `freehand` in the plan's folder under a fresh local tab ID. A folder that already has a live
    /// new session only shows it. The plan's own path and identity are compared, without touching the file system.
    /// Internal so tests can run plans directly.
    func startNew(_ target: NewTarget, _ plan: NewSessionPlan) {
        guard phase == .idle, !quitPending else { return }
        if let reserved = reservation(matching: plan.folderInfo) {
            selectedID = reserved.id
            return
        }
        newCount += 1
        spawn(id: "new-\(newCount)", launch: .fresh(target, plan), arguments: plan.embeddedArguments,
              environment: plan.embeddedEnvironment(from: environment()))
    }

    private func spawn(id: String, launch: EmbeddedTerminal.Launch, arguments: [String], environment: [String]) {
        let view = FreehandTerminalView(frame: CGRect(x: 0, y: 0, width: 800, height: 480))
        // Freehand queries the background when choosing its own palette at startup.
        view.applyAdwaitaDark()
        view.onExit = { [weak self, weak view] code in
            guard let self, let view else { return }
            self.childEnded(view, code: code, failure: nil)
        }
        view.onLaunchFailure = { [weak self, weak view] failure in
            guard let self, let view else { return }
            self.childEnded(view, code: nil, failure: "The terminal could not start Freehand (\(failure)).")
        }
        view.onBackgroundOutput = { [weak self, weak view] generation in
            guard let self, let view else { return }
            self.noteOutput(view, generation: generation)
        }
        view.watchOutput()
        terminals.append(EmbeddedTerminal(id: id, launch: launch, view: view, state: .running))
        selectedID = id
        view.startProcess(executable: ResumePlan.embeddedLauncher, args: arguments, environment: environment)
    }

    /// Marks a live tab that is not shown as having new output. Found by view identity, so a late notification for
    /// a closed or ended tab, or one that is shown now, changes nothing. A notification from an earlier visibility
    /// generation (the tab was shown after that output arrived, even if hidden again since) is discarded too.
    func noteOutput(_ view: FreehandTerminalView, generation: UInt64) {
        guard view.activity.isCurrent(generation),
              let index = terminals.firstIndex(where: { $0.view === view }), terminals[index].isAlive,
              terminals[index].id != selectedID, !terminals[index].unseenOutput else { return }
        terminals[index].unseenOutput = true
    }

    private func updateActivity() {
        for entry in terminals {
            entry.view.activity.setArmed(entry.isAlive && entry.id != selectedID && !entry.unseenOutput)
        }
    }

    /// Callbacks find their tab by view identity, so a late callback for a closed tab changes nothing,
    /// and an exit never changes the selection or focus.
    private func childEnded(_ view: FreehandTerminalView, code: Int32?, failure: String?) {
        guard let index = terminals.firstIndex(where: { $0.view === view }), terminals[index].isAlive else { return }
        let message = failure ?? exitMessage(code, stopped: terminals[index].state == .stopping)
        terminals[index].view.activity.invalidate()  // lifetime change: pending output notifications are stale
        terminals[index].state = .ended(message)
        if stopConfirmation == terminals[index].id { stopConfirmation = nil }
        if terminals[index].isNew { newSessionsEnded += 1 }
        answerQuitIfDrained()
    }

    private func answerQuitIfDrained() {
        guard quitPending, !hasChild else { return }
        if case .openingTerminal = phase { return }
        quitPending = false
        replyToQuit(true)
    }

    private func exitMessage(_ code: Int32?, stopped: Bool) -> String {
        if stopped { return "Stopped from the app." }
        switch code {
        case 0: return "Freehand exited."
        case nil: return "Freehand ended because of a signal."
        case 125: return "Exit code 125: /usr/bin/env could not enter the working folder (or Freehand itself returned 125)."
        case 126, 127: return "Exit code \(code!): the freehand executable could not be run."
        case let code?: return "Freehand exited with code \(code)."
        }
    }

    /// Asks to stop this one child. Not while a request or quit is pending.
    func requestStop(_ id: String) {
        guard canSwitch, entry(id)?.state == .running else { return }
        stopConfirmation = id
    }

    func cancelStop() { stopConfirmation = nil }

    /// The confirmation's own ID, never the current selection.
    func confirmStop(_ id: String) {
        guard stopConfirmation == id else { return }
        stopConfirmation = nil
        stop(id)
    }

    /// Sends SIGTERM to this child (interrupting any turn), then SIGKILL after `killDelay` if that same,
    /// still unreaped child is alive. The library reaps the child.
    func stop(_ id: String) {
        guard let index = terminals.firstIndex(where: { $0.id == id }), terminals[index].state == .running else { return }
        if stopConfirmation == id { stopConfirmation = nil }
        terminals[index].state = .stopping
        let view = terminals[index].view
        let pid = view.process.shellPid
        view.terminate()
        let delay = killDelay
        Task { [weak self, weak view] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, let view, pid > 0,
                  self.terminals.first(where: { $0.view === view })?.state == .stopping,
                  view.process.running, view.process.shellPid == pid else { return }
            kill(pid, SIGKILL)
        }
    }

    /// Closes an ended tab (Back to History). Live tabs cannot be closed.
    func close(_ id: String) {
        guard let index = terminals.firstIndex(where: { $0.id == id }), !terminals[index].isAlive else { return }
        terminals[index].view.stopWatchingOutput()
        terminals.remove(at: index)
        if selectedID == id { selectedID = nil }
    }

    /// ⌘Q and closing the last window. A pending check, confirmation or re-check is always dropped first, so
    /// nothing launches during or after the quit dialog. Live children (resumed and new) are stopped only after one
    /// confirmation listing all of them, and quitting waits until every one has been reaped. A committed Terminal
    /// hand-off (never concurrent with embedded children) is waited for as well.
    ///
    /// A project-list save in progress, or its failure not yet acknowledged, refuses the quit after a pending check,
    /// confirmation or re-check has been dropped (so it still launches nothing), but before a committed Terminal hand-off
    /// is waited for or any child confirmation is shown; the reason is shown inline in the sidebar.
    func prepareToQuit(confirm: ([EmbeddedTerminal]) -> Bool) -> NSApplication.TerminateReply {
        if quitPending { return .terminateCancel }
        switch phase {
        case .checking, .confirming, .launching, .checkingNew, .confirmingNew, .launchingNew:
            token += 1
            phase = .idle
        case .openingTerminal, .idle:
            break
        }
        if settingsSaves.refuseQuit() { return .terminateCancel }
        if case .openingTerminal = phase {
            quitPending = true  // answered when osascript has returned
            return .terminateLater
        }
        let running = terminals.filter { $0.state == .running }
        if !running.isEmpty, !confirm(running) { return .terminateCancel }
        guard hasChild else { return .terminateNow }  // they may have exited while the alert was open
        quitPending = true
        stopConfirmation = nil
        for entry in terminals where entry.state == .running { stop(entry.id) }
        return .terminateLater  // answered when the last child is reaped
    }

    private func fail(_ failure: Error) {
        phase = .idle
        error = describe(failure)
    }

    private func updateWindowGuard() {
        guard let window else { return }
        var guarded = hasChild || settingsSaves.isHolding
        switch phase {
        case .launching(let target, _) where target.destination == .embedded: guarded = true
        case .launchingNew, .openingTerminal: guarded = true
        default: break
        }
        if guarded { window.styleMask.remove(.closable) } else { window.styleMask.insert(.closable) }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Nil in the app (the shared controller); tests set their own so the real termination path never touches it.
    var controller: ResumeController?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        (controller ?? ResumeController.shared).prepareToQuit { entries in
            let alert = NSAlert()
            alert.messageText = entries.count == 1 ? "Freehand is still running" : "Freehand is running in \(entries.count) tabs"
            alert.informativeText = """
            Quitting stops Freehand in \(entries.map(\.summary).joined(separator: ", ")) \
            and can interrupt a turn in progress. The app quits after every one has ended.
            To exit cleanly, choose Keep Running and press Ctrl+D in each terminal.
            """
            alert.addButton(withTitle: "Keep Running")
            alert.addButton(withTitle: "Stop and Quit").hasDestructiveAction = true
            return alert.runModal() == .alertSecondButtonReturn
        }
    }
}

/// Reports the hosting window so the controller can block closing it while a child is alive.
struct WindowReader: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void

    final class Probe: NSView {
        var onWindow: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindow?(window)
        }
    }

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.onWindow = onWindow
        return probe
    }

    func updateNSView(_ probe: Probe, context: Context) {}
}

/// Holds the selected tab's terminal view. Switching moves the existing view in (the process is untouched)
/// and gives it keyboard focus; unrelated SwiftUI updates do not move focus.
final class TerminalContainer: NSView {
    private(set) weak var shown: FreehandTerminalView?

    func show(_ view: FreehandTerminalView) {
        guard shown !== view || view.superview !== self else { return }
        detach()
        view.frame = bounds
        view.autoresizingMask = [.width, .height]
        addSubview(view)
        shown = view
        window?.makeFirstResponder(view)
    }

    func detach() {
        if let shown, shown.superview === self { shown.removeFromSuperview() }
        shown = nil
    }
}

/// Hosts the controller's existing terminal views; SwiftUI never creates or destroys a process.
private struct TerminalHost: NSViewRepresentable {
    let view: FreehandTerminalView
    func makeNSView(context: Context) -> TerminalContainer { TerminalContainer() }
    func updateNSView(_ container: TerminalContainer, context: Context) { container.show(view) }
    static func dismantleNSView(_ container: TerminalContainer, coordinator: ()) { container.detach() }
}

/// Small dot for "output arrived while this tab was not shown".
struct NewOutputBadge: View {
    var body: some View {
        Circle().fill(Color.accentColor).frame(width: 6, height: 6)
            .help("New output since this terminal was last shown. It does not mean Freehand is working on a turn.")
            .accessibilityLabel("new output")
    }
}

/// Compact tab strip shown above the detail pane while any embedded terminal exists.
struct TerminalTabs: View {
    @ObservedObject var controller: ResumeController
    let onSelect: (EmbeddedTerminal?) -> Void

    var body: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    tab(selected: controller.selectedID == nil, closable: false) {
                        Label("History", systemImage: "clock.arrow.circlepath")
                    } select: { onSelect(nil) }
                    .id("history")
                    .help("Show the history of the session selected in the sidebar")
                    ForEach(controller.terminals) { entry in
                        tab(selected: controller.selectedID == entry.id, closable: !entry.isAlive) {
                            HStack(spacing: 5) {
                                Circle().fill(entry.state.color).frame(width: 7, height: 7)
                                Text(entry.projectName).foregroundStyle(.secondary)
                                Text(entry.title).lineLimit(1).frame(maxWidth: 170, alignment: .leading)
                                if let suffix = duplicateLabel(entry) {
                                    Text(suffix).font(.caption.monospaced()).foregroundStyle(.secondary)
                                }
                                Text(entry.state.label).font(.caption2.bold()).foregroundStyle(entry.state.color)
                                if entry.unseenOutput { NewOutputBadge() }
                            }
                        } select: { onSelect(entry) }
                        .overlay(alignment: .trailing) {
                            if !entry.isAlive {
                                Button { controller.close(entry.id) } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.plain).foregroundStyle(.secondary).padding(.trailing, 4)
                                    .help("Close this ended terminal")
                            }
                        }
                        .id(entry.id)
                        .help(help(entry))
                        .accessibilityLabel(accessibility(entry))
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
            }
            .onChange(of: controller.selectedID, initial: true) { _, selected in
                reader.scrollTo(selected ?? "history", anchor: .center)
            }
        }
        .disabled(!controller.canSwitch)
    }

    /// Short session ID for resumed tabs with matching names; new sessions have no ID, so their folder instead.
    private func duplicateLabel(_ entry: EmbeddedTerminal) -> String? {
        guard controller.terminals.contains(where: { other in
            other.id != entry.id && other.projectName == entry.projectName && other.title == entry.title
        }) else { return nil }
        return entry.sessionID.map { String($0.suffix(6)) } ?? FolderPath.displayName((entry.cwd as NSString).deletingLastPathComponent)
    }

    private func help(_ entry: EmbeddedTerminal) -> String {
        let live = entry.state == .running ? "\nLIVE: Freehand's process is open; this does not mean a turn is running." : ""
        if let id = entry.sessionID { return "\(id)\n\(TextSafety.singleLine(entry.cwd))\(live)" }
        return "New session (local tab; Freehand assigns the session ID)\n\(TextSafety.singleLine(entry.cwd))\(live)"
    }

    private func accessibility(_ entry: EmbeddedTerminal) -> String {
        var parts = [entry.projectName, entry.title, entry.state.spoken]
        if entry.unseenOutput { parts.append("new output") }
        parts.append(entry.sessionID.map { "session \($0)" } ?? "no session ID yet")
        return parts.joined(separator: ", ")
    }

    private func tab<Content: View>(selected: Bool, closable: Bool, @ViewBuilder _ content: () -> Content,
                                    select: @escaping () -> Void) -> some View {
        Button(action: select) {
            content()
                .font(.callout)
                .padding(.leading, 8).padding(.trailing, closable ? 22 : 8).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Color.accentColor.opacity(0.22) : Color.clear))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? Color.accentColor : Color.secondary.opacity(0.3)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct TerminalPane: View {
    @ObservedObject var controller: ResumeController
    let entry: EmbeddedTerminal
    let onBack: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(entry.projectName, systemImage: "terminal")
                Text("/").foregroundStyle(.tertiary)
                Text(entry.title).fontWeight(.semibold).lineLimit(1)
                Spacer()
                switch entry.state {
                case .ended(let message):
                    Text("ENDED").font(.caption2.bold()).foregroundStyle(.secondary).help(message)
                    Button("Back to History", action: onBack).keyboardShortcut(.defaultAction)
                case .stopping:
                    Text("STOPPING…").font(.caption2.bold()).foregroundStyle(.orange)
                case .running:
                    Text("LIVE · FREEHAND").font(.caption2.bold()).foregroundStyle(.green)
                        .help("Freehand's process is open. This does not show whether it is working on a turn.")
                    Button("Stop…") { controller.requestStop(entry.id) }
                        .disabled(controller.isBusy || controller.quitPending)
                        .help("Stop Freehand in this tab only. This can interrupt a turn; press Ctrl+D in the terminal to exit cleanly")
                }
            }.padding([.horizontal, .top])
            Text("\(entry.sessionID ?? "New session · ID assigned by Freehand")  ·  \(TextSafety.singleLine(entry.cwd))  ·  FREEHAND_HOME=\(TextSafety.singleLine(entry.freehandHome))")
                .font(.caption.monospaced()).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding([.horizontal, .bottom])
            Divider()
            TerminalHost(view: entry.view)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            Text(footer)
                .font(.callout).foregroundStyle(entry.ended == nil ? Color.secondary : Color.primary)
                .frame(maxWidth: .infinity, alignment: .leading).padding()
        }
    }

    private var footer: String {
        if let ended = entry.ended {
            return entry.isNew ? ended + " Freehand's new session, if it created one, appears in the sidebar after the list refreshes." : ended
        }
        let base = "Type in the terminal. Ctrl+D exits Freehand cleanly. It keeps running while you browse or resume other sessions; closing the window and Quit are held until every Freehand here ends."
        guard entry.isNew else { return base }
        return base + " Until this new session exits, its folder is reserved: the app does not resume or start another session there."
    }
}
