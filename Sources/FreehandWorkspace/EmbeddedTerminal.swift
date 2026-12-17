import Combine
import AppKit
import Carbon.HIToolbox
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

/// Both PTY types share appearance, link handling and exit reporting. Only the
/// Freehand subclass has prompt shortcuts or is ever added to the session list.
class WorkspaceTerminalView: LocalProcessTerminalView {
    var onExit: ((Int32?) -> Void)?
    var onLaunchFailure: ((LocalProcessError) -> Void)?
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
        // In mouse-reporting mode SwiftTerm consumes the release over a .hover link
        // before Freehand can finish its selection, even if we ignore requestOpenLink.
        linkHighlightMode = .hoverWithModifier
    }

    // MARK: Links

    var linkDirectory: String?

    /// Modifiers of the click SwiftTerm is handling, set only for the duration of `mouseUp`. Nil otherwise, so a link
    /// request outside a click opens nothing.
    private(set) var clickModifiers: NSEvent.ModifierFlags?
    /// Copies a link destination. Replaceable for tests so they never touch the general pasteboard.
    var copyLink: (String) -> Void = { ResultLinks.copy($0) }

    // SwiftTerm tracks its own selection drags, but not drags reported to the child.
    var onPaneClick: (() -> Void)?
    var wantsFocus: (() -> Bool)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, wantsFocus?() == true, !(window.firstResponder is NSTextView) else { return }
        window.makeFirstResponder(self)
    }
    private var dragged = false

    override func mouseDown(with event: NSEvent) {
        dragged = false
        super.mouseDown(with: event)
        if window?.firstResponder === self { onPaneClick?() }
    }

    override func mouseDragged(with event: NSEvent) {
        dragged = true
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        let flags = event.modifierFlags
        let linkClick = !dragged && (flags.contains(.option) || ResultLinks.commandOnly(flags))
        clickModifiers = linkClick ? flags : nil
        defer { clickModifiers = nil; dragged = false }

        // SwiftTerm uses Command to gate link activation, but doesn't encode it in
        // mouse reports. Let Option-click reach our copy handler, and never let a
        // drag ending with Command held consume the release. Forward exactly once.
        guard linkClick != flags.contains(.command),
              let routed = NSEvent.mouseEvent(with: .leftMouseUp, location: event.locationInWindow,
                  modifierFlags: flags.symmetricDifference(.command), timestamp: event.timestamp,
                  windowNumber: event.windowNumber, context: nil, eventNumber: event.eventNumber,
                  clickCount: event.clickCount, pressure: event.pressure) else {
            super.mouseUp(with: event)
            return
        }
        super.mouseUp(with: routed)
    }

    /// ⌥-click copies. Only ⌘-click opens a checked web URL or reveals a local path.
    override func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        guard let modifiers = clickModifiers else { return }
        handleLink(request.link, modifiers: modifiers) { super.requestOpenLink(source: source, request: request) }
    }

    /// Applies `ResultLinks.terminalAction`. `open` runs SwiftTerm's own action (tests pass a stub).
    @discardableResult
    func handleLink(_ link: String, modifiers: NSEvent.ModifierFlags, open: () -> Void) -> ResultLinks.TerminalAction {
        let action = ResultLinks.terminalAction(link: link, modifiers: modifiers, cwd: linkDirectory)
        switch action {
        case .open: open()
        case .reveal(let url): FileLocations.reveal(url)
        case .copy(let text): copyLink(text)
        case .ignore: break
        }
        return action
    }

    override func pointerShowsHand(overLink link: String, isExplicit: Bool) -> Bool {
        ResultLinks.terminalAction(link: link, modifiers: NSEvent.modifierFlags, cwd: linkDirectory) != .ignore
    }

    override func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        super.processTerminated(source, exitCode: exitCode)
        onExit?(exitCode)
    }

    override func processFailedToStart(_ source: LocalProcess, error: LocalProcessError) {
        super.processFailedToStart(source, error: error)
        onLaunchFailure?(error)
    }

    // Tests inject a private board for both type checks and bracketed paste.
    // Keep SwiftTerm's native clipboard handling for normal user actions.
    var pasteboard: NSPasteboard { pasteboardOverride ?? .general }
    var pasteboardOverride: NSPasteboard?

    override func paste(_ sender: Any) {
        guard window?.firstResponder === self, process.running else { return }
        if let board = pasteboardOverride {
            if let text = board.string(forType: .string) { pasteText(text) }
        } else {
            super.paste(sender)
        }
    }

}

final class FreehandTerminalView: WorkspaceTerminalView {
    /// Main thread, at most once per arming of `activity`, with the generation the notification fired in.
    var onBackgroundOutput: ((UInt64) -> Void)?
    let activity = OutputActivity()
    /// Main actor only. Remember visits between starting a turn sample and receiving its result.
    fileprivate(set) var turnVisits: UInt64 = 0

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

    // MARK: Prompt input

    /// Freehand reads PNG or TIFF from the clipboard on Control-V. Inspect only the types
    /// on an explicit Paste. Keep text (including mixed rich content) and file URLs on
    /// SwiftTerm's normal path, so a preview image never replaces the user's text or path.
    static func shouldPasteImage(from board: NSPasteboard) -> Bool {
        guard let types = board.types, !types.contains(.string), !types.contains(.fileURL) else { return false }
        return types.contains(.png) || types.contains(.tiff)
    }

    override func paste(_ sender: Any) {
        guard window?.firstResponder === self, process.running else { return }
        if Self.shouldPasteImage(from: pasteboard) {
            send(txt: "\u{16}")  // Control-V only, never Return or the image bytes
        } else {
            super.paste(sender)
        }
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
    /// Captured by the final resume preflight. Never inferred from a new tab or resolved at quit.
    fileprivate(set) var resumedFolder: FolderIdentity?
    let view: FreehandTerminalView
    fileprivate(set) var state: State
    /// Output arrived while this tab was not shown; cleared when it is shown. It does not mean a turn is running.
    fileprivate(set) var unseenOutput = false
    /// Turn running or finished unread, from the controller's samples of this tab's own child. Separate from
    /// `unseenOutput`: output never starts or finishes a turn.
    fileprivate(set) var turn = TurnActivity()
    /// New session only: session names that existed before launch, or nil when they could not be listed (then nothing
    /// is ever matched to this tab).
    fileprivate(set) var knownSessions: Set<String>?
    /// New session only: the one session Freehand created in this folder since launch, while exactly one matches
    /// (`NewSessionSync`). Display only: the tab ID, reservation, stop and launch rules never use it.
    fileprivate(set) var discovered: LocalSession?
    /// Sessions matched so far, to tell when the sidebar should reload.
    fileprivate var syncMatches: [LocalSession] = []
    fileprivate var syncUnrelated: Set<String> = []
    /// Looks after the child exits, so the final title is shown: until one reads every candidate, at most `finalLooks`.
    fileprivate var finalSync = false
    /// Final looks left; each one, listed or not, uses one, so a name that stays unreadable cannot keep it looking.
    fileprivate var finalLooks = 0
    /// The first look after exit has listed the folder; later retries only re-read the names it offered.
    fileprivate var finalFenced = false
    /// Only these names can still be this tab's. Set by the first look after exit (to the names it listed), and by a later
    /// new session launched in this folder after this tab ended (to names listed before that launch, since anything newer
    /// may be that launch's). Both only narrow it. Applied to in-flight results too.
    fileprivate var syncLimit: Set<String>?

    /// Its created session is still looked for: while alive, and for a few looks after it ends.
    var needsSessionSync: Bool { knownSessions != nil && (isAlive || finalSync) }

    /// What every view shows for this tab. Stopping and ended win; then a running turn, then an unread finished one.
    var status: TerminalStatus {
        switch state {
        case .stopping: return .stopping
        case .ended: return .ended
        case .running: return turn.isRunning ? .running : (turn.unread ? .unread : .live)
        }
    }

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

    /// Display only. Resumed tabs retain their immutable launch target and plan.
    fileprivate var resumedTitle: String?

    var title: String {
        switch launch {
        case .resume(let target, _): return resumedTitle ?? target.session.displayTitle
        case .fresh: return discovered?.displayTitle ?? "New session"
        }
    }

    /// The official ID for a resume, or the ID found for a new session's created session (display only).
    var shownSessionID: String? { sessionID ?? discovered?.id }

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

extension TerminalStatus {
    var color: SwiftUI.Color {
        switch self {
        case .live: return .green
        case .running: return .blue
        case .unread: return .purple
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
        /// Reopening requires the folder used by the previous launch, even if its alias was retargeted.
        var expectedFolder: FolderIdentity? = nil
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

    static let shared = ResumeController(alerts: .system(), previous: .local())
    static let externalRefusal = """
        Resume in Terminal is unavailable while a process is running in this window. \
        Exit or stop all embedded sessions and project terminals first, then try again.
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
            updateUnread()
            updateTurnPolling()
            updateSessionSync()
        }
    }
    /// The tab shown in the detail pane, or nil for the history of the sidebar selection. Showing a tab clears its
    /// new-output mark and starts a new visibility generation for it, so output notifications still queued from
    /// before it was shown are discarded. While the app is active it also clears the tab's unread turn.
    @Published private(set) var selectedID: String? {
        didSet {
            // Navigation means the conversation, never an implicit command prompt.
            if shellInput != nil { shellInput = nil }
            if let id = selectedID, let index = terminals.firstIndex(where: { $0.id == id }) {
                if id != oldValue { terminals[index].view.activity.invalidate() }
                if terminals[index].unseenOutput { terminals[index].unseenOutput = false }
            }
            acknowledgeShownTurn()
            updateActivity()
        }
    }
    /// The app is active. While it is not, the selected tab counts as not shown, so a turn finishing then is unread until
    /// the app is active again. The workspace reports changes; tests set it directly.
    @Published private(set) var appActive = true
    /// The Freehand child a pending Stop… confirmation is for. Pinned by tab ID, never "the selected one".
    @Published private(set) var stopConfirmation: String?
    struct ShellStop: Identifiable {
        let id: ObjectIdentifier
        let closingTab: Bool
    }
    @Published private(set) var shellStop: ShellStop?
    /// Explicit shell activation, distinct from a shell that is merely visible.
    @Published private(set) var shellInput: ObjectIdentifier?
    @Published private(set) var shellCheck: UUID? { didSet { updateWindowGuard() } }
    @Published private(set) var shells: [ObjectIdentifier: ProjectShell] = [:] {
        didSet { updateWindowGuard() }
    }
    var loginShell: @Sendable () -> String? = { ProjectShell.loginShell() }
    /// A quit is waiting for children to be reaped or for the Terminal hand-off to return.
    @Published private(set) var quitPending = false
    /// Counts new-session tabs that ended, so the session list can be refreshed to show what Freehand created.
    @Published private(set) var newSessionsEnded = 0
    /// Counts changes in the sessions new-session tabs created (one appeared or its metadata, such as the title, changed),
    /// so the session list can be reloaded while they run.
    @Published private(set) var newSessionsChanged = 0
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
    /// Pause between turn-state rounds. A round samples every running tab once; rounds never overlap.
    var turnPollInterval: TimeInterval = 0.5
    /// Samples one child. Always called off the main actor.
    var probeTurn: @Sendable (TurnProbe.Request) -> TurnSample = { @Sendable request in TurnProbe.sample(request) }
    private var turnPoll: Task<Void, Never>?
    private var turnPollGeneration: UInt64 = 0
    /// Pause between rounds looking for the sessions new-session tabs created.
    var sessionSyncInterval: TimeInterval = 1
    /// Looks a new-session tab takes after its child exits, at most (one per round). It stops earlier once a look reads
    /// every candidate, so metadata still being written (here or by a session in another folder) is retried a few times.
    var finalSyncLooks = 10
    /// Lists session names. Always called off the main actor.
    var listSessions: @Sendable (FreehandHome) throws -> Set<String> = { @Sendable home in
        try SessionDiscovery.sessionIDs(home: home)
    }
    /// Reads one session's metadata. Always called off the main actor.
    var loadSession: @Sendable (FreehandHome, String) throws -> LocalSession = { @Sendable home, id in
        try SessionDiscovery.load(home: home, id: id)
    }
    private var sessionSync: Task<Void, Never>?
    private var sessionSyncGeneration: UInt64 = 0

    private var token = 0
    private var newCount = 0
    /// The latest main-actor step of the flow; tests await it instead of polling.
    private(set) var work: Task<Void, Never>?
    /// Project-list saves (Hide Project, Add Project Folder). While one runs or its failure is unacknowledged, Quit is
    /// refused and the window is not closable. One per controller, never shared between controllers.
    let settingsSaves: SettingsSaveGuard

    let alerts: UnreadAlerts
    /// The window handles menu requests with its normal tab and sidebar selection logic.
    let toggleProjectTerminal = PassthroughSubject<Void, Never>()
    let jumpToUnread = PassthroughSubject<Void, Never>()
    private var unreadOrder = UnreadOrder()

    @Published private(set) var previous: PreviousSessions?
    /// Revalidate the current catalog after a previous-session request's asynchronous preflight.
    private weak var reopenStore: SessionStore?

    init(alerts: UnreadAlerts? = nil, previous: PreviousSessions? = nil) {
        self.previous = previous
        self.alerts = alerts ?? UnreadAlerts()
        settingsSaves = SettingsSaveGuard()
        settingsSaves.onChange = { [weak self] in self?.updateWindowGuard() }
        settingsSaves.isQuitting = { [weak self] in self?.quitPending ?? false }
    }

    /// A request is being checked, confirmed or handed off. Launch actions and Refresh wait for it.
    var isBusy: Bool { phase != .idle }

    /// Sidebar and tab switching are held during a request, a stop confirmation and a pending quit,
    /// so a dialog or a launch always applies to what it was shown for.
    var canSwitch: Bool { phase == .idle && stopConfirmation == nil && shellStop == nil && shellCheck == nil && !quitPending }

    /// Any embedded child that has not been reaped yet.
    var hasChild: Bool { terminals.contains { $0.isAlive } || shells.values.contains { $0.live } }

    func entry(_ id: String) -> EmbeddedTerminal? { terminals.first { $0.id == id } }

    /// The session's own resume tab, else the newest new-session tab whose created session it was found to be, wherever
    /// that tab was launched. The sidebar uses `tab(forSession:in:)`, which also applies launch-folder membership.
    func tab(forSession id: String) -> EmbeddedTerminal? {
        entry(id) ?? terminals.last { $0.discovered?.id == id }
    }

    /// Every session new-session tabs currently match (each tab's confirmed matches, once per ID), whether or not one is
    /// shown as the tab's own. The session list reconciles its committed catalog against them.
    var syncedSessions: [LocalSession] {
        var seen = Set<String>()
        return terminals.flatMap(\.syncMatches).filter { seen.insert($0.id).inserted }
    }

    /// The tab a sidebar session row listed under the project folder `project` (as captured at Refresh) shows and opens:
    /// the session's own resume tab, else the newest new-session tab whose created session it was found to be and that
    /// was launched in that folder (`isNewSession`, the rule that lists its placeholder and decides its reservation). A
    /// found session grouped under an unrelated folder (its launch path was renamed and now links there) neither shows
    /// that tab's status nor opens it. Display and navigation only; launch checks use `entry` and the folder reservation.
    func tab(forSession id: String, in project: FolderInfo) -> EmbeddedTerminal? {
        entry(id) ?? terminals.last { $0.discovered?.id == id && $0.isNewSession(in: project) }
    }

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

    func reopenOffers(in store: SessionStore) -> [LocalSession] {
        previous?.offered(in: store, excluding: Set(terminals.compactMap(\.sessionID))) ?? []
    }

    func dismissPrevious() { previous?.dismiss() }

    /// The menu can be stale when clicked. Resolve again against the current, unfiltered
    /// catalog, then use the same two checks and folder reservations as Resume Here.
    func reopen(_ ref: LocalSession.Ref, in store: SessionStore) {
        guard canSwitch, let home = store.home,
              let session = reopenOffers(in: store).first(where: { $0.ref == ref }),
              let identity = store.info(session.cwd).identity else { return }
        reopenStore = store
        request(session, home: home, destination: .embedded, direct: true, expectedFolder: identity)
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
    func request(_ session: LocalSession, home: FreehandHome, destination: Destination, direct: Bool = false,
                 expectedFolder: FolderIdentity? = nil) {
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
        let target = Target(session: session, home: home, destination: destination, expectedFolder: expectedFolder)
        phase = .checking(target)
        token += 1
        let (current, prepare) = (token, prepare)
        work = Task {
            if destination == .embedded {
                // Refused before any session check when the captured folder is reserved.
                let folder = await capture(session.cwd)
                guard current == token, phase == .checking(target) else { return }
                if let expectedFolder, folder.identity != expectedFolder {
                    return fail(WorkspaceError.staleSession("the previous folder changed"))
                }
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
                let folder = captureFolder(fresh.cwd)
                if let expected = target.expectedFolder, folder.identity != expected {
                    throw WorkspaceError.staleSession("the previous folder changed")
                }
                return (fresh, folder)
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
                    if target.expectedFolder != nil {
                        guard let store = reopenStore,
                              reopenOffers(in: store).contains(where: { $0.ref == target.session.ref }) else {
                            error = "This previous session is no longer available. Refresh and try again."
                            return
                        }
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
        let (current, prepareNew, listSessions) = (token, prepareNew, listSessions)
        work = Task {
            let result = await Task.detached(priority: .userInitiated) { () throws -> (NewSessionPlan, Set<String>?) in
                // Sessions that exist before launch are never taken for the one it creates. Listed before the final
                // check, so a listing that stalls cannot leave a folder replaced meanwhile unchecked.
                let known = try? listSessions(FreehandHome(path: plan.freehandHome))
                let fresh = try prepareNew(target.folder, target.home)
                guard fresh == plan else {
                    throw WorkspaceError.staleSession("the folder, FREEHAND_HOME or freehand executable changed after confirmation")
                }
                return (fresh, known)
            }.result
            guard current == token, phase == .launchingNew(target, plan), !quitPending else { return }
            switch result {
            case .failure(let failure): fail(failure)
            case .success(let (fresh, known)):
                phase = .idle
                startNew(target, fresh, known: known)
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
            if succeeded { previous?.dismiss() }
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
              environment: plan.embeddedEnvironment(from: environment()), resumedFolder: folder.identity)
    }

    /// Spawns a bare `freehand` in the plan's folder under a fresh local tab ID. A folder that already has a live
    /// new session only shows it. The plan's own path and identity are compared, without touching the file system.
    /// `known`: session names listed before launch (off the main actor); nil means the created session is never looked for.
    /// Internal so tests can run plans directly.
    func startNew(_ target: NewTarget, _ plan: NewSessionPlan, known: Set<String>? = nil) {
        guard phase == .idle, !quitPending else { return }
        if let reserved = reservation(matching: plan.folderInfo) {
            selectedID = reserved.id
            return
        }
        // An ended tab may still take its final looks. If it was launched in the folder this launch records (its launch
        // path or the device and inode captured then, `NewSessionPlan.reserves`), whatever appears from now on could be
        // this launch's, so those looks are fenced to names listed before this launch, or dropped when there is no such list.
        // A tab launched in another folder only ever claims sessions recorded in its own folder, which this launch's
        // session is not, so it keeps looking for its own, also one created after this launch listed its baseline.
        for index in terminals.indices where terminals[index].finalSync {
            guard case .fresh(_, let earlier) = terminals[index].launch, earlier.reserves(plan.folderInfo) else { continue }
            if let known {
                terminals[index].syncLimit = terminals[index].syncLimit?.intersection(known) ?? known
            } else {
                terminals[index].finalSync = false
            }
        }
        newCount += 1
        spawn(id: "new-\(newCount)", launch: .fresh(target, plan), arguments: plan.embeddedArguments,
              environment: plan.embeddedEnvironment(from: environment()), knownSessions: known)
    }

    private func spawn(id: String, launch: EmbeddedTerminal.Launch, arguments: [String], environment: [String],
                       knownSessions: Set<String>? = nil, resumedFolder: FolderIdentity? = nil) {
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
        view.wantsFocus = { [weak self, weak view] in
            guard let self, let view else { return false }
            return terminal === view && shellInput == nil
        }
        view.onPaneClick = { [weak self, weak view] in
            guard let self, let view, terminal === view, shellInput != nil else { return }
            shellInput = nil
        }
        view.watchOutput()
        var entry = EmbeddedTerminal(id: id, launch: launch, view: view, state: .running)
        view.linkDirectory = entry.cwd
        entry.resumedFolder = resumedFolder
        entry.knownSessions = knownSessions
        terminals.append(entry)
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

    // MARK: Turn state

    /// One tab as it was when a round started. Internal so tests can deliver late or stale samples.
    struct TurnTarget {
        let id: String
        let view: FreehandTerminalView
        let pid: pid_t
        let freehandHome: String
        /// The tab was shown when the round started.
        let seen: Bool
        let visits: UInt64
    }

    /// Every terminal is reachable independently of the sidebar. Recheck the guard at dispatch
    /// because a launch, stop or quit may have started while the menu was visible.
    var oldestUnread: EmbeddedTerminal? {
        guard canSwitch, let id = unreadOrder.ids.first else { return nil }
        return entry(id)
    }

    private func updateUnread() {
        let count = unreadOrder.ids.count
        let added = unreadOrder.update(terminals.compactMap { $0.status == .unread ? $0.id : nil })
        if count != unreadOrder.ids.count { alerts.showCount(unreadOrder.ids.count) }
        guard !quitPending else { return }
        for id in added {
            if let tab = entry(id) { alerts.finished(project: tab.projectName, title: tab.title) }
        }
    }

    /// The workspace reports app activation. Becoming active clears the shown tab's unread turn.
    func setAppActive(_ active: Bool) {
        guard appActive != active else { return }
        appActive = active
        acknowledgeShownTurn()
    }

    /// An active app can still have a minimized, covered, or compact shell-only tab.
    func isAttended(_ id: String) -> Bool {
        guard appActive, selectedID == id, let view = terminal else { return false }
        guard let window else { return true } // Controller without a UI host (unit tests).
        return window.isKeyWindow && window.isVisible && !window.isMiniaturized &&
            view.window === window && !view.isHiddenOrHasHiddenAncestor && !view.visibleRect.isEmpty
    }

    func acknowledgeShownTurn() {
        guard let id = selectedID, isAttended(id), let index = terminals.firstIndex(where: { $0.id == id }) else { return }
        terminals[index].view.turnVisits &+= 1
        var turn = terminals[index].turn
        if turn.acknowledge() { terminals[index].turn = turn }
    }

    /// Turn sampling runs only while some tab's process is running (not stopping or ended), and stops with the last one.
    var isPollingTurns: Bool { turnPoll != nil }

    private func updateTurnPolling() {
        let needed = terminals.contains { $0.state == .running }
        if needed, turnPoll == nil {
            turnPollGeneration &+= 1
            let generation = turnPollGeneration
            let interval = UInt64(max(0.01, turnPollInterval) * 1_000_000_000)
            // Self is held only during a round, never while sleeping.
            turnPoll = Task { [weak self] in
                while !Task.isCancelled {
                    guard await self?.pollTurns(generation: generation) == true else { return }
                    try? await Task.sleep(nanoseconds: interval)
                }
            }
        } else if !needed, let poll = turnPoll {
            poll.cancel()
            turnPoll = nil
            turnPollGeneration &+= 1  // a round still in flight applies nothing
        }
    }

    /// One round: samples every running tab's own child off the main actor, then applies each result to the tab it was
    /// taken for. False when polling has stopped.
    private func pollTurns(generation: UInt64) async -> Bool {
        guard generation == turnPollGeneration, !Task.isCancelled else { return false }
        let targets = terminals.compactMap { entry -> TurnTarget? in
            let pid = entry.view.process.shellPid
            guard entry.state == .running, entry.view.process.running, pid > 0 else { return nil }
            return TurnTarget(id: entry.id, view: entry.view, pid: pid, freehandHome: entry.freehandHome,
                              seen: isAttended(entry.id), visits: entry.view.turnVisits)
        }
        guard !targets.isEmpty else { return true }
        let probe = probeTurn
        let requests = targets.map { (pid: $0.pid, home: $0.freehandHome) }
        let samples = await Task.detached(priority: .utility) { () -> [TurnSample] in
            var roots: [String: [String]] = [:]
            return requests.map { request -> TurnSample in
                let resolved = roots[request.home] ?? TurnProbe.sessionRoots(freehandHome: request.home)
                roots[request.home] = resolved
                return probe(TurnProbe.Request(pid: request.pid, sessionRoots: resolved))
            }
        }.value
        guard generation == turnPollGeneration, !Task.isCancelled else { return false }
        for (target, sample) in zip(targets, samples) { applyTurn(sample, to: target) }
        return true
    }

    /// Applies a sample only if its tab is still the same running child: same tab ID and view, process still running
    /// with the same positive ID. A tab closed, ended, stopping or replaced since changes nothing, and unchanged state is
    /// not republished. The sample counts as seen if the tab was shown at any time during this round.
    func applyTurn(_ sample: TurnSample, to target: TurnTarget) {
        guard let index = terminals.firstIndex(where: { $0.view === target.view }), terminals[index].id == target.id,
              terminals[index].state == .running, target.view.process.running,
              target.view.process.shellPid == target.pid else { return }
        var turn = terminals[index].turn
        let seen = target.seen || isAttended(target.id) || target.visits != target.view.turnVisits
        if turn.observe(sample, seen: seen) { terminals[index].turn = turn }
    }

    /// Refresh also picks up a `/rename` performed in Freehand, without reopening the terminal.
    func refreshResumedTitles(_ sessions: [LocalSession]) {
        for i in terminals.indices {
            guard case .resume(let target, _) = terminals[i].launch,
                  let match = sessions.first(where: { $0.ref == target.session.ref && $0.directory == target.session.directory }),
                  terminals[i].title != match.displayTitle else { continue }
            terminals[i].resumedTitle = match.displayTitle
        }
    }

    /// Discard scans started before the save, including a last look for an ended tab. The next
    /// scan can still report subsequent changes. Never change the match itself or the tab ID.
    private var titleRevision: UInt64 = 0

    func didRename(_ saved: LocalSession) {
        titleRevision &+= 1
        refreshResumedTitles([saved])
        for i in terminals.indices where terminals[i].isNew {
            var tab = terminals[i]
            func matches(_ session: LocalSession) -> Bool {
                session.ref == saved.ref && session.directory == saved.directory
            }
            var changed = false
            if let found = tab.discovered, matches(found) {
                tab.discovered = found.withTitle(saved.title)
                changed = true
            }
            if let j = tab.syncMatches.firstIndex(where: matches) {
                tab.syncMatches[j] = tab.syncMatches[j].withTitle(saved.title)
                newSessionsChanged &+= 1
                changed = true
            }
            if changed { terminals[i] = tab }
        }
    }

    // MARK: Created sessions

    /// One new-session tab as it was when a round started. Internal so tests can deliver late or stale results.
    struct SyncTarget {
        let id: String
        let view: FreehandTerminalView
        let request: NewSessionSync.Request
        /// The round is the final one after the child ended.
        let final: Bool
        var titleRevision: UInt64 = 0
    }

    /// Looking for created sessions runs only while a new-session tab needs it (`needsSessionSync`).
    var isSyncingSessions: Bool { sessionSync != nil }

    private func updateSessionSync() {
        let needed = terminals.contains(where: \.needsSessionSync)
        if needed, sessionSync == nil {
            sessionSyncGeneration &+= 1
            let generation = sessionSyncGeneration
            let interval = UInt64(max(0.01, sessionSyncInterval) * 1_000_000_000)
            sessionSync = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: interval)
                    guard await self?.syncSessions(generation: generation) == true else { return }
                }
            }
        } else if !needed, let sync = sessionSync {
            sync.cancel()
            sessionSync = nil
            sessionSyncGeneration &+= 1  // a round still in flight applies nothing
        }
    }

    /// One round: lists and reads off the main actor, then applies each result to the tab it was taken for.
    private func syncSessions(generation: UInt64) async -> Bool {
        guard generation == sessionSyncGeneration, !Task.isCancelled else { return false }
        let targets = syncTargets()
        guard !targets.isEmpty else { return true }
        let (list, load) = (listSessions, loadSession)
        let requests = targets.map(\.request)
        let results = await Task.detached(priority: .utility) {
            requests.map { NewSessionSync.scan($0, list: list, load: load) }
        }.value
        guard generation == sessionSyncGeneration, !Task.isCancelled else { return false }
        for (target, result) in zip(targets, results) { applySync(result, to: target) }
        return true
    }

    /// Every tab that still looks for its session, with its request as a round takes it now. Internal so tests can take
    /// and deliver rounds by hand.
    func syncTargets() -> [SyncTarget] {
        terminals.compactMap { entry -> SyncTarget? in
            guard entry.needsSessionSync, case .fresh(_, let plan) = entry.launch, let known = entry.knownSessions else {
                return nil
            }
            let request = NewSessionSync.Request(home: FreehandHome(path: plan.freehandHome), folder: plan.cwd,
                                                 known: known, unrelated: entry.syncUnrelated, limit: entry.syncLimit)
            return SyncTarget(id: entry.id, view: entry.view, request: request, final: !entry.isAlive,
                              titleRevision: titleRevision)
        }
    }

    /// Applies a round's result only to the same tab (ID and view) while it still looks for its session. Publishes only
    /// real changes; a changed set of matches (a new one, a new title) asks the session list to reload.
    ///
    /// After the child exits, each look uses one of `finalSyncLooks`; the looks end once one reads every candidate. The
    /// first look after exit that lists the folder fences the tab to the names it listed, so a retry re-reads only those
    /// (another folder's session still being written, its own metadata half-written) and never claims a name that
    /// appeared later. A later launch in this folder narrows the fence further (`startNew`), also while a look is in flight.
    func applySync(_ result: NewSessionSync.Result?, to target: SyncTarget) {
        guard let index = terminals.firstIndex(where: { $0.view === target.view }), terminals[index].id == target.id,
              terminals[index].needsSessionSync else { return }
        var entry = terminals[index]
        var changed = false
        // Even a pre-rename scan fixes the first post-exit candidate set. Discarding that
        // listing would let a later session appear to belong to an already ended tab.
        if let result, target.final && !entry.finalFenced {
            entry.finalFenced = true
            entry.syncLimit = entry.syncLimit?.intersection(result.candidates) ?? result.candidates
            changed = true
        }
        let stale = target.titleRevision != titleRevision
        if target.final {
            entry.finalLooks -= 1
            if (!stale && result?.complete == true) || entry.finalLooks <= 0 { entry.finalSync = false }
            changed = true
        }
        if var result, !stale {
            // A result taken before the tab was fenced (by a later launch, or by its first look after exit): names outside
            // the fence may be that launch's, or may have appeared since.
            if let limit = entry.syncLimit { result.matches.removeAll { !limit.contains($0.id) } }
            if !result.unrelated.isSubset(of: entry.syncUnrelated) {
                entry.syncUnrelated.formUnion(result.unrelated)
                changed = true
            }
            if result.matches != entry.syncMatches {
                entry.syncMatches = result.matches
                newSessionsChanged &+= 1
                changed = true
            }
            // Two matches are ambiguous whatever is still unreadable. Otherwise show only a unique match; while a new name
            // is still unreadable, keep what is shown (refreshed if it is the one match), never a different single match.
            let shown: LocalSession?
            if result.matches.count > 1 {
                shown = nil
            } else if result.complete {
                shown = result.unique
            } else if let match = result.matches.first {
                shown = match.id == entry.discovered?.id ? match : nil
            } else {
                shown = entry.discovered
            }
            if shown != entry.discovered {
                entry.discovered = shown
                changed = true
            }
        }
        if changed { terminals[index] = entry }
    }

    /// Callbacks find their tab by view identity, so a late callback for a closed tab changes nothing,
    /// and an exit never changes the selection or focus.
    private func childEnded(_ view: FreehandTerminalView, code: Int32?, failure: String?) {
        guard let index = terminals.firstIndex(where: { $0.view === view }), terminals[index].isAlive else { return }
        let message = failure ?? exitMessage(code, stopped: terminals[index].state == .stopping)
        terminals[index].view.activity.invalidate()  // lifetime change: pending output notifications are stale
        terminals[index].turn.end()  // an exit is never a finished turn
        if terminals[index].knownSessions != nil {  // before `ended`, so sync continues
            terminals[index].finalSync = true
            terminals[index].finalLooks = max(1, finalSyncLooks)
        }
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
        terminals[index].turn.end()  // SIGTERM can interrupt a turn; that is not reported as finished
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
        let owner = terminals[index]
        if shells[owner.shellKey]?.live == true {
            requestShellStop(owner, closingTab: true)
            return
        }
        shells[owner.shellKey] = nil
        terminals[index].view.stopWatchingOutput()
        terminals.remove(at: index)
        if selectedID == id { selectedID = nil }
    }

    /// ⌘Q and closing the last window. A pending check, confirmation or re-check is always dropped first, so
    /// nothing launches during or after the quit dialog. Live children (including shells) stop only after one
    /// confirmation listing all of them, and quitting waits until every one has been reaped. A committed Terminal
    /// hand-off (never concurrent with embedded children) is waited for as well.
    ///
    /// A project-list save in progress, or its failure not yet acknowledged, refuses the quit after a pending check,
    /// confirmation or re-check has been dropped (so it still launches nothing), but before a committed Terminal hand-off
    /// is waited for or any child confirmation is shown; the reason is shown inline in the sidebar.
    func prepareToQuit(confirm: ([EmbeddedTerminal]) -> Bool) -> NSApplication.TerminateReply {
        if quitPending { return .terminateCancel }
        shellCheck = nil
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
        let running = terminals.filter { $0.state == .running || shells[$0.shellKey]?.state == .running }
        if !running.isEmpty, !confirm(running) { return .terminateCancel }
        previous?.remember(running.filter { $0.state == .running })
        guard hasChild else { return .terminateNow }  // they may have exited while the alert was open
        quitPending = true
        stopConfirmation = nil
        shellStop = nil
        for entry in terminals {
            if entry.state == .running { stop(entry.id) }
            stopShell(entry, closingTab: false)
        }
        return .terminateLater  // answered when the last child is reaped
    }

    private func fail(_ failure: Error) {
        phase = .idle
        error = describe(failure)
    }

    private func updateWindowGuard() {
        guard let window else { return }
        var guarded = hasChild || settingsSaves.isHolding || shellCheck != nil
        switch phase {
        case .launching(let target, _) where target.destination == .embedded: guarded = true
        case .launchingNew, .openingTerminal: guarded = true
        default: break
        }
        if guarded { window.styleMask.remove(.closable) } else { window.styleMask.insert(.closable) }
    }
}

// MARK: Per-tab project terminals

extension ResumeController {
    func shell(for entry: EmbeddedTerminal) -> ProjectShell? { shells[entry.shellKey] }

    func showShell(_ entry: EmbeddedTerminal, visible: Bool) {
        guard canSwitch, selected?.view === entry.view, shells[entry.shellKey] != nil else { return }
        shellInput = visible ? entry.shellKey : nil
        shells[entry.shellKey]?.visible = visible
    }

    /// Checking the folder must not hang keyboard input. A late result cannot launch
    /// after Quit, in a new owner with the same ID, or into a now-hidden project.
    func openShell(_ entry: EmbeddedTerminal, store: SessionStore, restart: Bool = false) {
        guard canSwitch, selected?.view === entry.view, store.permitsShell(entry) else { return }
        let key = entry.shellKey
        if let existing = shells[key], !restart || existing.live {
            showShell(entry, visible: true)
            return
        }
        guard store.canLaunchShell, selected?.state == .running || shells[key] != nil else { return }
        let check = UUID(), folder = entry.cwd, expected = entry.launchFolder, resolve = loginShell
        shellCheck = check
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                try ProjectShell.check(cwd: folder, expected: expected, shell: resolve())
            }.result
            guard let self, shellCheck == check else { return }
            shellCheck = nil
            guard canSwitch, let owner = selected, owner.view === entry.view, store.canLaunchShell, store.permitsShell(owner),
                  owner.state == .running || shells[key] != nil, shells[key]?.live != true else { return }
            do {
                let executable = try result.get()
                let view = WorkspaceTerminalView(frame: CGRect(x: 0, y: 0, width: 480, height: 400))
                view.applyAdwaitaDark()
                view.linkDirectory = folder
                view.wantsFocus = { [weak self, weak view] in
                    guard let self, let view else { return false }
                    return selected?.shellKey == key && shellInput == key && shells[key]?.view === view && shells[key]?.state == .running
                }
                view.onPaneClick = { [weak self] in
                    guard let self, selected?.shellKey == key, shellInput != key, shells[key]?.state == .running else { return }
                    shellInput = key
                }
                view.onExit = { [weak self, weak view] code in
                    guard let view else { return }
                    self?.shellEnded(key, view: view, message: code.map { "Shell exited (\($0))." } ?? "Shell ended.")
                }
                view.onLaunchFailure = { [weak self, weak view] _ in
                    guard let view else { return }
                    self?.shellEnded(key, view: view, message: "Could not start the shell.")
                }
                shellInput = key
                shells[key] = ProjectShell(view: view, executable: executable)
                // env -C fails closed if it cannot enter the folder. No shell command string.
                view.startProcess(executable: ResumePlan.embeddedLauncher, args: ["-C", folder, executable, "-l"],
                                  environment: owner.shellEnvironment(from: environment(), executable: executable))
            } catch {
                self.error = "Can't open project terminal. \(error.localizedDescription)"
            }
        }
    }

    func dismissShell(_ entry: EmbeddedTerminal) {
        guard canSwitch, shells[entry.shellKey]?.live == false else { return }
        if shellInput == entry.shellKey { shellInput = nil }
        shells[entry.shellKey] = nil
    }

    func requestShellStop(_ entry: EmbeddedTerminal, closingTab: Bool = false) {
        guard canSwitch, shells[entry.shellKey]?.state == .running else { return }
        shellStop = ShellStop(id: entry.shellKey, closingTab: closingTab)
    }

    func cancelShellStop() { shellStop = nil }

    func confirmShellStop(_ key: ObjectIdentifier) {
        guard let request = shellStop, request.id == key, let owner = terminals.first(where: { $0.shellKey == key }) else { return }
        shellStop = nil
        stopShell(owner, closingTab: request.closingTab)
    }

    private func stopShell(_ entry: EmbeddedTerminal, closingTab: Bool) {
        let key = entry.shellKey
        guard var shell = shells[key], shell.state == .running else { return }
        shell.state = .stopping
        shell.closeTabOnExit = closingTab
        shells[key] = shell
        let view = shell.view, pid = view.process.shellPid, delay = killDelay
        // Keep the shell alive while its job is draining so delayed signals can be
        // checked against the same PTY and session, never a cached group alone.
        if let group = ShellJob.foreground(shell: pid, descriptor: view.process.childfd) {
            kill(-group, SIGTERM)
            Task { [weak self, weak view] in
                try? await Task.sleep(nanoseconds: UInt64(min(1, delay) * 1_000_000_000))
                guard let self, let view, shells[key]?.view === view, view.process.running,
                      view.process.shellPid == pid, shells[key]?.state == .stopping else { return }
                if ShellJob.foreground(shell: pid, descriptor: view.process.childfd) == group {
                    kill(-group, SIGKILL)
                }
                terminateShell(key, view: view, pid: pid)
            }
        } else {
            terminateShell(key, view: view, pid: pid)
        }
    }

    private func terminateShell(_ key: ObjectIdentifier, view: WorkspaceTerminalView, pid: pid_t) {
        if view.process.running, TurnProbe.isDirectChild(pid) { kill(pid, SIGHUP) }
        view.terminate()
        let delay = killDelay
        Task { [weak self, weak view] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, let view, shells[key]?.view === view, shells[key]?.state == .stopping,
                  view.process.running, view.process.shellPid == pid, TurnProbe.isDirectChild(pid) else { return }
            kill(pid, SIGKILL)
        }
    }

    private func shellEnded(_ key: ObjectIdentifier, view: WorkspaceTerminalView, message: String) {
        guard var shell = shells[key], shell.view === view, shell.live else { return }
        shell.state = .ended(shell.state == .stopping ? "Terminal stopped." : message)
        shells[key] = shell
        if shellStop?.id == key { shellStop = nil }
        if shell.closeTabOnExit, let owner = terminals.first(where: { $0.shellKey == key }) { close(owner.id) }
        answerQuitIfDrained()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Nil in the app (the shared controller); tests set their own so the real termination path never touches it.
    var controller: ResumeController?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let owner = controller ?? ResumeController.shared
        return owner.prepareToQuit { entries in
            let alert = NSAlert()
            alert.messageText = entries.count == 1 ? "Freehand is still running" : "Freehand is running in \(entries.count) tabs"
            alert.informativeText = """
            Quitting stops Freehand in \(entries.map(\.summary).joined(separator: ", ")) \
            and can interrupt a turn in progress. The app quits after every one has ended.
            To exit cleanly, choose Keep Running and press Ctrl+D in each terminal.
            """
            let count = entries.filter { owner.shells[$0.shellKey]?.live == true }.count
            if count > 0 {
                alert.messageText = "Quit Freehand Workspace?"
                let sessions = entries.filter { $0.state == .running }.count
                alert.informativeText = """
                Freehand sessions: \(sessions) · Project terminals: \(count) (including hidden ones).
                Quitting can interrupt running commands.\n
                \(entries.map(\.summary).joined(separator: "\n"))
                """
            }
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
    private(set) weak var shown: WorkspaceTerminalView?
    private var newlineMonitor: Any?

    /// Freehand 0.1.5 binds Control-J to the same newline action as Option-Return.
    /// Legacy terminal encoding can otherwise make Shift-Return look like plain Return.
    static func isNewlineKey(_ event: NSEvent) -> Bool {
        (event.keyCode == kVK_Return || event.keyCode == kVK_ANSI_KeypadEnter) &&
            event.modifierFlags.intersection([.shift, .control, .option, .command]) == .shift
    }

    // SwiftTerm 1.99.6 doesn't expose keyDown for overriding. Intercept only while this
    // container is attached; leave IME composition, other fields and other windows alone.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let newlineMonitor { NSEvent.removeMonitor(newlineMonitor) }
        newlineMonitor = nil
        guard window != nil else { return }
        newlineMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard Self.isNewlineKey(event), let self, let window, window.isKeyWindow,
                  event.window == nil || event.window === window,
                  let shown = shown as? FreehandTerminalView, window.firstResponder === shown, shown.process.running, !shown.hasMarkedText()
            else { return event }
            shown.send(txt: "\n")
            return nil
        }
    }

    func show(_ view: WorkspaceTerminalView) {
        guard shown !== view || view.superview !== self else { return }
        detach()
        if !bounds.isEmpty { view.frame = bounds }
        view.autoresizingMask = [.width, .height]
        addSubview(view)
        shown = view
    }

    override func layout() {
        super.layout()
        if !bounds.isEmpty, let shown, shown.superview === self, shown.frame != bounds { shown.frame = bounds }
    }

    func detach() {
        if let shown, shown.superview === self { shown.removeFromSuperview() }
        shown = nil
    }
}

/// Hosts the controller's existing terminal views; SwiftUI never creates or destroys a process.
struct TerminalHost: NSViewRepresentable {
    let view: WorkspaceTerminalView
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

/// A dot in the status color, or a check for an unread finished turn. Decoration; the badge or row carries the label.
struct TerminalStatusGlyph: View {
    let status: TerminalStatus

    var body: some View {
        Group {
            if status == .unread {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 9, weight: .bold))
            } else {
                Circle().frame(width: 6, height: 6)
            }
        }
        .foregroundStyle(status.color)
        .accessibilityHidden(true)
    }
}

/// Glyph and label (LIVE, RUNNING, UNREAD, STOPPING…, ENDED), the same everywhere a tab's status is shown.
struct TerminalStatusBadge: View {
    let status: TerminalStatus

    var body: some View {
        HStack(spacing: 4) {
            TerminalStatusGlyph(status: status)
            Text(status.label).font(.system(.caption2, design: .monospaced, weight: .bold)).foregroundStyle(status.color)
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status.spoken)
    }
}

/// Counts for a group of tabs (a project header, the footer menu), from the same `status` as each tab.
struct TerminalSummary: Equatable {
    let open: Int
    let stopping: Int
    let running: Int
    let unread: Int
    /// New output on tabs that are not already marked unread.
    let newOutput: Int

    init(_ entries: [EmbeddedTerminal]) {
        open = entries.filter(\.isAlive).count
        stopping = entries.filter { $0.status == .stopping }.count
        running = entries.filter { $0.status == .running }.count
        unread = entries.filter { $0.status == .unread }.count
        newOutput = entries.filter { $0.unseenOutput && $0.status != .unread }.count
    }

    /// Prefer unseen results and active turns. Never label a group of only stopping children as LIVE.
    var top: TerminalStatus {
        if unread > 0 { return .unread }
        if running > 0 { return .running }
        if open == 0 { return .ended }
        return stopping == open ? .stopping : .live
    }

    /// "2 open · 1 running · 1 unread". New output is mentioned only when no turn state is.
    var label: String {
        var parts = ["\(open) open"]
        if running > 0 { parts.append("\(running) running") }
        if unread > 0 { parts.append("\(unread) unread") }
        if stopping > 0 { parts.append("\(stopping) stopping") }
        if running == 0 && unread == 0 && newOutput > 0 { parts.append("\(newOutput) new output") }
        return parts.joined(separator: " · ")
    }
}

/// Compact tab strip shown at the bottom of the detail pane while any embedded terminal exists.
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
                                Text(entry.projectName).foregroundStyle(.secondary)
                                Text(entry.title).lineLimit(1).frame(maxWidth: 170, alignment: .leading)
                                if let suffix = duplicateLabel(entry) {
                                    Text(suffix).font(.caption.monospaced()).foregroundStyle(.secondary)
                                }
                                TerminalStatusBadge(status: entry.status)
                                if controller.shell(for: entry)?.live == true {
                                    Image(systemName: "terminal").help("Project terminal running")
                                }
                                if entry.unseenOutput && entry.status != .unread { NewOutputBadge() }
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
        return entry.shownSessionID.map { String($0.suffix(6)) } ?? FolderPath.displayName((entry.cwd as NSString).deletingLastPathComponent)
    }

    private func help(_ entry: EmbeddedTerminal) -> String {
        let status = "\n\(entry.status.help)"
        if let id = entry.sessionID { return "\(id)\n\(TextSafety.singleLine(entry.cwd))\(status)" }
        if let found = entry.discovered {
            return "New session \(found.id) (the one session Freehand created in this folder since it started)\n\(TextSafety.singleLine(entry.cwd))\(status)"
        }
        return "New session (local tab; Freehand assigns the session ID)\n\(TextSafety.singleLine(entry.cwd))\(status)"
    }

    private func accessibility(_ entry: EmbeddedTerminal) -> String {
        var parts = [entry.projectName, entry.title, entry.status.spoken]
        if entry.unseenOutput && entry.status != .unread { parts.append("new output") }
        parts.append(entry.shownSessionID.map { "session \($0)" } ?? "no session ID yet")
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

struct TerminalPane<Controls: View>: View {
    @ObservedObject var controller: ResumeController
    let entry: EmbeddedTerminal
    let controls: Controls
    let onBack: () -> Void

    private var idLine: String {
        if let id = entry.sessionID { return id }
        if let found = entry.discovered { return "\(found.id) (found in this folder)" }
        return "New session · ID assigned by Freehand"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(entry.projectName, systemImage: "terminal")
                Text("/").foregroundStyle(.tertiary)
                Text(entry.title).fontWeight(.semibold).lineLimit(1)
                Spacer()
                controls
                Image(systemName: "link").foregroundStyle(.secondary)
                    .help(ResultLinks.terminalHelp)
                    .accessibilityLabel("Links help")
                    .accessibilityHint(ResultLinks.terminalHelp)
                switch entry.state {
                case .ended(let message):
                    TerminalStatusBadge(status: .ended).help(message)
                    if controller.shell(for: entry)?.live == true {
                        Button("Close Tab…", action: onBack)
                    } else {
                        Button("Back to History", action: onBack)
                    }
                case .stopping:
                    TerminalStatusBadge(status: .stopping).help(TerminalStatus.stopping.help)
                case .running:
                    TerminalStatusBadge(status: entry.status).help(entry.status.help)
                    Button("Stop…") { controller.requestStop(entry.id) }
                        .disabled(controller.isBusy || controller.quitPending)
                        .help("Stop Freehand in this tab only. This can interrupt a turn; press Ctrl+D in the terminal to exit cleanly")
                }
            }.padding([.horizontal, .top])
            Text("\(idLine)  ·  \(TextSafety.singleLine(entry.cwd))  ·  FREEHAND_HOME=\(TextSafety.singleLine(entry.freehandHome))")
                .font(.caption.monospaced()).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding([.horizontal, .bottom])
            if let message = entry.ended {
                Text(message)
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding([.horizontal, .bottom])
            }
            Divider()
            TerminalHost(view: entry.view)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
