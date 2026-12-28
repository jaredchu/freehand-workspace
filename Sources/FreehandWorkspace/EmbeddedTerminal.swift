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
    private var promptChanged = true

    /// Independent of the unseen output flag. Even a shown or already marked terminal
    /// can draw or clear a question. Skip inspecting unchanged screens between batches.
    func takePromptChange() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let changed = promptChanged
        promptChanged = false
        return changed
    }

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
        promptChanged = true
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
    /// Freehand redraws its own interface and keeps SwiftTerm's default; a project shell keeps more of its output.
    static let shellScrollback = 5_000
    private var textSizeChanges: AnyCancellable?

    /// Set the font before SwiftTerm computes the initial grid for either kind of PTY.
    /// `textSize` is for tests; the app shares one size.
    convenience init(workspaceFrame frame: CGRect, scrollback: Int = TerminalOptions.default.scrollback,
                     textSize: ConversationTextSize? = nil) {
        let textSize = textSize ?? .shared
        // Only the startup default: a program's own cursor request (DECSCUSR) still applies, and its reset
        // (`CSI 0 SP q`) returns to this steady beam.
        let options = TerminalOptions(cursorStyle: .steadyBar, scrollback: scrollback)
        self.init(frame: frame, font: textSize.font, options: options)
        bellStyle = .none
        // Freehand queries the background when choosing its own palette at startup.
        applyAdwaitaDark()
        follow(textSize)
    }

    /// Resize in place: the same view, PTY, process, scrollback and keyboard focus stay, and SwiftTerm reports the
    /// new grid to the child. The subscription holds the view weakly and ends with it.
    func follow(_ textSize: ConversationTextSize) {
        textSizeChanges = textSize.$points.sink { [weak self] points in
            guard let self, font.pointSize != CGFloat(points) else { return }
            font = ConversationTypography.font(size: CGFloat(points))
        }
    }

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
    /// An explicit request for this run or shell (Activity, Jump to Oldest Unread), consumed when it returns true. Only
    /// then may attaching take the keyboard from a text field such as sidebar search; passive attachment never does.
    var claimsFocus: (() -> Bool)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, wantsFocus?() == true else { return }
        let explicit = claimsFocus?() == true
        guard explicit || !(window.firstResponder is NSTextView) else { return }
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

    // MARK: Finder drops (never registered on Project Terminal)

    var acceptsFileDrop: (() -> Bool)?

    private var canDropFiles: Bool {
        window != nil && window?.attachedSheet == nil && !isHiddenOrHasHiddenAncestor && !visibleRect.isEmpty &&
            acceptsFileDrop?() == true && process.running && !hasMarkedText() &&
            terminalInputStateSnapshot()?.bracketedPasteMode == true
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingDestinationWindow === window, sender.draggingSourceOperationMask.contains(.copy), canDropFiles,
              sender.draggingPasteboard.availableType(from: [.fileURL]) != nil else { return [] }
        return .copy
    }

    /// Reading drag data and moving focus can run other app code. Recheck the
    /// destination immediately before using this view's own paste channel.
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard draggingEntered(sender) == .copy, let window,
              let pastes = ChatFileDrop.pastes(from: sender.draggingPasteboard), canDropFiles, self.window === window,
              window.makeFirstResponder(self), window.firstResponder === self else { return false }
        onPaneClick?()
        guard canDropFiles, window.firstResponder === self else { return false }
        for text in pastes { pasteText(text) }
        return true
    }

    // MARK: Prompt input

    /// Apple Vietnamese keeps the current word marked until a word boundary. SwiftTerm
    /// only displays that word, so commit it with Control-J instead of forwarding Return.
    /// Other input methods may need Return to select a candidate.
    func takeNewlineInput(inputSource: String?) -> String? {
        guard hasMarkedText() else { return "\n" }
        guard let inputSource, inputSource == "com.apple.inputmethod.VietnameseIM" ||
                inputSource.hasPrefix("com.apple.inputmethod.VietnameseIM."),
              let word = attributedSubstring(forProposedRange: markedRange(), actualRange: nil)?.string,
              !word.isEmpty, word.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        unmarkText()
        inputContext?.discardMarkedText()
        return word + "\n"
    }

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

/// What a new-session tab has found of the session its Freehand created (`NewSessionSync`). Display only: the tab ID,
/// reservation, stop and launch rules never use it. Kept without the terminal for a few final looks after the child exits.
struct CreatedSessionSync: Equatable {
    /// Session names that existed before launch. Never claimed.
    let known: Set<String>
    /// The one session Freehand created in the launch folder since launch, while exactly one matches.
    fileprivate(set) var discovered: LocalSession?
    /// Sessions matched so far, to tell when the sidebar should reload.
    fileprivate(set) var matches: [LocalSession] = []
    fileprivate var unrelated: Set<String> = []
    /// Final looks left after the child exits. Each one, listed or not, uses one, so a name that stays unreadable cannot
    /// keep it looking. The looks end earlier once one reads every candidate.
    fileprivate(set) var finalLooks = 0
    /// The first look after exit has listed the folder; later retries only re-read the names it offered.
    fileprivate var fenced = false
    /// Only these names can still be this tab's. Set by the first look after exit (to the names it listed), and by a later
    /// new session launched in this folder after this tab ended (to names listed before that launch, since anything newer
    /// may be that launch's). Both only narrow it. Applied to in-flight results too.
    fileprivate(set) var limit: Set<String>?
    /// The final looks ended with a complete, current read, so `discovered` is a confirmed unique match (or none).
    fileprivate(set) var confirmed = false

    init(known: Set<String>) { self.known = known }

    /// One look as a round takes it now.
    func request(_ plan: NewSessionPlan) -> NewSessionSync.Request {
        NewSessionSync.Request(home: FreehandHome(path: plan.freehandHome), folder: plan.cwd, known: known,
                               unrelated: unrelated, limit: limit)
    }
}

/// A new-session tab whose child has exited. Its terminal (view, PTY and output) is released at once; only the bounded
/// final looks for the session it created remain, so the final title reaches the session list. Removed when they end.
struct FinishingSession: Identifiable {
    let id: String
    /// The ended tab's `EmbeddedTerminal.serial`. A result taken for any other run of the same tab ID is ignored.
    let serial: UInt64
    let plan: NewSessionPlan
    fileprivate(set) var sync: CreatedSessionSync

    var discovered: LocalSession? { sync.discovered }
    var needsSessionSync: Bool { sync.finalLooks > 0 }
}

/// After the shown Freehand exits, the detail column returns to that conversation's History (`selection(in:)`). A new
/// session waits for its final looks (`pending`); only a unique, confirmed match that the sidebar lists under a project
/// it was launched in is shown. Anything else leaves the choice to the user. Never set for a background exit, and
/// dropped as soon as the user navigates, so a late result never changes the selection.
struct ExitReturn: Equatable {
    /// The ended tab's `EmbeddedTerminal.serial`.
    let serial: UInt64
    let tab: String
    /// The resumed session, or a new session's confirmed unique created session once its looks end.
    fileprivate(set) var session: LocalSession?
    /// New session only: its launch plan, for launch-folder membership.
    let fresh: NewSessionPlan?
    /// A new session's final looks are still running.
    fileprivate(set) var pending: Bool

    /// The sidebar selection to show, or nil to let the user choose. Only a session the sidebar lists (not hidden), with
    /// the same reference; a new session's only under a project folder it was launched in (`NewSessionPlan.reserves`).
    func selection(in listing: SessionListing) -> LocalSession.Ref? {
        guard !pending, let session, let listed = listing.visible[session.id], listed.ref == session.ref else { return nil }
        if let fresh, !fresh.reserves(listing.projectInfo(listed.cwd)) { return nil }
        return listed.ref
    }

    enum Step: Equatable {
        /// Nothing to do yet.
        case wait
        /// Ask for a catalog read after the exit, note the commit count, then wait for it.
        case reload
        /// Show this conversation, or let the user choose (nil). The return is then finished.
        case apply(LocalSession.Ref?)
    }

    /// What the window does with this return now. `asked`: the commit count when it asked for a reload after this exit.
    /// A resumed conversation listed now is shown at once. Otherwise (a new session; a resumed one that a Refresh skipped
    /// during a metadata rewrite, or that is hidden) it waits for a catalog committed after the exit before deciding, and
    /// only then gives up. Any navigation meanwhile drops the return, so a late commit moves nothing.
    func step(in listing: SessionListing, asked: Int?, commits: Int, refreshing: Bool) -> Step {
        if pending { return .wait }
        guard let asked else {
            if fresh == nil, let ref = selection(in: listing) { return .apply(ref) }
            return .reload
        }
        guard commits > asked, !refreshing else { return .wait }
        return .apply(selection(in: listing))
    }
}

/// Why the last Freehand failed (a nonzero exit, a signal, or a launch failure). Shown inline until dismissed, while its
/// History offers Resume Here; never for an exit the user asked for (Ctrl+D with status 0, Stop or Quit).
struct ExitFailure: Equatable, Identifiable {
    let id: UInt64
    let tab: String
    let project: String
    let title: String
    let message: String
}

/// One embedded Freehand child. The view (and with it the PTY, its output and any typed draft) is owned by the
/// controller, not by SwiftUI, so switching tabs never stops or relaunches it. A tab exists only while its child does:
/// the controller removes it, and releases the view, as soon as the child has been reaped.
struct EmbeddedTerminal: Identifiable {
    enum State: Equatable {
        case running
        case stopping
    }

    enum Launch: Equatable {
        /// `freehand --resume <id>`; the tab ID is the full session ID.
        case resume(ResumeController.Target, ResumePlan)
        /// Bare `freehand` in a folder; the tab ID is a local `new-N`, never a session ID and never passed to the CLI.
        case fresh(ResumeController.NewTarget, NewSessionPlan)
    }

    /// Full session ID for a resume, or a local `new-N` for a new session. Never changes.
    let id: String
    /// Unique for every launch in this controller, also when a session ID is resumed again. Late results and shells
    /// refer to a run by it, never by a view address that a later view could reuse.
    let serial: UInt64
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
    /// New session only, when the session names could be listed before launch (otherwise nothing is ever matched).
    fileprivate(set) var sync: CreatedSessionSync?

    /// New session only: session names that existed before launch, or nil when they could not be listed.
    var knownSessions: Set<String>? { sync?.known }
    /// New session only: the one session Freehand created in this folder since launch, while exactly one matches.
    var discovered: LocalSession? { sync?.discovered }
    /// Its created session is looked for while the child runs (and, after exit, by its `FinishingSession`).
    var needsSessionSync: Bool { sync != nil }

    /// A pending question takes the badge, not the unread queue or completion alert.
    var hasUnreadTurn: Bool { state == .running && !turn.isRunning && turn.unread }
    var showsNewOutput: Bool { unseenOutput && !hasUnreadTurn }

    /// What every view shows for this tab. Stopping always wins.
    var status: TerminalStatus {
        switch state {
        case .stopping: return .stopping
        case .running:
            switch turn.question {
            case .waiting: return .waiting
            case .question: return .question
            case nil: return turn.isRunning ? .running : (turn.unread ? .unread : .live)
            }
        }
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
        case .waiting: return .orange
        case .question: return .teal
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
        is, and it could be the one you chose. Show that new session (its sidebar row or Activity), exit Freehand there \
        (Ctrl+D) or stop it, then try again.
        """
    }

    @Published private(set) var phase = Phase.idle { didSet { updateWindowGuard() } }
    /// Tabs in opening order: running and stopping children. A tab is removed as soon as its child has been reaped.
    @Published private(set) var terminals: [EmbeddedTerminal] = [] {
        didSet {
            updateWindowGuard()
            updateActivity()
            updateUnread()
            updateTurnPolling()
            updateSessionSync()
        }
    }
    /// New-session tabs that ended and still take their final looks. No terminal, no row, no Activity entry.
    @Published private(set) var finishing: [FinishingSession] = [] { didSet { updateSessionSync() } }
    /// Where the detail column returns after the shown Freehand exited. The window applies it and then calls
    /// `finishReturn`; any navigation drops it first.
    @Published private(set) var exitReturn: ExitReturn?
    /// The last unexpected exit, shown inline until dismissed or until that tab runs again.
    @Published var exitFailure: ExitFailure?
    /// Counts every Freehand exit, so the session list is reloaded with what it wrote.
    @Published private(set) var exits = 0
    /// The tab shown in the detail pane, or nil for the history of the sidebar selection. Showing a tab clears its
    /// new-output mark and starts a new visibility generation for it, so output notifications still queued from
    /// before it was shown are discarded. While the app is active it also clears the tab's unread turn.
    @Published private(set) var selectedID: String? {
        didSet {
            // Navigation means the conversation, never an implicit command prompt.
            if shellInput != nil { shellInput = nil }
            if shownShell != nil { shownShell = nil }
            // An explicit focus request belongs to the navigation that made it; `select(_:focus:)` sets it afterwards.
            focusRequest = nil
            // Showing any tab (chosen, launched or deduplicated) supersedes a pending return to History.
            if selectedID != nil, exitReturn != nil { exitReturn = nil }
            if let id = selectedID, let index = terminals.firstIndex(where: { $0.id == id }) {
                if id != oldValue { terminals[index].view.activity.invalidate() }
                if terminals[index].unseenOutput { terminals[index].unseenOutput = false }
            }
            acknowledgeShownTurn()
            updateActivity()
        }
    }
    /// A project shell whose Freehand has exited, shown on its own in the detail pane (chosen from Activity, or kept in
    /// front when its Freehand exited while only the shell was displayed or had the keyboard).
    @Published private(set) var shownShell: UInt64?
    /// An explicit request (Activity, Jump to Oldest Unread) that one run's terminal (`EmbeddedTerminal.serial`) or one
    /// shell (`ProjectShell.id`) take the keyboard once attached, even from a text field such as sidebar search. Consumed
    /// when granted (`claimFocus`); any other navigation drops it, so passive updates never move focus out of a field.
    private(set) var focusRequest: UInt64?

    /// What the detail column displays for one run, as reported by the view. Selection alone does not say this: a compact
    /// window shows only the shell, and a hidden shell is not shown at all.
    struct DisplayedPanes: Equatable {
        /// The run (`EmbeddedTerminal.serial`).
        let owner: UInt64
        /// Freehand's own terminal is on screen.
        let freehand: Bool
        /// The shell pane on screen, if any (`ProjectShell.id`).
        let shell: UInt64?
    }
    @Published private(set) var displayed: DisplayedPanes?
    /// The app is active. While it is not, the selected tab counts as not shown, so a turn finishing then is unread until
    /// the app is active again. The workspace reports changes; tests set it directly.
    @Published private(set) var appActive = true
    /// The Freehand child a pending Stop… confirmation is for. Pinned by tab ID, never "the selected one".
    @Published private(set) var stopConfirmation: String?
    /// A pending End Terminal… confirmation, pinned to one shell (`ProjectShell.id`).
    struct ShellStop: Identifiable {
        let id: UInt64
    }
    @Published private(set) var shellStop: ShellStop?
    /// Explicit shell activation (`ProjectShell.id`), distinct from a shell that is merely visible.
    @Published private(set) var shellInput: UInt64?
    @Published private(set) var shellCheck: UUID? { didSet { updateWindowGuard() } }
    /// Project shells by their own ID. A shell keeps running when its Freehand exits; it is then on its own (no owner).
    @Published private(set) var shells: [UInt64: ProjectShell] = [:] {
        didSet { updateWindowGuard() }
    }
    /// Shared by tabs and shells, never reused.
    fileprivate var serials: UInt64 = 0
    fileprivate func nextSerial() -> UInt64 {
        serials &+= 1
        return serials
    }
    var loginShell: @Sendable () -> String? = { ProjectShell.loginShell() }
    /// A quit is waiting for children to be reaped or for the Terminal hand-off to return.
    @Published private(set) var quitPending = false
    /// Counts new-session tabs that ended, so the session list can be reloaded to show what Freehand created.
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
    /// An Activity item chosen from the menu bar.
    let activate = PassthroughSubject<ActivityItem.Target, Never>()
    // Window supplies visible saved results for both Activity menus; these never enter the Dock/alerts queue.
    @Published var scheduledActivity: [ScheduledActivity] = []
    let openScheduled = PassthroughSubject<ScheduledActivity.ID, Never>()
    let reviewScheduled = PassthroughSubject<Set<ScheduledActivity.ID>, Never>()
    private(set) var unreadOrder = UnreadOrder()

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
    var canSwitch: Bool {
        phase == .idle && stopConfirmation == nil && shellStop == nil && shellCheck == nil && !quitPending &&
            !settingsSaves.deletingSession
    }

    /// Any embedded child that has not been reaped yet.
    var hasChild: Bool { !terminals.isEmpty || shells.values.contains { $0.live } }

    func entry(_ id: String) -> EmbeddedTerminal? { terminals.first { $0.id == id } }

    /// An ended new-session tab still taking its final looks.
    func finishing(_ id: String) -> FinishingSession? { finishing.first { $0.id == id } }

    /// The session's own resume tab, else the newest new-session tab whose created session it was found to be, wherever
    /// that tab was launched. The sidebar uses `tab(forSession:in:)`, which also applies launch-folder membership.
    func tab(forSession id: String) -> EmbeddedTerminal? {
        entry(id) ?? terminals.last { $0.discovered?.id == id }
    }

    /// Every session new-session tabs currently match (each tab's confirmed matches, once per ID, including ended tabs
    /// still taking their final looks), whether or not one is shown as the tab's own. The session list reconciles its
    /// committed catalog against them.
    var syncedSessions: [LocalSession] {
        var seen = Set<String>()
        let matches = terminals.flatMap { $0.sync?.matches ?? [] } + finishing.flatMap(\.sync.matches)
        return matches.filter { seen.insert($0.id).inserted }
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
        terminals.first { $0.isNewSession(in: info) }
    }

    /// Captures a folder off the main actor.
    private func capture(_ path: String) async -> FolderInfo {
        let captureFolder = captureFolder
        return await Task.detached(priority: .userInitiated) { captureFolder(path) }.value
    }

    /// Shows a tab (nil: the history). Refused while switching is held or for an unknown tab.
    /// Explicitly choosing the tab already shown gives its attached terminal keyboard focus again, since the
    /// container does not re-attach (or refocus) an unchanged view. With `focus` (Activity, Jump to Oldest Unread) the
    /// newly attached terminal also takes the keyboard from a text field such as sidebar search, whose text is kept.
    /// Without `refocus` (choosing the tab's own shell) reselecting never hands the keyboard to Freehand.
    @discardableResult
    func select(_ id: String?, focus: Bool = false, refocus: Bool = true) -> Bool {
        guard canSwitch, id.map({ entry($0) != nil }) ?? true else { return false }
        let reselected = id != nil && id == selectedID
        exitReturn = nil  // the user's own navigation wins over a pending return
        selectedID = id
        if focus, let entry = selected { focusRequest = entry.serial }
        // A second Activity choice can cancel a pending shell switch while this conversation is still mounted.
        // SwiftUI won't attach it again, even though the controller's selection changed in between.
        if refocus, reselected || focus, let view = terminal, let window = view.window {
            if window.makeFirstResponder(view) { focusRequest = nil }
        }
        return true
    }

    /// Grants a pending explicit focus request for this run or shell once, and consumes it.
    func claimFocus(_ id: UInt64) -> Bool {
        guard focusRequest == id else { return false }
        focusRequest = nil
        return true
    }

    /// The view reports what it displays for the selected run (nil when it shows nothing for `owner` any more).
    func reportDisplayed(_ panes: DisplayedPanes?, owner: UInt64) {
        if let panes {
            if displayed != panes { displayed = panes }
        } else if displayed?.owner == owner {
            displayed = nil
        }
    }

    /// Freehand's own terminal of this run is displayed: it is selected, and a compact window does not show only its shell.
    func showsFreehand(_ entry: EmbeddedTerminal) -> Bool {
        guard selectedID == entry.id else { return false }
        guard let displayed, displayed.owner == entry.serial else { return true }  // not laid out yet
        return displayed.freehand
    }

    /// This shell's pane is displayed: on its own, or beside (or instead of) its selected Freehand.
    func showsShell(_ shell: ProjectShell) -> Bool {
        if shownShell == shell.id { return true }
        guard let owner = shell.owner, selected?.serial == owner else { return false }
        guard let displayed, displayed.owner == owner else { return shell.visible }  // not laid out yet
        return displayed.shell == shell.id
    }

    /// Activity (toolbar, Workspace menu): shows the chosen conversation or shell and gives it the keyboard. The entry is
    /// checked first, so a stale one (ended since the menu was built) changes nothing: no navigation, no read mark.
    @discardableResult
    func choose(_ target: ActivityItem.Target) -> Bool {
        switch target {
        case .conversation(let id):
            guard entry(id) != nil else { return false }
            return select(id, focus: true)
        case .shell(let id):
            return selectShell(id)
        }
    }

    /// The window applied the return (or gave the choice to the user). Only for the same exit.
    func finishReturn(_ serial: UInt64) {
        if exitReturn?.serial == serial { exitReturn = nil }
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
        let fenced = finishing.filter { $0.plan.reserves(plan.folderInfo) }.map(\.serial)
        for serial in fenced {
            if let known, let index = finishing.firstIndex(where: { $0.serial == serial }) {
                finishing[index].sync.limit = finishing[index].sync.limit?.intersection(known) ?? known
            } else {
                endFinalLooks(serial, confirmed: false)
            }
        }
        newCount += 1
        spawn(id: "new-\(newCount)", launch: .fresh(target, plan), arguments: plan.embeddedArguments,
              environment: plan.embeddedEnvironment(from: environment()), knownSessions: known)
    }

    private func spawn(id: String, launch: EmbeddedTerminal.Launch, arguments: [String], environment: [String],
                       knownSessions: Set<String>? = nil, resumedFolder: FolderIdentity? = nil) {
        // A failure reported for an earlier run of this tab no longer describes it.
        if exitFailure?.tab == id { exitFailure = nil }
        let view = FreehandTerminalView(workspaceFrame: CGRect(x: 0, y: 0, width: 800, height: 480))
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
        let serial = nextSerial()
        view.wantsFocus = { [weak self, weak view] in
            guard let self, let view else { return false }
            return terminal === view && shellInput == nil
        }
        view.claimsFocus = { [weak self] in self?.claimFocus(serial) ?? false }
        view.onPaneClick = { [weak self, weak view] in
            guard let self, let view, terminal === view, shellInput != nil else { return }
            shellInput = nil
        }
        view.acceptsFileDrop = { [weak self, weak view] in
            guard let self, let view, canSwitch, let selected else { return false }
            return selected.view === view && selected.state == .running
        }
        view.registerForDraggedTypes([.fileURL])
        view.watchOutput()
        var entry = EmbeddedTerminal(id: id, serial: serial, launch: launch, view: view, state: .running)
        view.linkDirectory = entry.cwd
        entry.resumedFolder = resumedFolder
        entry.sync = knownSessions.map(CreatedSessionSync.init(known:))
        terminals.append(entry)
        selectedID = id
        view.startProcess(executable: ResumePlan.embeddedLauncher, args: arguments, environment: environment)
    }

    /// Marks a tab that is not shown as having new output. Found by view identity, so a late notification for an ended
    /// tab, or one that is shown now, changes nothing. A notification from an earlier visibility generation (the tab was
    /// shown after that output arrived, even if hidden again since) is discarded too.
    func noteOutput(_ view: FreehandTerminalView, generation: UInt64) {
        guard view.activity.isCurrent(generation),
              let index = terminals.firstIndex(where: { $0.view === view }),
              terminals[index].id != selectedID, !terminals[index].unseenOutput else { return }
        terminals[index].unseenOutput = true
    }

    private func updateActivity() {
        for entry in terminals {
            entry.view.activity.setArmed(entry.id != selectedID && !entry.unseenOutput)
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
        var promptChanged = false
        var previousQuestion: QuestionPrompt?
    }

    /// Every terminal is reachable independently of the sidebar. Recheck the guard at dispatch
    /// because a launch, stop or quit may have started while the menu was visible.
    var oldestUnread: EmbeddedTerminal? {
        guard canSwitch, let id = unreadOrder.ids.first else { return nil }
        return entry(id)
    }

    /// Unread tab IDs, oldest first.
    var unreadIDs: [String] { unreadOrder.ids }

    private func updateUnread() {
        let count = unreadOrder.ids.count
        let added = unreadOrder.update(terminals.compactMap { $0.hasUnreadTurn ? $0.id : nil })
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
                              seen: isAttended(entry.id), visits: entry.view.turnVisits,
                              promptChanged: entry.view.activity.takePromptChange(), previousQuestion: entry.turn.question)
        }
        guard !targets.isEmpty else { return true }
        let probe = probeTurn
        let samples = await Task.detached(priority: .utility) { () -> [(TurnSample, QuestionPrompt?)] in
            var roots: [String: [String]] = [:]
            return targets.map { target in
                let home = target.freehandHome
                let resolved = roots[home] ?? TurnProbe.sessionRoots(freehandHome: home)
                roots[home] = resolved
                let turn = probe(TurnProbe.Request(pid: target.pid, sessionRoots: resolved))
                let question = target.promptChanged ? QuestionPrompt.sample(target.view) : target.previousQuestion
                return (turn, question)
            }
        }.value
        guard generation == turnPollGeneration, !Task.isCancelled else { return false }
        for (target, (turn, question)) in zip(targets, samples) {
            applyTurn(turn, question: question, to: target)
        }
        return true
    }

    /// Applies a sample only if its tab is still the same running child: same tab ID and view, process still running
    /// with the same positive ID. A tab closed, ended, stopping or replaced since changes nothing, and unchanged state is
    /// not republished. The sample counts as seen if the tab was shown at any time during this round.
    func applyTurn(_ sample: TurnSample, question: QuestionPrompt? = nil, to target: TurnTarget) {
        guard let index = terminals.firstIndex(where: { $0.view === target.view }), terminals[index].id == target.id,
              terminals[index].state == .running, target.view.process.running,
              target.view.process.shellPid == target.pid else { return }
        var turn = terminals[index].turn
        let seen = target.seen || isAttended(target.id) || target.visits != target.view.turnVisits
        if turn.observe(sample, seen: seen, question: question) { terminals[index].turn = turn }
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
        func renamed(_ sync: inout CreatedSessionSync) -> Bool {
            func matches(_ session: LocalSession) -> Bool {
                session.ref == saved.ref && session.directory == saved.directory
            }
            var changed = false
            if let found = sync.discovered, matches(found) {
                sync.discovered = found.withTitle(saved.title)
                changed = true
            }
            if let j = sync.matches.firstIndex(where: matches) {
                sync.matches[j] = sync.matches[j].withTitle(saved.title)
                newSessionsChanged &+= 1
                changed = true
            }
            return changed
        }
        for i in terminals.indices {
            guard var sync = terminals[i].sync, renamed(&sync) else { continue }
            terminals[i].sync = sync
        }
        for i in finishing.indices {
            var sync = finishing[i].sync
            if renamed(&sync) { finishing[i].sync = sync }
        }
    }

    // MARK: Created sessions

    /// One new-session tab as it was when a round started. Internal so tests can deliver late or stale results.
    struct SyncTarget {
        let id: String
        /// The run it was taken for (`EmbeddedTerminal.serial`), live or finishing.
        let serial: UInt64
        let request: NewSessionSync.Request
        /// The round is the final one after the child ended.
        let final: Bool
        var titleRevision: UInt64 = 0
    }

    /// Looking for created sessions runs only while a live new-session tab or a finishing one needs it.
    var isSyncingSessions: Bool { sessionSync != nil }

    private func updateSessionSync() {
        let needed = terminals.contains(where: \.needsSessionSync) || finishing.contains(where: \.needsSessionSync)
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
        let live = terminals.compactMap { entry -> SyncTarget? in
            guard case .fresh(_, let plan) = entry.launch, let sync = entry.sync else { return nil }
            return SyncTarget(id: entry.id, serial: entry.serial, request: sync.request(plan), final: false,
                              titleRevision: titleRevision)
        }
        let ended = finishing.filter(\.needsSessionSync).map { record in
            SyncTarget(id: record.id, serial: record.serial, request: record.sync.request(record.plan), final: true,
                       titleRevision: titleRevision)
        }
        return live + ended
    }

    /// Applies a round's result only to the same run (tab ID and serial), live or finishing, while it still looks for its
    /// session. Publishes only real changes; a changed set of matches (a new one, a new title) asks the session list to
    /// reload.
    ///
    /// After the child exits, each look uses one of `finalSyncLooks`; the looks end once one reads every candidate. The
    /// first look after exit that lists the folder fences the tab to the names it listed, so a retry re-reads only those
    /// (another folder's session still being written, its own metadata half-written) and never claims a name that
    /// appeared later. A later launch in this folder narrows the fence further (`startNew`), also while a look is in flight.
    func applySync(_ result: NewSessionSync.Result?, to target: SyncTarget) {
        let stale = target.titleRevision != titleRevision
        if let index = terminals.firstIndex(where: { $0.serial == target.serial && $0.id == target.id }) {
            guard var sync = terminals[index].sync else { return }
            if apply(result, stale: stale, to: &sync) { terminals[index].sync = sync }
            return
        }
        guard let index = finishing.firstIndex(where: { $0.serial == target.serial && $0.id == target.id }),
              finishing[index].needsSessionSync else { return }
        var sync = finishing[index].sync
        // Even a pre-rename scan fixes the first post-exit candidate set. Discarding that
        // listing would let a later session appear to belong to an already ended tab.
        if let result, target.final && !sync.fenced {
            sync.fenced = true
            sync.limit = sync.limit?.intersection(result.candidates) ?? result.candidates
        }
        _ = apply(result, stale: stale, to: &sync)
        var done: Bool?
        if target.final {
            sync.finalLooks -= 1
            if !stale && result?.complete == true {
                done = true
            } else if sync.finalLooks <= 0 {
                done = false
            }
        }
        finishing[index].sync = sync
        if let done { endFinalLooks(target.serial, confirmed: done) }
    }

    /// Applies matches unless the result predates a rename. True when anything changed.
    private func apply(_ result: NewSessionSync.Result?, stale: Bool, to sync: inout CreatedSessionSync) -> Bool {
        guard var result, !stale else { return false }
        var changed = false
        // A result taken before the tab was fenced (by a later launch, or by its first look after exit): names outside
        // the fence may be that launch's, or may have appeared since.
        if let limit = sync.limit { result.matches.removeAll { !limit.contains($0.id) } }
        if !result.unrelated.isSubset(of: sync.unrelated) {
            sync.unrelated.formUnion(result.unrelated)
            changed = true
        }
        if result.matches != sync.matches {
            sync.matches = result.matches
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
            shown = match.id == sync.discovered?.id ? match : nil
        } else {
            shown = sync.discovered
        }
        if shown != sync.discovered {
            sync.discovered = shown
            changed = true
        }
        return changed
    }

    /// The final looks of an ended new-session tab are over: the record goes, and a return waiting for it gets the
    /// created session only when the last look was complete and current (`confirmed`) and found exactly one.
    private func endFinalLooks(_ serial: UInt64, confirmed: Bool) {
        guard let index = finishing.firstIndex(where: { $0.serial == serial }) else { return }
        let record = finishing.remove(at: index)
        guard var target = exitReturn, target.serial == serial, target.pending else { return }
        target.pending = false
        target.session = confirmed ? record.sync.discovered : nil
        exitReturn = target
    }

    /// Callbacks find their tab by view identity, so a late callback from an earlier run (also of the same session ID)
    /// changes nothing. The tab is removed and its view released at once. A background exit changes nothing else; the
    /// shown tab returns to its conversation's History (`exitReturn`). A live project shell stays, on its own.
    private func childEnded(_ view: FreehandTerminalView, code: Int32?, failure: String?) {
        guard let index = terminals.firstIndex(where: { $0.view === view }) else { return }
        let entry = terminals[index]
        let stopped = entry.state == .stopping
        let foreground = selectedID == entry.id
        // The user is in this run's shell: a compact window displays only it, or it has the keyboard, or Activity chose
        // it and its view has not attached yet (the explicit request for this exact shell is still outstanding). It stays
        // in front on its own, with its draft, instead of being replaced by History.
        let kept: UInt64? = {
            guard foreground, let shell = shell(for: entry), shell.visible, shell.state == .running else { return nil }
            let alone = displayed?.owner == entry.serial && displayed?.freehand == false && displayed?.shell == shell.id
            let focused = shell.view.window.map { $0.firstResponder === shell.view } ?? false
            let chosen = shellInput == shell.id && focusRequest == shell.id
            return alone || focused || chosen ? shell.id : nil
        }()
        // Clearing the selection drops the request; the standalone shell takes it over when it attaches.
        let pendingFocus = kept != nil && focusRequest == kept
        if displayed?.owner == entry.serial { displayed = nil }
        view.stopWatchingOutput()  // lifetime change: pending output notifications are stale
        if stopConfirmation == entry.id { stopConfirmation = nil }
        releaseShell(of: entry)
        if case .fresh(_, let plan) = entry.launch, var sync = entry.sync {
            sync.finalLooks = max(1, finalSyncLooks)
            finishing.append(FinishingSession(id: entry.id, serial: entry.serial, plan: plan, sync: sync))
        }
        terminals.remove(at: index)
        if foreground, let kept {
            selectedID = nil
            shownShell = kept
            shellInput = kept
            if pendingFocus { focusRequest = kept }
        } else if foreground {
            selectedID = nil
            switch entry.launch {
            case .resume(let target, _):
                exitReturn = ExitReturn(serial: entry.serial, tab: entry.id, session: target.session, fresh: nil, pending: false)
            case .fresh(_, let plan):
                exitReturn = ExitReturn(serial: entry.serial, tab: entry.id, session: nil, fresh: plan,
                                        pending: finishing.contains { $0.serial == entry.serial })
            }
        }
        if !stopped, !quitPending, failure != nil || code != 0 {
            exitFailure = ExitFailure(id: entry.serial, tab: entry.id, project: entry.projectName, title: entry.title,
                                      message: failure ?? exitMessage(code))
        }
        if entry.isNew { newSessionsEnded += 1 }
        exits &+= 1
        answerQuitIfDrained()
    }

    private func answerQuitIfDrained() {
        guard quitPending, !hasChild else { return }
        if case .openingTerminal = phase { return }
        quitPending = false
        replyToQuit(true)
    }

    /// Why an exit the user did not ask for happened.
    func exitMessage(_ code: Int32?) -> String {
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

    /// ⌘Q and closing the last window. A pending check, confirmation or re-check is always dropped first, so
    /// nothing launches during or after the quit dialog. Live children (including shells, also those whose Freehand has
    /// exited) stop only after one confirmation, and quitting waits until every one has been reaped. `confirm` gets the
    /// Freehand tabs that are running or own a running shell; `runningShells` has every running shell. A committed
    /// Terminal hand-off (never concurrent with embedded children) is waited for as well.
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
        let running = terminals.filter { $0.state == .running || shell(for: $0)?.state == .running }
        if !running.isEmpty || !runningShells.isEmpty, !confirm(running) { return .terminateCancel }
        previous?.remember(running.filter { $0.state == .running })
        guard hasChild else { return .terminateNow }  // they may have exited while the alert was open
        quitPending = true
        stopConfirmation = nil
        shellStop = nil
        for entry in terminals where entry.state == .running { stop(entry.id) }
        for id in shells.keys.sorted() { stopShell(id) }
        return .terminateLater  // answered when the last child is reaped
    }

    /// One line naming a Freehand in the Stop and Quit confirmations. Never a path, since its project may be hidden: the
    /// session ID of a resume, else the new session's project, title and the distinction Activity shows for it.
    func confirmationName(_ entry: EmbeddedTerminal) -> String {
        if let id = entry.sessionID { return "session \(id)" }
        let name = "the new session \(TextSafety.singleLine(entry.projectName)) / \(TextSafety.singleLine(entry.title))"
        guard let distinction = activityItems.first(where: { $0.target == .conversation(entry.id) })?.distinction else {
            return name
        }
        return "\(name) (\(distinction))"
    }

    /// The Stop… confirmation for one tab ID.
    func stopMessage(_ id: String) -> String {
        let name = entry(id).map(confirmationName) ?? "this session"
        return "Stopping sends SIGTERM to Freehand in \(name) only and can interrupt a turn in progress. To exit cleanly, cancel and press Ctrl+D in its terminal."
    }

    /// The Quit confirmation for the Freehand runs `prepareToQuit` lists and every running shell. No paths.
    func quitMessage(_ entries: [EmbeddedTerminal]) -> (title: String, message: String) {
        let names = entries.map(confirmationName)
        let count = runningShells.count
        guard count > 0 else {
            return (entries.count == 1 ? "Freehand is still running" : "Freehand is running in \(entries.count) sessions",
                    """
                    Quitting stops Freehand in \(names.joined(separator: ", ")) \
                    and can interrupt a turn in progress. The app quits after every one has ended.
                    To exit cleanly, choose Keep Running and press Ctrl+D in each terminal.
                    """)
        }
        let sessions = entries.filter { $0.state == .running }.count
        return ("Quit Freehand Workspace?",
                """
                Freehand sessions: \(sessions) · Project terminals: \(count) (including hidden ones and those \
                whose Freehand has exited).
                Quitting can interrupt running commands.\n
                \(names.joined(separator: "\n"))
                """)
    }

    /// Every project shell that is running (not stopping or ended), with or without its Freehand.
    var runningShells: [ProjectShell] {
        shells.values.filter { $0.state == .running }.sorted { $0.id < $1.id }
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

// MARK: Project terminals

extension ResumeController {
    /// The shell opened beside this run of Freehand, while that run lasts.
    func shell(for entry: EmbeddedTerminal) -> ProjectShell? {
        shells.values.first { $0.owner == entry.serial }
    }

    /// A shell whose Freehand has exited, shown on its own.
    var shownLoneShell: ProjectShell? { shownShell.flatMap { shells[$0] } }

    func showShell(_ entry: EmbeddedTerminal, visible: Bool) {
        guard canSwitch, selected?.serial == entry.serial, let shell = shell(for: entry) else { return }
        shellInput = visible ? shell.id : nil
        // Hiding withdraws an Activity choice not yet granted, so a later ordinary show never takes it from a text field.
        if !visible, focusRequest == shell.id { focusRequest = nil }
        shells[shell.id]?.visible = visible
    }

    /// Activity: shows a live shell and gives it the keyboard. One beside a running Freehand is shown in its tab's right
    /// column (also a hidden one); one whose Freehand has exited is shown on its own. Never starts anything.
    @discardableResult
    func selectShell(_ id: UInt64) -> Bool {
        // Checked before any navigation: an ended or stopping shell (its Freehand may still run) never switches
        // conversations. A stopping shell refuses the keyboard, so choosing it could only hand input to another pane.
        guard canSwitch, let shell = shells[id], shell.state == .running else { return false }
        if let owner = shell.owner {
            // Never refocus Freehand on the way: the keyboard goes only to this shell, once it can take it.
            guard let tab = terminals.first(where: { $0.serial == owner }), select(tab.id, refocus: false) else {
                return false
            }
            shells[id]?.visible = true
        } else {
            exitReturn = nil
            selectedID = nil
            shownShell = id
        }
        shellInput = id
        focusRequest = id
        if let window = shell.view.window, window.makeFirstResponder(shell.view) { focusRequest = nil }
        return true
    }

    /// Checking the folder must not hang keyboard input. A late result cannot launch
    /// after Quit, in a later run of the same session, or into a now-hidden project.
    func openShell(_ entry: EmbeddedTerminal, store: SessionStore, restart: Bool = false) {
        guard canSwitch, selected?.serial == entry.serial, store.permitsShell(entry) else { return }
        let ownerSerial = entry.serial
        if let existing = shell(for: entry), !restart || existing.live {
            showShell(entry, visible: true)
            return
        }
        guard store.canLaunchShell else { return }
        let check = UUID(), folder = entry.cwd, expected = entry.launchFolder, resolve = loginShell
        shellCheck = check
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                try ProjectShell.check(cwd: folder, expected: expected, shell: resolve())
            }.result
            guard let self, shellCheck == check else { return }
            shellCheck = nil
            guard canSwitch, let owner = selected, owner.serial == ownerSerial, owner.state == .running,
                  store.canLaunchShell, store.permitsShell(owner), shell(for: owner)?.live != true else { return }
            do {
                let executable = try result.get()
                if let ended = shell(for: owner) { shells[ended.id] = nil }
                let id = nextSerial()
                let view = WorkspaceTerminalView(workspaceFrame: CGRect(x: 0, y: 0, width: 480, height: 400),
                                                 scrollback: WorkspaceTerminalView.shellScrollback)
                view.linkDirectory = folder
                view.wantsFocus = { [weak self, weak view] in
                    guard let self, let view, shellInput == id, shells[id]?.view === view,
                          shells[id]?.state == .running else { return false }
                    return selected?.serial == ownerSerial || shownShell == id
                }
                view.claimsFocus = { [weak self] in self?.claimFocus(id) ?? false }
                view.onPaneClick = { [weak self] in
                    guard let self, shellInput != id, shells[id]?.state == .running,
                          selected?.serial == ownerSerial || shownShell == id else { return }
                    shellInput = id
                }
                view.onExit = { [weak self, weak view] code in
                    guard let view else { return }
                    self?.shellEnded(id, view: view, message: code.map { "Shell exited (\($0))." } ?? "Shell ended.")
                }
                view.onLaunchFailure = { [weak self, weak view] _ in
                    guard let view else { return }
                    self?.shellEnded(id, view: view, message: "Could not start the shell.")
                }
                shellInput = id
                shells[id] = ProjectShell(id: id, view: view, executable: executable, cwd: folder, owner: ownerSerial,
                                          projectName: owner.projectName, title: owner.title)
                // env -C fails closed if it cannot enter the folder. No shell command string.
                view.startProcess(executable: ResumePlan.embeddedLauncher, args: ["-C", folder, executable, "-l"],
                                  environment: owner.shellEnvironment(from: environment(), executable: executable))
            } catch {
                self.error = "Can't open project terminal. \(error.localizedDescription)"
            }
        }
    }

    /// Removes the ended shell beside this tab.
    func dismissShell(_ entry: EmbeddedTerminal) {
        guard canSwitch, let shell = shell(for: entry), !shell.live else { return }
        if shellInput == shell.id { shellInput = nil }
        shells[shell.id] = nil
    }

    /// Asks to end one running shell, with or without its Freehand.
    func requestShellStop(_ id: UInt64) {
        guard canSwitch, shells[id]?.state == .running else { return }
        shellStop = ShellStop(id: id)
    }

    func cancelShellStop() { shellStop = nil }

    /// The confirmation's own shell, never the one shown now.
    func confirmShellStop(_ id: UInt64) {
        guard shellStop?.id == id else { return }
        shellStop = nil
        stopShell(id)
    }

    /// Freehand exited: its live shell keeps running on its own (no owner, so no later run or other conversation ever
    /// adopts it); an ended one is dropped with the tab.
    fileprivate func releaseShell(of entry: EmbeddedTerminal) {
        guard var shell = shell(for: entry) else { return }
        if shellInput == shell.id { shellInput = nil }
        if shellStop?.id == shell.id, !shell.live { shellStop = nil }
        guard shell.live else {
            shells[shell.id] = nil
            return
        }
        shell.owner = nil
        shells[shell.id] = shell
    }

    private func stopShell(_ key: UInt64) {
        guard var shell = shells[key], shell.state == .running else { return }
        shell.state = .stopping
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

    private func terminateShell(_ key: UInt64, view: WorkspaceTerminalView, pid: pid_t) {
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

    /// Found by ID and view, so a late callback changes nothing. A shell beside a running Freehand stays ended in its
    /// column (Restart or Dismiss). A shell on its own is removed at once; if it was shown, History is shown again.
    private func shellEnded(_ key: UInt64, view: WorkspaceTerminalView, message: String) {
        guard var shell = shells[key], shell.view === view, shell.live else { return }
        if shellStop?.id == key { shellStop = nil }
        if shell.owner == nil {
            if shellInput == key { shellInput = nil }
            if shownShell == key { shownShell = nil }
            if focusRequest == key { focusRequest = nil }
            shells[key] = nil
        } else {
            shell.state = .ended(shell.state == .stopping ? "Terminal stopped." : message)
            shells[key] = shell
        }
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
            let text = owner.quitMessage(entries)
            alert.messageText = text.title
            alert.informativeText = text.message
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
    private var keyMonitor: Any?
    var toggleProjectTerminal: (() -> Void)?

    /// Match the printed character rather than reserving an unrelated key on other layouts.
    static func isProjectTerminalKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
        guard modifiers == .control || modifiers == [.control, .shift] else { return false }
        return event.charactersIgnoringModifiers == "`" || event.charactersIgnoringModifiers == "~"
    }

    /// Freehand 0.1.5 binds Control-J to the same newline action as Option-Return.
    /// Legacy terminal encoding can otherwise make Shift-Return look like plain Return.
    static func isNewlineKey(_ event: NSEvent) -> Bool {
        (event.keyCode == kVK_Return || event.keyCode == kVK_ANSI_KeypadEnter) &&
            event.modifierFlags.intersection([.shift, .control, .option, .command]) == .shift
    }

    // SwiftTerm 1.99.6 doesn't expose keyDown for overriding. Intercept only while this
    // container is attached; leave other fields and other windows alone.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        guard window != nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window, window.isKeyWindow,
                  event.window == nil || event.window === window,
                  let shown, shown.superview === self, window.firstResponder === shown,
                  shown.process.running else { return event }
            // Handle both spellings before SwiftTerm can encode the chord as terminal input.
            if let toggleProjectTerminal, Self.isProjectTerminalKey(event), !shown.hasMarkedText() {
                if !event.isARepeat { toggleProjectTerminal() }
                return nil
            }
            guard let prompt = shown as? FreehandTerminalView, Self.isNewlineKey(event),
                  let input = prompt.takeNewlineInput(inputSource: prompt.inputContext?.selectedKeyboardInputSource)
            else { return event }
            prompt.send(txt: input)
            return nil
        }
    }

    func show(_ view: WorkspaceTerminalView) {
        // A live shell can move directly from a split/compact pane to a standalone host.
        // SwiftUI may update the outgoing host once more before dismantling it. Don't let
        // that update take the same view back from its new host and then detach it.
        guard shown !== view else { return }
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
    var toggleProjectTerminal: (() -> Void)? = nil
    func makeNSView(context: Context) -> TerminalContainer { TerminalContainer() }
    func updateNSView(_ container: TerminalContainer, context: Context) {
        container.toggleProjectTerminal = toggleProjectTerminal
        container.show(view)
    }
    static func dismantleNSView(_ container: TerminalContainer, coordinator: ()) { container.detach() }
}

/// A question mark, unread check or dot in the status color. Decoration; the badge or row carries the label.
struct TerminalStatusGlyph: View {
    let status: TerminalStatus

    var body: some View {
        Group {
            if status == .waiting || status == .question {
                Image(systemName: status == .waiting ? "questionmark.circle.fill" : "questionmark.circle").font(.system(size: 10, weight: .bold))
            } else if status == .unread {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 9, weight: .bold))
            } else {
                Circle().frame(width: 6, height: 6)
            }
        }
        .foregroundStyle(status.color)
        .accessibilityHidden(true)
    }
}

/// Compact session status in the sidebar; the conversation header is reserved for actions.
struct TerminalStatusBadge: View {
    let status: TerminalStatus

    var body: some View {
        HStack(spacing: 4) {
            TerminalStatusGlyph(status: status)
            Text(status.label).font(WorkspaceType.badge).foregroundStyle(status.color)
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
    let waiting: Int
    let questions: Int
    /// New output on tabs that are not already marked unread.
    let newOutput: Int

    init(_ entries: [EmbeddedTerminal]) {
        open = entries.count
        stopping = entries.filter { $0.status == .stopping }.count
        running = entries.filter { $0.status == .running }.count
        waiting = entries.filter { $0.status == .waiting }.count
        questions = entries.filter { $0.status == .question }.count
        unread = entries.filter(\.hasUnreadTurn).count
        newOutput = entries.filter(\.showsNewOutput).count
    }

    /// Freehand processes that are open and not being stopped.
    var live: Int { open - stopping }

    /// Prefer unseen results and active turns. Never label a group of only stopping children as LIVE.
    var top: TerminalStatus {
        if waiting > 0 { return .waiting }
        if questions > 0 { return .question }
        if unread > 0 { return .unread }
        if running > 0 { return .running }
        if open == 0 { return .ended }
        return stopping == open ? .stopping : .live
    }

    /// "2 live · 1 running · 1 unread". Only a live turn status suppresses new output.
    var label: String { label(extraRunning: 0, extraUnread: 0) }

    func label(extraRunning: Int, extraUnread: Int) -> String {
        let running = self.running + extraRunning, unread = self.unread + extraUnread
        var parts: [String] = []
        if live > 0 { parts.append("\(live) live") }
        if waiting > 0 { parts.append("\(waiting) waiting") }
        if questions > 0 { parts.append(questions == 1 ? "1 question" : "\(questions) questions") }
        if running > 0 { parts.append("\(running) running") }
        if unread > 0 { parts.append("\(unread) unread") }
        if stopping > 0 { parts.append("\(stopping) stopping") }
        if waiting == 0 && questions == 0 && self.running == 0 && self.unread == 0 && newOutput > 0 { parts.append("\(newOutput) new output") }
        return parts.joined(separator: " · ")
    }
}

/// History and Live views of one conversation, in its header. Switching only shows the saved pages or the running
/// terminal; it never stops, starts or restarts Freehand. A side without anything to show is disabled.
struct HistoryLiveSwitch: View {
    let live: Bool
    /// The saved History can be shown (a listed, visible conversation).
    let canShowHistory: Bool
    let canShowLive: Bool
    let showHistory: () -> Void
    let showLive: () -> Void

    var body: some View {
        // Only the other side can be chosen, so the control is disabled when that side has nothing to show.
        let enabled = live ? canShowHistory : canShowLive
        Picker("View", selection: Binding(get: { live }, set: { wantsLive in
            guard wantsLive != live, enabled else { return }
            if wantsLive { showLive() } else { showHistory() }
        })) {
            Text("History").tag(false)
            Text("Live").tag(true)
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize()
        .disabled(!enabled)
        .help(live
              ? (canShowHistory ? "Show saved History. Freehand keeps running." : "No saved History to show yet")
              : "Show the running Freehand terminal")
        .accessibilityLabel("History or Live")
    }
}

struct TerminalPane<Controls: View>: View {
    @ObservedObject var controller: ResumeController
    let entry: EmbeddedTerminal
    let controls: Controls
    /// Shows this conversation's History, or nil while there is none to show (not saved yet, or hidden).
    let showHistory: (() -> Void)?

    let showPaths: Bool

    private var idLine: String {
        if let id = entry.sessionID { return id }
        if let found = entry.discovered { return "\(found.id) (found in this folder)" }
        return "New session · ID assigned by Freehand"
    }

    private var headerInfo: String {
        guard showPaths else { return idLine }
        return "\(idLine)  ·  \(TextSafety.singleLine(entry.cwd))  ·  FREEHAND_HOME=\(TextSafety.singleLine(entry.freehandHome))"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                HistoryLiveSwitch(live: true, canShowHistory: showHistory != nil && controller.canSwitch,
                                  canShowLive: true, showHistory: { showHistory?() }, showLive: {})
                SessionHeaderInfo(info: headerInfo, hint: ResultLinks.terminalHelp)
                controls
                switch entry.state {
                case .stopping:
                    ProgressView().controlSize(.small).accessibilityLabel("Stopping Freehand")
                case .running:
                    Button { controller.requestStop(entry.id) } label: {
                        Label("Stop…", systemImage: "stop.fill")
                    }
                    .buttonStyle(.bordered)
                    .fixedSize()
                    .disabled(controller.isBusy || controller.quitPending)
                    .help("Stop Freehand in this conversation only. This can interrupt a turn; press Ctrl+D in the terminal to exit cleanly")
                }
            }.paneHeaderRow(singleLine: true)
            Divider()
            TerminalHost(view: entry.view) { controller.toggleProjectTerminal.send() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
