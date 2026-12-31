import AppKit
import FreehandCore
import SwiftUI

func describe(_ error: Error) -> String {
    error is CancellationError ? "Cancelled." : error.localizedDescription
}

/// Project list and session title saves that Quit and closing the window must not interrupt. Main actor only: a save
/// is registered synchronously, before its first suspension, and every change calls `onChange` at once (the owner's
/// window guard), so neither Quit nor the close button depends on a SwiftUI update. Each `ResumeController` owns one;
/// there is no global instance, and a `SessionStore` created without one (as in tests) registers nothing.
///
/// While a save runs, or its failure has not been acknowledged (dismissing the inline error clears
/// `SessionStore.settingsError`), Quit is refused with `quitRefusal` shown inline, and the window cannot be closed, so a
/// requested change is neither cut short nor its failure lost.
@MainActor
final class SettingsSaveGuard: ObservableObject {
    static let savingRefusal = "Saving changes… Try quitting again when the save finishes."
    static let failureRefusal = "Couldn’t save changes. Dismiss that error (✕ or ⇧⌘D), then quit again."

    /// Saves started and not yet finished.
    @Published private(set) var saving = 0
    /// A save failed and its error has not been dismissed yet.
    @Published private(set) var failurePending = false
    /// Why the last Quit was refused, while that reason still holds.
    @Published private(set) var quitRefusal: String?
    /// Called synchronously after every change.
    var onChange: (@MainActor () -> Void)?
    /// A quit is already pending (the owner is draining children or a Terminal hand-off); no save starts then.
    var isQuitting: (@MainActor () -> Bool)?

    /// Quit is refused and the window kept open.
    var isHolding: Bool { reason != nil }

    private var reason: String? {
        if saving > 0 { return Self.savingRefusal }
        return failurePending ? Self.failureRefusal : nil
    }

    /// Serialize the final trash move with launches, including previous-session offers.
    private(set) var deletingSession = false

    /// Registers a save before it starts. False, and nothing registered, while a quit is pending.
    func begin(deleting: Bool = false) -> Bool {
        guard isQuitting?() != true, !deletingSession, !deleting || saving == 0 else { return false }
        deletingSession = deleting
        saving += 1
        changed()
        return true
    }

    func end(failed: Bool) {
        deletingSession = false
        saving = max(0, saving - 1)
        if failed { failurePending = true }
        changed()
    }

    func acknowledgeFailure() {
        guard failurePending else { return }
        failurePending = false
        changed()
    }

    /// True when Quit must be refused; records why, for the sidebar.
    func refuseQuit() -> Bool {
        guard let reason else { return false }
        quitRefusal = reason
        return true
    }

    private func changed() {
        if quitRefusal != nil { quitRefusal = reason }
        onChange?()
    }
}

/// Session list and pinned project folders. Discovery and every folder resolution (`realpath`, `stat`) run off the main
/// thread, at Refresh and when pinning, into one `FolderSnapshot`; the sidebar only compares captured values. A newer
/// refresh cancels and supersedes older ones, and folder captures merge by start order, so an older capture never
/// replaces a newer one. `config.json` `web_projects` is read in the same background step. Refresh never writes it; only
/// an explicit Hide Project or Add Project Folder does, off the main thread, followed by a Refresh that supersedes any
/// older one still running and publishes the saved lists with matching folder captures.
@MainActor
final class SessionStore: ObservableObject {
    enum Phase: Equatable { case loading, ready, failed(String) }

    /// App-specific preferences domain. Only pinned folder paths are stored, keyed by `FREEHAND_HOME`.
    static let defaultsSuite = "FreehandWorkspace.Projects"

    /// Generic on purpose: it never repeats the file's contents.
    static let configWarningText = "Could not read web_projects from config.json in FREEHAND_HOME. The project list keeps the last settings read successfully. Fix the file, then Refresh."
    static let hiddenPinNotice = "This folder is pinned, but config.json web_projects.hidden hides it, so it is not listed. The pin is kept and appears once the folder is no longer hidden."

    /// Short feedback after a successful Hide Project, with how to undo it. Shown inline, never as an alert.
    static func hiddenNotice(name: String, missing: Bool) -> String {
        let restore = missing
            ? "To show it again, remove it from web_projects.hidden in config.json."
            : "To show it again, use Add Project Folder… and choose it."
        return "Hid \(TextSafety.singleLine(name)). Sessions, pins and open terminals are kept. \(restore)"
    }

    private struct Snapshot: Sendable {
        let found: Result<DiscoveryResult, Error>
        let config: WebProjectsConfig.Loaded
        let folders: FolderSnapshot
    }

    @Published private(set) var phase = Phase.loading
    @Published private(set) var sessions: [LocalSession] = []
    @Published private(set) var skipped: [String] = []
    @Published private(set) var folderMissing = false
    /// Pinned folder paths, in pin order.
    @Published private(set) var pinned: [String] = []
    /// Canonical path, lexical form and folder identity of each session cwd and pinned path (and of each canonical
    /// path), captured off the main thread at Refresh and when a folder is pinned.
    @Published private(set) var folders = FolderSnapshot()
    /// `web_projects` from `config.json`, read at each Refresh. A failed read keeps the last good lists (so hidden folders
    /// stay hidden) and sets `configWarning`; a missing file means nothing is added or hidden.
    @Published private(set) var webProjects = WebProjects.empty
    @Published private(set) var configWarning: String?
    /// A Refresh (with its `config.json` read) has committed at least once. Until then no project is listed, so a stored
    /// pin that config.json hides is never shown, searched or acted on while the first snapshot is pending. Later
    /// refreshes keep showing the last committed catalog.
    @Published private(set) var configured = false
    /// A one-off informational message, such as a pin that config.json hides or a project just hidden. Shown inline;
    /// the view clears it after a while or when dismissed.
    @Published var notice: String?
    /// Project edits, renames and trash moves are serialized and share the quit guard.
    @Published private(set) var settingsBusy = false
    private(set) var settingsErrorHeading = "Can't change the project list"
    /// Why the last save failed. Names files and folders, never config.json's contents. Shown inline until
    /// dismissed; clearing it acknowledges the failure, which releases the quit and window guard and allows saving again.
    @Published var settingsError: String? {
        didSet { if settingsError == nil { saveGuard?.acknowledgeFailure() } }
    }
    let home: FreehandHome?
    private let homeError: String?
    private let pins: ProjectPins?
    /// Holds Quit and window close during a save and until its failure is acknowledged. Nil in tests unless passed.
    private let saveGuard: SettingsSaveGuard?
    private var generation = 0
    /// Orders folder captures (refreshes and pins) by when they started.
    private var stamp: UInt64 = 0
    private var work: Task<Snapshot, Never>?
    /// A Refresh has started and not committed yet (a newer one may have superseded it).
    @Published private(set) var refreshing = false
    /// Counts committed refreshes, so a caller can wait for a catalog read after a given moment.
    @Published private(set) var commits = 0
    /// New-session sync changed while a Refresh was running: refresh once more after it commits, never cancelling it.
    private var refreshQueued = false
    /// The user asked for a Refresh (or the first one) that has not committed yet; a newer Refresh carries it over.
    private var explicitPending = false
    /// Journal modification times as of the last Refresh the user asked for (and the first one). An open History reloads
    /// when its session's entry changes here (`historyIdentity`), never because an automatic reload (an exit, sync or
    /// save) saw newer activity, so another terminal's exit cannot reset its page or Find.
    @Published private(set) var reviewedActivity: [String: Date] = [:]
    /// Sessions new-session tabs confirmed (`ResumeController.syncedSessions`), reconciled after each commit.
    private var expected: [LocalSession] = []
    /// Recovery refreshes already scheduled for the current `expected` without the catalog catching up.
    private(set) var recoveryAttempts = 0
    private var recovery: Task<Void, Never>?
    /// Folder paths (`cwd` and absolute `project`) of the sessions new-session tabs currently show as found (`track`).
    /// Every Refresh captures them, also when its discovery skips or cannot read those sessions.
    @Published private(set) var tracked: Set<String> = []
    /// Tracked paths whose capture taken since they were tracked has not committed yet, with that capture's stamp. Until
    /// it commits, an older capture of the path (an alias retargeted meanwhile) is not trusted by `hides`.
    @Published private(set) var pendingTracked: [String: UInt64] = [:]

    /// The History the detail column displays (its sidebar selection), as reported by the window; nil while it shows
    /// anything else. Its folder paths are captured by every Refresh, so a commit that omits it can still check them.
    private(set) var previewRef: LocalSession.Ref?
    /// The displayed History's session while a successful automatic Refresh omitted it (metadata being rewritten). The
    /// window keeps that History mounted but not shown, so its page and Find survive, until a commit lists it again. Any
    /// navigation, an explicit Refresh, a failed read, hiding or running out of retries (`recoveryDelays`) drops it.
    @Published private(set) var heldPreview: LocalSession?
    /// Missing commits for `heldPreview`. Not reset by sync changes, so a hold is always bounded.
    private var heldAttempts = 0

    /// Pauses before each recovery Refresh while a confirmed session is missing from, or outdated in, the committed
    /// catalog (a transient read failure, a title written after a Refresh read it), and while a displayed History is
    /// held. Its length bounds the attempts.
    var recoveryDelays: [TimeInterval] = [1, 2, 4, 8, 16]

    /// The window reports which History it displays (nil: none). Showing anything else drops a held one.
    func showPreview(_ ref: LocalSession.Ref?) {
        previewRef = ref
        if let held = heldPreview, held.ref != ref { releaseHeldPreview() }
    }

    /// What the detail column shows for the sidebar selection: its listed, visible session, else the displayed session
    /// held while an automatic Refresh omitted it (`held`: keep it mounted, never show its content).
    func preview(for ref: LocalSession.Ref?) -> (session: LocalSession, held: Bool)? {
        guard let ref else { return nil }
        if let session = visibleSessions.first(where: { $0.ref == ref }) { return (session, false) }
        guard let held = heldPreview, held.ref == ref, previewRef == ref, !previewHidden(held) else { return nil }
        return (held, true)
    }

    /// Hidden by config.json, or (while anything is hidden) not captured by the last commit, so not known to be visible.
    private func previewHidden(_ session: LocalSession) -> Bool {
        if isHidden(session) { return true }
        return !webProjects.hidden.isEmpty && Self.folderPaths(session).contains { !folders.contains($0) }
    }

    private func releaseHeldPreview() {
        if heldPreview != nil { heldPreview = nil }
        heldAttempts = 0
    }

    /// After a successful commit: hold the displayed History if this automatic read omitted it, else drop any hold.
    private func holdPreview(_ shown: LocalSession?, listed: [LocalSession], explicit: Bool) {
        guard let shown, !explicit, !listed.contains(where: { $0.id == shown.id }), !previewHidden(shown) else {
            return releaseHeldPreview()
        }
        if heldPreview?.ref != shown.ref { heldAttempts = 0 }
        heldPreview = shown
    }

    /// Lists sessions. Replaceable for tests. Always called off the main thread.
    var discoverSessions: @Sendable (FreehandHome) throws -> DiscoveryResult = { @Sendable home in
        try SessionDiscovery.discover(home: home, isCancelled: { Task.isCancelled })
    }

    /// Replaceable for tests. Always called off the main thread.
    var captureFolders:@Sendable ([String], UInt64) -> FolderSnapshot = { @Sendable paths, stamp in
        FolderSnapshot.capture(paths, stamp: stamp)
    }

    /// Saves a hide or add to config.json. Replaceable for tests. Always called off the main thread.
    var applySettings: @Sendable (ProjectSettings.Change, FreehandHome) throws -> ProjectSettings.Outcome = { @Sendable change, home in
        try ProjectSettings.apply(change, home: home)
    }

    /// Canonical folder for each captured session cwd and pinned path.
    var canonical: [String: String] { folders.canonicalMap }

    /// Pinned paths that were not folders when last captured, whether that was at Refresh or when they were pinned.
    var missingPins: Set<String> { Set(pinned.filter(folders.isMissing)) }

    /// Canonical folders hidden by config.json.
    var hiddenFolders: Set<String> { ProjectCatalog.hiddenFolders(webProjects.hidden, canonical: canonical) }

    func isHidden(_ session: LocalSession) -> Bool {
        ProjectCatalog.isHidden(session, hiddenFolders: hiddenFolders, canonical: canonical)
    }

    /// The folder paths that decide whether a session is hidden: its `cwd` and its absolute `project`.
    static func folderPaths(_ session: LocalSession) -> [String] {
        [session.cwd] + [session.project].compactMap { $0 }.filter { $0.hasPrefix("/") }
    }

    /// `isHidden`, also for a session no Refresh has listed (a new tab's found session, before it is listed or while its
    /// metadata cannot be read). While anything is hidden, such a session is hidden until each of its folder paths has
    /// been captured since it was tracked (`track`), since its `project` may be an alias of a hidden folder that only a
    /// capture resolves. Its `cwd` or absolute `project` matching a hidden entry's lexical form hides it too.
    func hides(_ session: LocalSession) -> Bool {
        if isHidden(session) { return true }
        let hidden = Set(webProjects.hidden.compactMap(FolderPath.normalized))
        guard !hidden.isEmpty else { return false }
        let paths = Self.folderPaths(session)
        if paths.contains(where: { !tracked.contains($0) || pendingTracked[$0] != nil || !folders.contains($0) }) {
            return true  // not resolved yet: conservatively hidden
        }
        return paths.contains { FolderPath.normalized($0).map(hidden.contains) ?? false }
    }

    /// The sessions new-session tabs show as found changed. Their folder paths are captured off the main thread now, for
    /// any path newly tracked (also one captured before, which may be stale), and again by every Refresh, so a found
    /// session hidden through an alias stays hidden when a Refresh cannot read its metadata. Paths no longer tracked are
    /// dropped from later captures. Returns the work so tests can await it.
    @discardableResult
    func track(_ found: [LocalSession]) -> Task<Void, Never> {
        let paths = Set(found.flatMap(Self.folderPaths))
        guard paths != tracked else { return Task {} }
        let added = paths.subtracting(tracked)
        tracked = paths
        let kept = pendingTracked.filter { paths.contains($0.key) }
        if kept != pendingTracked { pendingTracked = kept }
        guard !added.isEmpty else { return Task {} }
        stamp += 1
        let (started, captureFolders, list) = (stamp, captureFolders, Array(added))
        for path in list { pendingTracked[path] = started }
        return Task {
            let captured = await Task.detached(priority: .userInitiated) { captureFolders(list, started) }.value
            // Only paths still waiting for this capture: not untracked, re-tracked later, or captured by a newer Refresh.
            let current = list.filter { pendingTracked[$0] == started }
            guard !current.isEmpty else { return }
            folders.merge(captured.entries(for: current))
            for path in current { pendingTracked[path] = nil }
        }
    }

    /// Sessions not hidden by config.json: what the sidebar, the preview and the count show.
    var visibleSessions: [LocalSession] {
        let (hidden, canonical) = (hiddenFolders, canonical)
        guard !hidden.isEmpty else { return sessions }
        return sessions.filter { !ProjectCatalog.isHidden($0, hiddenFolders: hidden, canonical: canonical) }
    }

    /// Added folders that were folders when last captured.
    var addedFolders: [String] { webProjects.added.filter { folders.info($0).identity != nil } }

    /// The sidebar's projects for a search. Empty until the first config-aware snapshot has committed.
    func projects(matching query: String) -> [ProjectEntry] {
        guard configured else { return [] }
        return ProjectCatalog.entries(sessions: sessions, pinned: pinned, canonical: canonical, missing: missingPins, matching: query,
                               added: addedFolders, hidden: webProjects.hidden)
    }

    /// `storage` defaults to the app's own `UserDefaults` suite; tests pass memory storage. The app passes its
    /// controller's `saveGuard`; without one, saves hold nothing beyond this store.
    init(environment: [String: String] = ProcessInfo.processInfo.environment, userHome: String = NSHomeDirectory(),
         storage: PinStorage? = nil, saveGuard: SettingsSaveGuard? = nil) {
        self.saveGuard = saveGuard
        do {
            home = try FreehandHome.resolve(environment: environment, userHome: userHome)
            homeError = nil
        } catch {
            home = nil
            homeError = describe(error)
        }
        pins = home.map { ProjectPins(home: $0, storage: storage ?? Self.defaultStorage()) }
        pinned = pins?.load() ?? []
    }

    static func defaultStorage() -> PinStorage {
        UserDefaults(suiteName: defaultsSuite).map(DefaultsPinStorage.init) ?? MemoryPinStorage()
    }

    /// The folder a session cwd or pinned path belongs to in the sidebar.
    func folder(_ path: String) -> String { folders.canonical(path) }

    /// The captured information for a path, as the launch flow compares it (`FolderInfo.unresolved` if never captured).
    func info(_ path: String) -> FolderInfo { folders.info(path) }

    /// The captured project folder a session cwd is grouped under (`ProjectEntry.folder`), as the sidebar compares
    /// new-session tabs with it.
    func projectInfo(_ cwd: String) -> FolderInfo { info(folder(cwd)) }

    /// Where the sidebar lists each visible session, for launch-folder membership of new-session tabs.
    var listing: SessionListing { SessionListing(visible: visibleSessions, folders: folders) }

    /// What an open History is keyed by: every catalog field except the title (a rename keeps the page) and the journal
    /// time, which counts only as of the last explicit Refresh. A changed ID, folder, project, flag or directory, or a
    /// Refresh the user asked for after the journal changed, loads it again.
    struct HistoryIdentity: Hashable {
        let session: LocalSession
        let reviewed: Date?
    }

    func historyIdentity(_ session: LocalSession) -> HistoryIdentity {
        HistoryIdentity(session: LocalSession(id: session.id, cwd: session.cwd, project: session.project, title: nil,
                                              interactive: session.interactive, lastActivity: nil,
                                              directory: session.directory),
                        reviewed: reviewedActivity[session.id])
    }

    /// `explicit`: the user asked for it (Refresh, Retry) or it is the first one, so open History may reload.
    func refresh(explicit: Bool = false) {
        guard let home else {
            phase = .failed(homeError ?? "FREEHAND_HOME is invalid.")
            return
        }
        if explicit || !configured { explicitPending = true }
        work?.cancel()
        generation += 1
        stamp += 1
        // This Refresh reads after any queued sync change, and its commit reconciles again.
        refreshing = true
        refreshQueued = false
        recovery?.cancel()
        recovery = nil
        let (current, started, captureFolders, discoverSessions) = (generation, stamp, captureFolders, discoverSessions)
        phase = .loading
        let (pinnedNow, previousWeb, trackedNow) = (pinned, webProjects, tracked)
        // The displayed History's folders, so a commit that omits it can still tell whether it is hidden.
        let previewPaths = previewRef.flatMap { ref in
            heldPreview?.ref == ref ? heldPreview : sessions.first { $0.ref == ref }
        }.map(Self.folderPaths) ?? []
        let task = Task.detached(priority: .userInitiated) { () -> Snapshot in
            let found = Result { try discoverSessions(home) }
            // Read on every Refresh. After a failed read the last good lists are captured again, so they still apply.
            let config = WebProjectsConfig.load(home: home)
            let web = config.projects ?? previousWeb
            // Pins are captured even when discovery fails, so their availability is still known. Absolute `project`
            // paths are captured so a hidden folder also hides its worktree sessions recorded with another cwd.
            let listed = (try? found.get())?.sessions ?? []
            let projects = listed.compactMap { session -> String? in
                guard let project = session.project, project.hasPrefix("/") else { return nil }
                return project
            }
            // Found sessions of new-session tabs too, even when this discovery skipped them (metadata being rewritten),
            // so one whose project is an alias of a hidden folder stays hidden.
            let paths = listed.map(\.cwd) + projects + pinnedNow + web.added + web.hidden + trackedNow.sorted()
                + previewPaths
            return Snapshot(found: found, config: config, folders: captureFolders(paths, started))
        }
        work = task
        Task {
            let snapshot = await task.value
            guard current == generation else { return }
            // The History displayed until now, before this commit replaces the catalog and its hidden settings.
            let shown = previewRef.flatMap { ref in
                heldPreview?.ref == ref ? heldPreview : visibleSessions.first { $0.ref == ref }
            }
            // Keep what pins captured after this refresh started (they may cover paths this one did not).
            var next = snapshot.folders
            next.merge(folders.captured(after: started))
            // A pin that started before this refresh but was published while it ran is not in its snapshot: keep that
            // pin's own capture (and its canonical entry). Newer results still win per path; unpinned entries are dropped.
            next.merge(folders.entries(for: pinned.filter { !snapshot.folders.contains($0) }))
            folders = next
            // Paths tracked before this Refresh started were captured by it, after they were tracked.
            let resolved = pendingTracked.filter { !(trackedNow.contains($0.key) && $0.value < started) }
            if resolved != pendingTracked { pendingTracked = resolved }
            if let web = snapshot.config.projects {
                webProjects = web
                configWarning = nil
            } else {
                configWarning = Self.configWarningText  // keep the last good lists
            }
            configured = true
            switch snapshot.found {
            case .success(let found):
                holdPreview(shown, listed: found.sessions, explicit: explicitPending)
                sessions = found.sessions
                skipped = found.skipped
                folderMissing = found.sessionsFolderMissing
                phase = .ready
                if explicitPending {
                    explicitPending = false
                    let times = found.sessions.compactMap { session in session.lastActivity.map { (session.id, $0) } }
                    let reviewed = Dictionary(times, uniquingKeysWith: max)
                    if reviewed != reviewedActivity { reviewedActivity = reviewed }
                }
            case .failure(let error):
                releaseHeldPreview()
                sessions = []
                skipped = []
                phase = .failed(describe(error))
            }
            refreshing = false
            commits &+= 1
            reconcile()
        }
    }

    /// New-session sync's confirmed sessions changed (one appeared, its title changed, a tab ended): reload the list. A
    /// Refresh still running is not cancelled, so a slow one is never starved by frequent changes; one more Refresh follows
    /// its commit instead. Unchanged sync results never call this.
    func syncChanged(_ matches: [LocalSession]) {
        expected = matches
        recoveryAttempts = 0
        externalChanged()
    }

    /// Refresh after a sync or Scheduler change. Coalesce requests without resetting open History.
    func externalChanged() {
        if refreshing {
            refreshQueued = true
        } else {
            refresh()
        }
    }

    /// After a commit: a queued sync change refreshes at once. Otherwise, while a confirmed session is missing from the
    /// raw catalog (hidden rows count as listed) or listed with other metadata, a Refresh is retried after a growing
    /// pause, at most `recoveryDelays.count` times, without user input. A held History (`heldPreview`) is retried the
    /// same way on its own count, then dropped. A Refresh already running is never interrupted.
    private func reconcile() {
        recovery?.cancel()
        recovery = nil
        // Count every missing commit, even if another sync already queued the next refresh. Repeated
        // background exits must not keep an unavailable preview alive indefinitely.
        var heldWait: TimeInterval?
        if heldPreview != nil {
            if heldAttempts < recoveryDelays.count {
                heldWait = recoveryDelays[heldAttempts]
                heldAttempts += 1
            } else {
                releaseHeldPreview()
            }
        }
        if refreshQueued {
            refresh()
            return
        }
        var syncWait: TimeInterval?
        if NewSessionCatalog.outdated(expected, in: sessions).isEmpty {
            recoveryAttempts = 0
        } else if recoveryAttempts < recoveryDelays.count {
            syncWait = recoveryDelays[recoveryAttempts]
        }
        guard let delay = [syncWait, heldWait].compactMap({ $0 }).min() else { return }
        if syncWait == delay { recoveryAttempts += 1 }
        recovery = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
            guard let self, !Task.isCancelled, !self.refreshing,
                  self.heldPreview != nil || !NewSessionCatalog.outdated(self.expected, in: self.sessions).isEmpty
            else { return }
            self.recovery = nil
            self.refresh()
        }
    }

    /// Pins a folder chosen by the user or a discovered project. Stores only its path. The path and the existing pins
    /// are captured off the main thread first, so the pin's canonical path and availability (missing or not) are known
    /// when it appears, whether or not a Refresh has seen it. Returns the work so tests can await it.
    @discardableResult
    func pin(_ path: String) -> Task<Void, Never> {
        guard let pins, FolderPath.normalized(path) != nil else { return Task {} }
        stamp += 1
        let (started, captureFolders, known) = (stamp, captureFolders, pinned)
        return Task {
            let captured = await Task.detached(priority: .userInitiated) { captureFolders([path] + known, started) }.value
            folders.merge(captured)
            pinned = pins.pin(path, folders: folders)
            // Hidden wins over pins; the pin is still stored, so say why it does not appear.
            if hiddenFolders.contains(folders.canonical(path)) { notice = Self.hiddenPinNotice }
        }
    }

    /// Removes a pin. Nothing on disk changes.
    func unpin(_ path: String) {
        guard let pins else { return }
        pinned = pins.unpin(path)
    }

    /// Hide and add are offered once config.json has been read, one at a time, and not while a failed save's error is
    /// still shown (so it cannot be replaced or buried by another one).
    var canChangeSettings: Bool { home != nil && configured && !settingsBusy && settingsError == nil }

    /// The context menu, the confirmation and the commit all use the saved row, not
    /// the current selection. A CLI can change sessions (even across projects) with
    /// /new or /resume without changing the tab's launch ID. Idle CLIs hold no lock.
    func canDelete(_ session: LocalSession, resume: ResumeController, scheduled: ScheduledRun?) -> Bool {
        canChangeSettings && saveGuard === resume.settingsSaves && resume.canSwitch &&
            resume.terminals.isEmpty && resume.finishing.isEmpty && resume.exitReturn == nil &&
            scheduled?.outcome != .running && visibleSessions.contains(session)
    }

    func deletionError(_ error: Error) {
        settingsErrorHeading = "Can’t delete the session"
        settingsError = describe(error)
    }

    @discardableResult
    func delete(_ request: SessionTrash, resume: ResumeController, scheduled: ScheduledRun?,
                onMoved: @escaping () -> Void) -> Task<Void, Never> {
        let session = request.session
        guard !resume.quitPending else { return Task {} }
        guard let saveGuard, request.home == home, canDelete(session, resume: resume, scheduled: scheduled),
              saveGuard.begin(deleting: true) else {
            if settingsError == nil { deletionError(SessionTrash.Failure.changed) }
            return Task {}
        }
        settingsBusy = true
        return Task {
            defer { settingsBusy = false }
            do {
                try await Task.detached(priority: .userInitiated) { try request.move() }.value
                if previewRef == session.ref { showPreview(nil) }
                sessions.removeAll { $0.id == session.id }
                expected.removeAll { $0.id == session.id } // Don't retry discovery of a deliberately trashed session.
                onMoved()
                notice = "Moved session \(session.id) to Freehand Trash."
                refresh() // Supersede any earlier scan that could put the row back.
                saveGuard.end(failed: false)
            } catch {
                saveGuard.end(failed: true)
                deletionError(error)
            }
        }
    }

    /// Save only the listed session chosen in the context menu, never a terminal's inferred ID.
    /// A refresh after the commit supersedes any earlier scan that could restore the old title.
    @discardableResult
    func rename(_ session: LocalSession, to title: String, onSaved: @escaping (LocalSession) -> Void) -> Task<Void, Never> {
        guard let home, canChangeSettings, saveGuard?.begin() ?? true else { return Task {} }
        settingsBusy = true
        let listed = visibleSessions.contains { $0.ref == session.ref }
        return Task {
            defer { settingsBusy = false }
            do {
                guard listed else { throw SessionRename.Failure.changed }
                let saved = try await Task.detached(priority: .userInitiated) {
                    try SessionRename.save(title, for: session, home: home)
                }.value
                if let index = sessions.firstIndex(where: { $0.ref == saved.ref }) {
                    sessions[index] = sessions[index].withTitle(saved.title)
                }
                onSaved(saved)
                refresh()
                saveGuard?.end(failed: false)
            } catch {
                saveGuard?.end(failed: true)
                settingsErrorHeading = "Can't rename the session"
                settingsError = describe(error)
            }
        }
    }

    /// Adds the folder to config.json `web_projects.hidden` (and removes it from `added`). Pins and sessions are kept.
    /// On success `notice` says how to show it again. Returns the work so tests can await it.
    @discardableResult
    func hide(_ folder: String, name: String? = nil) -> Task<Void, Never> {
        save(.hide(folder), name: name ?? FolderPath.displayName(folder))
    }

    /// Adds an existing folder to config.json `web_projects.added` (and removes it from `hidden`). It is not pinned.
    @discardableResult
    func add(_ path: String) -> Task<Void, Never> { save(.add(path), name: nil) }

    /// Saves off the main thread. Only a successful save changes the sidebar: a saved hide applies at once, and a
    /// Refresh follows, superseding any Refresh that read config.json before the save. A failure changes nothing and
    /// sets `settingsError`.
    ///
    /// The saved lists are not published by themselves: they can name paths this folder snapshot never captured (such as
    /// an alias another writer put in `hidden`), which would fall back to their lexical form and could show a hidden
    /// folder until the Refresh commits. So the lists that match the current snapshot are kept, plus the hidden folder,
    /// until the Refresh publishes the saved lists together with their own captures. An added folder appears then.
    ///
    /// The save is registered with `saveGuard` here, synchronously, so Quit and window close are held before anything is
    /// written. A failure stays registered until `settingsError` is cleared. No save starts while a quit is pending.
    private func save(_ change: ProjectSettings.Change, name: String?) -> Task<Void, Never> {
        guard let home, canChangeSettings, saveGuard?.begin() ?? true else { return Task {} }
        settingsBusy = true
        let (apply, saveGuard) = (applySettings, saveGuard)
        return Task {
            let result = await Task.detached(priority: .userInitiated) { try apply(change, home) }.result
            settingsBusy = false
            switch result {
            case .success(let outcome):
                if case .hide(let folder) = change {
                    if !webProjects.hidden.contains(outcome.path) {
                        webProjects = WebProjects(added: webProjects.added, hidden: webProjects.hidden + [outcome.path])
                    }
                    if let held = heldPreview, previewHidden(held) { releaseHeldPreview() }
                    notice = Self.hiddenNotice(name: name ?? FolderPath.displayName(folder),
                                               missing: folders.isMissing(folder))
                }
                refresh()
                saveGuard?.end(failed: false)
            case .failure(let error):
                settingsErrorHeading = "Can't change the project list"
                // Both before any suspension: the failure is held until the inline error showing it is dismissed.
                saveGuard?.end(failed: true)
                settingsError = describe(error)
            }
        }
    }
}

/// Preview of one selected session: index once, then read one bounded page at a time.
@MainActor
final class PreviewModel: ObservableObject {
    enum Phase { case indexing, ready, failed(String) }

    let session: LocalSession
    let home: FreehandHome
    @Published private(set) var phase = Phase.indexing
    @Published private(set) var index = JournalIndex.empty
    @Published private(set) var page = 0
    @Published private(set) var messages: [JournalMessage] = []
    @Published private(set) var pageError: String?
    @Published var findQuery = "" { didSet { if findQuery != oldValue { clearFind() } } }
    struct PromptTarget {
        let id = UUID()
        let turn: Int
        let messageID: UInt64
    }
    @Published private(set) var promptTarget: PromptTarget?
    @Published private(set) var findResult: HistoryFindResult?
    @Published private(set) var findBusy = false
    @Published private(set) var findError: String?
    private var findTask: Task<HistoryFindResult, Error>?
    private var findToken = 0
    private var generation = 0
    // Only the disposable History harness supplies a draft library. The local app
    // neither constructs a loader nor reads additional data for this experiment.
    let sampleLoader: ScheduleHistoryLoader?
    @Published private(set) var displayedPage: UUID?
    private var pageToken = 0 {
        didSet {
            guard let sampleLoader else { return }
            sampleLoader.revokePage()
            displayedPage = nil
        }
    }
    private var indexTask: Task<JournalIndex, Error>?
    private var pageTask: Task<[JournalMessage], Error>?

    init(session: LocalSession, home: FreehandHome, sampleImport: Bool = false) {
        sampleLoader = sampleImport ? ScheduleHistoryLoader(home: home) : nil
        self.session = session
        self.home = home
    }

    var range: Range<Int> {
        HistoryPages.range(page: page, count: index.entries.count)
    }

    var visibleTurns: ClosedRange<Int>? {
        guard case .ready = phase, !range.isEmpty else { return nil }
        let first = max(1, index.entries[range.lowerBound].turn)
        let last = index.entries[range.upperBound - 1].turn
        return last >= first ? first...last : nil
    }

    /// Commit only after the requested page has been verified. Dismissing the popover or
    /// switching pages/sessions while the read is pending must not replace the prior view.
    func jump(to turn: Int, whilePresented: () -> Bool) async throws {
        guard case .ready = phase, let position = index.promptPosition(turn: turn) else {
            throw WorkspaceError.journalChanged
        }
        let (current, token, search) = (generation, pageToken, findToken)
        let (index, directory) = (index, session.directory)
        let task = Task.detached(priority: .userInitiated) {
            try HistoryPages.read(containing: position, index: index, directory: directory)
        }
        let result = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
        guard !Task.isCancelled, current == generation, token == pageToken, search == findToken,
              whilePresented() else { throw CancellationError() }
        guard result.target.turn == turn, result.target.role == .user, !result.target.queued else {
            throw WorkspaceError.journalChanged
        }
        clearFind()
        pageTask?.cancel()
        pageToken += 1
        pageError = nil
        page = result.page
        messages = result.messages
        if sampleLoader != nil { displayedPage = UUID() }
        promptTarget = PromptTarget(turn: turn, messageID: result.target.id)
    }

    /// `show` changes the page number before the page read finishes. Match the actual last
    /// message as well, so a pending, failed or older page cannot clear a result.
    var latestSnapshot: FileSnapshot? {
        guard case .ready = phase, page == 0, pageError == nil, let last = messages.last,
              last.id == index.entries.last?.offset else { return nil }
        return index.snapshot
    }

    func load(retryFind: Bool = false) {
        cancel()
        findBusy = retryFind
        let current = generation
        phase = .indexing
        messages = []
        page = 0
        pageError = nil
        let directory = session.directory
        let task = Task.detached(priority: .userInitiated) {
            try JournalReader.index(sessionDirectory: directory, isCancelled: { Task.isCancelled })
        }
        indexTask = task
        Task {
            let result = await task.result
            guard current == generation else { return }
            switch result {
            case .success(let built):
                index = built
                phase = .ready
                let pending = findBusy
                show(page: 0)
                if pending { find() }
            case .failure(let error):
                clearFind()
                phase = .failed(describe(error))
            }
        }
    }

    /// A manual page change takes precedence over an in-flight search.
    func show(page newPage: Int) {
        promptTarget = nil
        clearFind()
        pageTask?.cancel()
        pageToken += 1
        let (current, token) = (generation, pageToken)
        page = newPage
        pageError = nil
        let (index, range, directory) = (index, range, session.directory)
        let task = Task.detached(priority: .userInitiated) {
            try JournalReader.messages(index, range: range, sessionDirectory: directory)
        }
        pageTask = task
        Task {
            let result = await task.result
            guard current == generation, token == pageToken else { return }
            switch result {
            case .success(let loaded):
                messages = loaded
                if sampleLoader != nil { displayedPage = UUID() }
            case .failure(let error):
                messages = []
                pageError = describe(error)
            }
        }
    }

    func clearFind() {
        findToken += 1
        findTask?.cancel()
        findTask = nil
        findBusy = false
        findError = nil
        findResult = nil
    }

    /// Return starts the first scan and subsequently advances. Editing the query invalidates
    /// the scan immediately; only the current token can change the visible page or highlight.
    func find(step: Int = 1) {
        let query = findQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { clearFind(); return }
        if case .indexing = phase { findBusy = true; return }
        guard case .ready = phase, !findBusy else { return }
        promptTarget = nil
        let previous = findResult?.selection == nil ? nil : findResult?.search
        let ordinal: Int
        if let result = findResult, let selected = result.selection {
            ordinal = (selected.ordinal + step + result.search.count) % result.search.count
        } else { ordinal = 0 }
        findBusy = true
        findError = nil
        findToken += 1
        let (token, index, directory) = (findToken, index, session.directory)
        let task = Task.detached(priority: .userInitiated) {
            try HistoryFindResult.read(query: query, index: index, directory: directory,
                                       previous: previous, ordinal: ordinal)
        }
        findTask = task
        Task {
            let result = await task.result
            guard token == findToken else { return }
            findTask = nil
            findBusy = false
            switch result {
            case .success(let found):
                if found.selection != nil {
                    pageTask?.cancel()
                    pageToken += 1
                    pageError = nil
                    page = found.page
                    messages = found.messages
                    if sampleLoader != nil { displayedPage = UUID() }
                }
                findResult = found
            case .failure(let error):
                findResult = nil
                findError = describe(error)
            }
        }
    }

    func cancel() {
        sampleLoader?.close()
        if displayedPage != nil { displayedPage = nil }
        promptTarget = nil
        clearFind()
        generation += 1
        indexTask?.cancel()
        pageTask?.cancel()
    }
}

struct LocalHistory: View {
    @StateObject private var model: PreviewModel
    private let sampleDrafts: ScheduleDraftBook?
    @State private var showingFind = false
    @State private var showingOutline = false
    @Binding private var pin: PinnedHistory?
    @State private var readingPosition: ReadingPosition?
    @FocusState private var findFocused: Bool
    @State private var restoreFindFocus = false
    @Environment(\.controlActiveState) private var windowState
    private let unreadResult: ScheduledRun?
    private let markRead: (ScheduledRun) -> Void
    private let held: Bool
    @ObservedObject private var resume: ResumeController

    /// A live new session in this session's folder: resuming here is refused until it exits.
    private let reserved: Bool
    /// The running Freehand of this conversation (its resume, or the new session found to have created it).
    private let live: EmbeddedTerminal?
    private let showLive: () -> Void

    init(session: LocalSession, home: FreehandHome, resume: ResumeController, reserved: Bool, live: EmbeddedTerminal?,
         held: Bool, showLive: @escaping () -> Void, pin: Binding<PinnedHistory?>,
         unreadResult: ScheduledRun?, markRead: @escaping (ScheduledRun) -> Void, sampleDrafts: ScheduleDraftBook? = nil) {
        self.sampleDrafts = sampleDrafts
        self.unreadResult = unreadResult
        self.markRead = markRead
        self.held = held
        _pin = pin
        self.session = session
        _model = StateObject(wrappedValue: PreviewModel(session: session, home: home, sampleImport: sampleDrafts != nil))
        self.resume = resume
        self.reserved = reserved
        self.live = live
        self.showLive = showLive
    }

    private let session: LocalSession

    private struct ViewedResult: Equatable {
        let run: ScheduledRun
        let snapshot: FileSnapshot
    }

    private var viewedResult: ViewedResult? {
        guard let unreadResult, !held, resume.appActive, windowState == .key,
              let snapshot = model.latestSnapshot else { return nil }
        return ViewedResult(run: unreadResult, snapshot: snapshot)
    }

    private var pinnedHere: Bool { pin?.session.ref == session.ref && pin?.range == model.range }

    @ViewBuilder private var resumeAction: some View {
        if reserved {
            Button("Resume Here (folder reserved)") {}
                .disabled(true)
                .help("A new Freehand session is open in this folder. Its ID is not known yet and could be this session, so resuming here waits until it exits.")
        } else {
            if resume.isBusy { ProgressView().controlSize(.small).accessibilityLabel("Checking") }
            Menu {
                Button(resume.hasChild ? "Resume in Terminal (unavailable while Freehand runs here)" : "Resume in Terminal") {
                    resume.launch(session, home: model.home, destination: .terminalApp)
                }
                .disabled(resume.hasChild)
                .help("Check the session, then open a new Terminal window running freehand --resume in its folder")
            } label: {
                Text("Resume Here")
            } primaryAction: {
                resume.launch(session, home: model.home, destination: .embedded)
            }
            .buttonStyle(.borderedProminent)
            .fixedSize()
            .disabled(resume.isBusy || !resume.canSwitch)
            .help("Check the session, then run freehand --resume here, in this window. No prompt is sent. The menu opens Terminal instead.")
        }
    }

    private var pinButton: some View {
        let label = pinnedHere ? "Unpin history" : "Pin this page beside a terminal"
        return Button {
            pin = pinnedHere ? nil : PinnedHistory(model: model, position: readingPosition)
        } label: {
            Label(label, systemImage: pinnedHere ? "pin.fill" : "pin")
        }
        .tint(pinnedHere ? Color.accentColor : nil)
        .help(label)
        .disabled(!pinnedHere && !model.canPin)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if live != nil {
                    HistoryLiveSwitch(live: false, canShowHistory: true, canShowLive: resume.canSwitch,
                                      showHistory: {}, showLive: showLive)
                }
                SessionHeaderInfo(info: "\(session.id)  ·  \(TextSafety.singleLine(session.cwd))")
                HStack(spacing: 4) {
                    Button {
                        showingFind = true
                        findFocused = true
                    } label: { Label("Find in conversation", systemImage: "magnifyingglass") }
                        .keyboardShortcut("f", modifiers: [.option, .command])
                        .help("Find in conversation (⌥⌘F)")
                    pinButton
                }
                .labelStyle(HeaderToolIcon())
                .buttonStyle(.accessoryBar)
                .fixedSize()
                // A live session is reached through the switch, never a second Resume.
                if let sampleDrafts {
                    ScheduleHistoryPicker(model: model, book: sampleDrafts)
                } else if live == nil { resumeAction }
            }.paneHeaderRow(singleLine: true)
            Divider()
            if showingFind {
                HistoryFindBar(model: model, focused: $findFocused) {
                    model.findQuery = ""
                    showingFind = false
                }
            }
            historyMessages
            Divider()
            HStack {
                Button("Older") { model.show(page: model.page + 1) }
                    .disabled(model.range.lowerBound == 0).keyboardShortcut("[")
                Button("Newer") { model.show(page: model.page - 1) }
                    .disabled(model.page == 0).keyboardShortcut("]")
                Spacer()
                if model.index.turnCount > 0, case .ready = model.phase {
                    Button { showingOutline = true } label: {
                        ViewThatFits(in: .horizontal) {
                            Label(status, systemImage: "list.number").fixedSize()
                            Label(turnRange, systemImage: "list.number").fixedSize()
                            Image(systemName: "list.number")
                        }
                    }
                    .font(WorkspaceType.count).buttonStyle(.borderless)
                    .accessibilityLabel("Prompt outline, \(status)")
                    .keyboardShortcut("g").help("Prompt outline (⌘G) · \(status)")
                    .disabled(model.findBusy)
                    .popover(isPresented: $showingOutline, arrowEdge: .top) {
                        PromptOutline(model: model, presented: $showingOutline)
                    }
                } else {
                    Text(status).font(WorkspaceType.count)
                }
                Button("Latest") { model.show(page: 0) }.disabled(model.page == 0).keyboardShortcut("l")
            }.padding()
        }
        .task { model.load() }
        .task(id: viewedResult) {
            // An automatic catalog refresh deliberately keeps an open History. If the job
            // appended its answer since that page was read, wait for Refresh or reopening.
            guard let viewedResult else { return }
            let directory = session.directory
            let current = await Task.detached(priority: .utility) {
                JournalReader.isCurrent(viewedResult.snapshot, sessionDirectory: directory)
            }.value
            guard current, !Task.isCancelled, model.latestSnapshot == viewedResult.snapshot,
                  resume.appActive, let window = resume.window, window.isKeyWindow,
                  window.isVisible, !window.isMiniaturized else { return }
            markRead(viewedResult.run)
        }
        .onDisappear { model.cancel() }
        .onChange(of: held) { _, waiting in
            // Disabling the preview gives the field editor back to the window. Never take it from another control.
            if waiting {
                restoreFindFocus = findFocused
                showingOutline = false
            } else {
                if restoreFindFocus, showingFind, let window = resume.window, window.firstResponder === window {
                    findFocused = true
                }
                restoreFindFocus = false
            }
        }
    }

    private var historyMessages: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(model.messages) { message in
                        let hit = model.findResult?.selection
                        let highlight = hit?.messageID == message.id ? hit?.range : nil
                        HistoryMessageRow(message: message, highlight: highlight,
                                          targeted: model.promptTarget?.messageID == message.id, cwd: session.cwd).equatable()
                            .background(GeometryReader { geometry in
                                Color.clear.preference(key: HistoryFrames.self,
                                    value: [message.id: geometry.frame(in: .named("history-page"))])
                            })
                    }
                }
                .conversationFont()
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .coordinateSpace(name: "history-page")
            .onPreferenceChange(HistoryFrames.self) { readingPosition = ReadingPosition.first(in: $0) }
            .defaultScrollAnchor(.bottom)
            .id(model.page)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(white: 0.08))
            .overlay { overlay }
            .environment(\.colorScheme, .dark)
            .task(id: model.findResult?.requestID ?? model.promptTarget?.id) {
                await Task.yield()
                guard !Task.isCancelled else { return }
                if model.promptTarget != nil {
                    reader.scrollTo(HistoryMessageRow.Anchor.prompt, anchor: .top)
                } else if model.findResult?.selection != nil {
                    reader.scrollTo(HistoryMessageRow.Anchor.match, anchor: .center)
                }
            }
        }
    }

    private var turnRange: String {
        guard let turns = model.visibleTurns else { return "\(model.index.turnCount) turns" }
        let shown = turns.lowerBound == turns.upperBound ? "\(turns.lowerBound)" : "\(turns.lowerBound)–\(turns.upperBound)"
        return "Turns \(shown) of \(model.index.turnCount)"
    }

    private var status: String {
        guard case .ready = model.phase, !model.index.entries.isEmpty else { return "" }
        let range = model.range
        var text = "\(range.lowerBound + 1)–\(range.upperBound) of \(model.index.entries.count) messages · \(turnRange)"
        if model.index.skippedLines > 0 { text += " · \(model.index.skippedLines) lines skipped" }
        return text
    }

    /// An empty or unreadable journal cannot automatically clear the oldest unread result.
    @ViewBuilder private var reviewUnavailable: some View {
        if let unreadResult, live == nil, !held {
            Button("Mark Scheduled Result as Reviewed") { markRead(unreadResult) }
                .disabled(!resume.canSwitch)
        }
    }

    @ViewBuilder private var overlay: some View {
        switch model.phase {
        case .indexing:
            ProgressView("Reading journal…")
        case .failed(let message):
            ContentUnavailableView {
                Label("Can't preview this session", systemImage: "exclamationmark.triangle")
            } description: { Text(message) } actions: {
                Button("Retry") { model.load() }
                reviewUnavailable
            }
        case .ready:
            if let error = model.pageError {
                ContentUnavailableView {
                    Label("Can't read this page", systemImage: "exclamationmark.triangle")
                } description: { Text(error) } actions: {
                    Button("Reload") { model.load() }
                    reviewUnavailable
                }
            } else if model.index.entries.isEmpty {
                ContentUnavailableView {
                    Label("No messages yet", systemImage: "text.bubble")
                } actions: { reviewUnavailable }
            }
        }
    }
}

/// Restore by run serial, not session ID. A surviving companion shell is a fallback,
/// but a new session without a known History must never fall through to an older one.
struct ParkedProject {
    let run: UInt64?
    let shell: UInt64?
    let unmatched: Bool

    enum Destination: Equatable {
        case terminal(UInt64), shell(UInt64), history, empty
    }

    func destination(runs: [UInt64], shells: [UInt64]) -> Destination {
        if let run, runs.contains(run) { return .terminal(run) }
        if let shell, shells.contains(shell) { return .shell(shell) }
        return unmatched ? .empty : .history
    }
}

struct LocalWorkspace: View {
    @State private var tab = WorkspaceTab.projects
    @State private var inventory = ScheduleInventory()
    @State private var dashboard = NativeDashboard()
    @State private var source = ScheduleSource.native
    @State private var parked: ParkedProject?
    @State private var investigation: Investigation?
    @State private var draftRoute: NativeDraftActions.Route?

    private var canChangeTab: Bool { resume.canSwitch && resume.exitReturn == nil }

    private func changeTab(_ next: WorkspaceTab) {
        guard next != tab, canChangeTab else { return }
        if next == .schedules {
            let entry = resume.selected
            let companion = entry.flatMap { resume.shell(for: $0) }
            let shell = resume.shownShell ?? (companion?.visible == true ? companion?.id : nil)
            let target = ParkedProject(run: entry?.serial, shell: shell,
                                       unmatched: entry?.isNew == true && shownNewSession.found == nil)
            // Detach rather than obscure a live terminal. Unread activity must accrue while away.
            guard resume.select(nil) else { return }
            parked = entry != nil || shell != nil ? target : nil
            inventory.returnToSchedules()
            tab = .schedules
        } else {
            let target = parked
            showProjects()
            guard let target else { return }
            let destination = target.destination(runs: resume.terminals.map(\.serial), shells: resume.runningShells.map(\.id))
            if case .terminal(let serial) = destination {
                if let entry = resume.terminals.first(where: { $0.serial == serial }) { selectTab(entry, focus: true) }
                return
            }
            if target.unmatched {
                selection = nil
                followed = nil
                unmatchedExit = true
            }
            if case .shell(let id) = destination { resume.selectShell(id) }
        }
    }

    private func showProjects() {
        guard tab != .projects else { return }
        dashboard.close()
        inventory.leaveSchedules()
        parked = nil
        tab = .projects
    }

    /// Its saves are registered with the controller's guard, which the quit and window-close guards consult directly.
    @StateObject private var store = SessionStore(saveGuard: ResumeController.shared.settingsSaves)
    @ObservedObject private var resume = ResumeController.shared
    /// Only for showing why a Quit was refused.
    @ObservedObject private var saves = ResumeController.shared.settingsSaves
    @State private var selection: LocalSession.Ref?
    /// The selection taken from the shown new-session tab's found session (`NewSessionSelection`), while it still is.
    @State private var followed: NewSessionSelection.Followed?
    @State private var query = ""
    /// Sidebar-only (FW-011): remembered in the app's own preferences, off by default.
    @AppStorage(FocusMode.preference) private var focusMode = false
    /// An in-progress rename: the listed session as it was when Rename… was chosen (the snapshot every check and the
    /// save use) and the unsaved draft. Held here and edited above the List, never in a row, so the row leaving the list
    /// (Focus Mode, a background exit) or the List being replaced (a Focus Mode toggle) keeps the edit. `id` ties each
    /// editor's callbacks to its own edit, so a replaced editor cannot finish or change a newer one.
    private struct TitleEdit {
        let id = UUID()
        let session: LocalSession
        var draft: String
    }
    @State private var editing: TitleEdit?
    @State private var checkingDeletion = false
    @State private var deletion: SessionTrash?
    @State private var pin: PinnedHistory?
    /// A new session's return waits for a catalog committed after its final looks: the exit's serial and the commit count
    /// when the reload was asked for.
    @State private var returnCommit: (serial: UInt64, commits: Int)?
    /// The shown Freehand exited and its saved conversation could not be identified for certain.
    @State private var unmatchedExit = false
    /// FW-013: Freehand Scheduler's last recorded scheduled run per exact session ID, for this FREEHAND_HOME.
    @State private var scheduled: [String: ScheduledRun] = [:]
    @State private var scheduledReads: ScheduledReads?
    @State private var pendingReview: Set<ScheduledActivity.ID>?
    @State private var historyVisit = 0

    /// Ignore search and paging, but never include hidden projects or duplicate a terminal's entry.
    private var scheduledItems: [ScheduledActivity] {
        guard store.configured, !scheduled.isEmpty, let scheduledReads else { return [] }
        return ScheduledActivity.items(visible: store.visibleSessions, runs: scheduled, reads: scheduledReads) { session in
            resume.tab(forSession: session.id, in: store.projectInfo(session.cwd)) != nil
        }
    }

    private func openScheduled(_ choice: ScheduledActivity.ID) {
        guard scheduledItems.contains(where: { $0.id == choice }), resume.select(nil) else { return }
        // Even if already showing this session, load the latest page (it may have finished since opening).
        showProjects()
        historyVisit &+= 1
        selection = choice.ref
        followed = nil
    }

    private func review(_ choices: Set<ScheduledActivity.ID>) {
        guard resume.canSwitch else { return }
        let results = ScheduledActivity.results(choices, current: scheduledItems)
        scheduledReads?.acknowledge(results)
    }

    private func unreadResult(for id: String) -> ScheduledRun? {
        guard let run = scheduled[id], scheduledReads?.isUnread(run, sessionID: id) == true else { return nil }
        return run
    }

    /// How long an informational notice (not an error) stays before it clears itself.
    private static let noticeLifetime: Duration = .seconds(10)
    /// Pause between reads of Freehand Scheduler's ledgers while the window is open.
    private static let schedulerInterval: Duration = .seconds(10)

    /// Reads Scheduler status off the main thread, one read at a time, for the window's lifetime. Rows update only when
    /// the result changes; the list reloads (never explicitly, coalesced with a running Refresh) only when the policy
    /// sees a scheduled session appear unlisted (only against a committed catalog) or a recorded run end (on any poll).
    private func pollScheduler() async {
        guard let home = store.home else { return }
        if scheduledReads == nil { scheduledReads = ScheduledReads(home: home) }
        let agents = SchedulerStatus.launchAgentsPath(userHome: NSHomeDirectory())
        var policy = SchedulerRefreshPolicy()
        while !Task.isCancelled {
            let snapshot = await Task.detached(priority: .utility) {
                SchedulerStatus.read(home: home, launchAgents: agents)
            }.value
            guard !Task.isCancelled else { return }
            if snapshot.runs != scheduled { scheduled = snapshot.runs }
            let committed = store.phase == .ready && !store.refreshing
            let listed: Set<String>? = committed ? (snapshot.onDisk.isEmpty ? [] : Set(store.sessions.map(\.id))) : nil
            if policy.shouldRefresh(snapshot, listed: listed) { store.externalChanged() }
            try? await Task.sleep(for: Self.schedulerInterval)
        }
    }

    /// Preserve History behind a fresh launch without keeping its old row selected in AppKit.
    private var sidebarSelection: LocalSession.Ref? {
        if resume.shownShell != nil || resume.exitReturn != nil { return nil }
        let shown = shownNewSession
        return shown.tab == nil ? selection : shown.found
    }

    /// The mounted History, including one temporarily hidden by Schedules. Never mount one behind a parked terminal.
    private var historyRef: LocalSession.Ref? {
        parked == nil && resume.shownLoneShell == nil && resume.selected == nil && resume.exitReturn == nil ? selection : nil
    }

    /// Selection cannot change while a resume is being checked or handed off, a stop is being
    /// confirmed or a quit is pending. Choosing a session that has a terminal tab shows that tab; any other
    /// session shows its history while every terminal keeps running in its tab.
    private var guardedSelection: Binding<LocalSession.Ref?> {
        Binding(get: { sidebarSelection }, set: { ref in
            // Replacing a filtered table can echo its selection. That is not navigation:
            // reselecting a live session would steal focus from Rename or switch History to Live.
            guard tab == .projects, resume.canSwitch, ref != sidebarSelection else { return }
            if ref == nil, focusMode || resume.selected?.isNew == true || resume.shownShell != nil || resume.exitReturn != nil { return }
            // A held History's row left the table during an automatic reload; that is not the user deselecting it.
            if ref == nil, store.preview(for: selection)?.held == true { return }
            selection = ref
            followed = nil  // the user's own choice
            // The same launch-folder membership as the row's status: a found session listed under an unrelated folder
            // opens its history, not that tab.
            resume.select(ref.flatMap { resume.tab(forSession: $0.id, in: store.projectInfo($0.cwd))?.id })
        })
    }

    /// Tabs are switched by tab ID, so a tab whose session was filtered out or vanished after Refresh is still
    /// reachable. A resumed tab also selects its session in the sidebar; a new session selects the session found for it.
    /// `focus`: an explicit jump (unread) that also takes the keyboard from sidebar search, keeping its text.
    private func selectTab(_ entry: EmbeddedTerminal?, focus: Bool = false) {
        guard resume.select(entry?.id, focus: focus) else { return }
        followSidebar(entry)
    }

    /// After a tab was shown: a resumed tab selects its session in the sidebar; a new session the session found for it.
    private func followSidebar(_ entry: EmbeddedTerminal?) {
        if case .resume(let target, _)? = entry?.launch {
            selection = target.session.ref
            followed = nil
        } else {
            followShownNewSession()
        }
    }

    /// Activity (toolbar or Workspace menu): shows the conversation or shell without touching the search or launching.
    /// The controller validates the entry before navigating; the sidebar follows only a successful choice.
    private func chooseActivity(_ target: ActivityItem.Target) {
        guard resume.choose(target) else { return }
        showProjects()
        guard let entry = resume.selected else { return }  // a lone shell keeps History behind it
        followSidebar(entry)
    }

    /// The header's History side for a running tab: its saved conversation, while the sidebar lists it (a resumed
    /// session, or the session a new one was found to have created, under its launch folder). Freehand keeps running.
    private func historyAction(_ entry: EmbeddedTerminal) -> (() -> Void)? {
        let ref: LocalSession.Ref?
        switch entry.launch {
        case .resume(let target, _):
            ref = store.visibleSessions.contains { $0.ref == target.session.ref } ? target.session.ref : nil
        case .fresh:
            ref = NewSessionSelection.shown(entry, in: store.listing).found
        }
        guard let ref else { return nil }
        return {
            guard resume.select(nil) else { return }
            selection = ref
            followed = nil
        }
    }

    /// Applies `ResumeController.exitReturn`: the ended conversation's History, or no selection when it could not be
    /// identified. A new session's waits for its final looks and for a catalog committed afterwards, so its final title
    /// is listed; nothing is guessed. A resumed one not listed now (a Refresh skipped it during a metadata rewrite) waits
    /// for that post-exit catalog too before giving up (`ExitReturn.step`). Called on changes of the return and of the
    /// committed catalog.
    private func applyExitReturn() {
        guard let target = resume.exitReturn else {
            returnCommit = nil
            return
        }
        let asked = returnCommit?.serial == target.serial ? returnCommit?.commits : nil
        let next: LocalSession.Ref?
        switch target.step(in: store.listing, asked: asked, commits: store.commits, refreshing: store.refreshing) {
        case .wait:
            return
        case .reload:
            returnCommit = (target.serial, store.commits)
            // A new session's confirmed match is reconciled like other synced sessions; a resumed one needs one reload.
            let confirmed = target.fresh == nil ? [] : [target.session].compactMap { $0 }
            store.syncChanged(resume.syncedSessions + confirmed)
            return
        case .apply(let ref):
            next = ref
        }
        selection = next
        followed = nil
        unmatchedExit = next == nil && target.fresh != nil
        returnCommit = nil
        resume.finishReturn(target.serial)
    }

    /// While a new-session tab is shown (whether it was launched, chosen or is running in front), the sidebar selection
    /// follows the session found for it once the sidebar lists it, so Back to History shows that session. Selections
    /// behind History or another tab are never changed. Called when the shown tab or its computed visible match changes
    /// (`shownNewSession`), and when a tab is chosen.
    private func followShownNewSession() {
        let shown = shownNewSession
        let next = NewSessionSelection.update(.init(selection: selection, followed: followed), shownFresh: shown.tab,
                                              found: shown.found)
        if next.selection != selection { selection = next.selection }
        if next.followed != followed { followed = next.followed }
    }

    /// The shown new-session tab and its found session while the sidebar lists it under a project the tab was launched
    /// in. Computed from the tab, the found session, the hidden settings and the folder snapshot, so it also changes
    /// when only visibility changes (a hidden parent project shown again with the same metadata).
    private var shownNewSession: NewSessionSelection.Shown {
        NewSessionSelection.shown(resume.selected, in: store.listing)
    }

    var body: some View {
        let request = inventory.request
        workspace
            .task(id: request) { await inventory.read(request) }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
                if let window = note.object as? NSWindow, window === resume.window { dashboard.close(); inventory.stop() }
            }
            .sheet(item: $draftRoute, onDismiss: {
                if tab == .schedules && source == .native { dashboard.refresh(home: store.home?.path) }
            }) { entry in
                NativeDraftView(home: entry.home, projects: entry.projects, new: entry.new)
            }
            .sheet(item: $investigation) { ScheduleAsk(pin: $0) }
            .onChange(of: scheduledItems, initial: true) { _, items in
                if resume.scheduledActivity != items { resume.scheduledActivity = items }
            }
            .onDisappear { dashboard.close(); inventory.stop(); resume.scheduledActivity = [] }
            .onReceive(resume.openScheduled) { openScheduled($0) }
            .onReceive(resume.reviewScheduled) { if resume.canSwitch { pendingReview = $0 } }
            .alert("Mark all scheduled results as reviewed?", isPresented: Binding(
                get: { pendingReview != nil }, set: { if !$0 { pendingReview = nil } }), presenting: pendingReview) { choices in
                Button("Mark as Reviewed") { review(choices) }
                Button("Cancel", role: .cancel) {}
            } message: { choices in
                Text("This clears \(choices.count) scheduled results from Activity and Focus Mode across all listed projects, including failures and interruptions. History is kept. Hidden projects and running sessions are excluded.")
            }
            .alert("Delete session?", isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
                   presenting: deletion) { request in
                Button("Move to Trash", role: .destructive) {
                    let id = request.session.id
                    store.delete(request, resume: resume, scheduled: scheduled[id]) {
                        if selection?.id == id { selection = nil; followed = nil }
                        if pin?.session.id == id { pin = nil }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { request in
                Text("\(request.session.displayTitle)\n\(request.session.id)\n\nClose this session in other Freehand windows first. Its saved conversation will move to Freehand Trash, not the Mac Trash. Project files stay in place.")
            }
    }

    private var projectSidebar: some View {
        let sections = sidebarSections()
        return VStack(spacing: 0) {
            // Outside the List and its `.id(focusMode)`: a rename survives its row leaving and the List being replaced.
            if inventory.watching {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let counts = inventory.counts(at: Date())
                    WatchStrip(title: counts == nil ? "Waiting for sample…" : "Watching schedules",
                               counts: counts, stop: inventory.stop)
                }
            } else if inventory.problem != nil {
                WatchStrip(title: "Watch unavailable", counts: nil, stop: inventory.stop)
            }
            renameBar
            List(selection: guardedSelection) {
                ForEach(sections) { section in
                    let project = section.project
                    ProjectSection(name: project.name, count: section.rest.count, query: query, paged: !focusMode) { limit in
                        // Newest new session first; once its created session is found and listed, that row takes its place.
                        ForEach(section.top) { row in
                            if let session = row.session {
                                sessionRow(session, in: section.folder).tag(session.ref)
                            } else {
                                newSessionRow(row.tab)
                            }
                        }
                        ForEach(section.rest.prefix(limit)) { session in
                            sessionRow(session, in: section.folder).tag(session.ref)
                        }
                        if !focusMode && project.sessions.isEmpty && section.hasNoTabs {
                            emptyProjectRow(project)
                        }
                    } header: {
                        projectHeader(project)
                    }
                }
            }
            // Like entering Search, switch tables instead of reconciling paged and unpaged rows in
            // one AppKit selection callback. The detail column and its selection keep their identities.
            .id(focusMode)
            .disabled(!resume.canSwitch)
            .overlay { sidebarOverlay(isEmpty: sections.isEmpty) }
            .safeAreaInset(edge: .bottom) { footer(focusRows: focusMode ? sections.reduce(0) { $0 + $1.top.count + $1.rest.count } : nil) }
        }
    }

    @ViewBuilder private var projectDetail: some View {
        if let shell = resume.shownLoneShell {
            LoneShellPane(shell: shell, controller: resume)
        } else if let entry = resume.selected {
            terminalDetail(entry)
        } else if resume.exitReturn != nil {
            // Briefly, while a new session's saved conversation is confirmed; never another conversation.
            ProgressView("Finding the saved conversation…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let home = store.home, let shown = store.preview(for: historyRef) {
            let session = shown.session
            let live = resume.tab(forSession: session.id, in: store.projectInfo(session.cwd))
            // Keep the page on rename and on automatic reloads (another terminal's exit, sync). Reload when other
            // metadata changes, or when a Refresh the user asked for finds a newer journal.
            LocalHistory(session: session, home: home, resume: resume,
                         reserved: resume.reservation(matching: store.info(session.cwd)) != nil,
                         live: live, held: shown.held || tab != .projects, showLive: { if let live { selectTab(live) } }, pin: $pin,
                         unreadResult: unreadResult(for: session.id)) { run in
                guard tab == .projects, historyRef == session.ref, store.preview(for: historyRef)?.held == false,
                      scheduled[session.id] == run else { return }
                scheduledReads?.acknowledge(run, sessionID: session.id)
            }
                .id(store.historyIdentity(session))
                .id(historyVisit)
                // An automatic reload omitted it (`SessionStore.heldPreview`): stay mounted, so its page and Find
                // survive until it is listed again, but show, announce and accept nothing meanwhile.
                .projectPane(active: !shown.held && tab == .projects)
                .overlay {
                    if shown.held && tab == .projects {
                        ProgressView("Checking the saved conversation…")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
        } else if tab == .projects {
            ContentUnavailableView("Select a conversation", systemImage: "terminal",
                                   description: unmatchedExit ? Text("Freehand has exited. Its saved conversation could not be identified for certain, so choose it in the sidebar.") : nil)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func changeSource(_ next: ScheduleSource) {
        guard next != source else { return }
        if next == .native { inventory.stop() } else { dashboard.close() }
        source = next
    }

    private var workspace: some View {
        WorkspaceSplit(tab: Binding(get: { tab }, set: changeTab),
                       query: tab == .projects ? $query : (source == .native ? $dashboard.query : $inventory.query),
                       canSwitch: canChangeTab, localToolbar: true) {
            if tab == .projects {
                projectSidebar
            } else {
                VStack(spacing: 8) {
                    Picker("Schedule source", selection: Binding(get: { source }, set: changeSource)) {
                        Text("Native").tag(ScheduleSource.native)
                        Text("Registered").tag(ScheduleSource.registered)
                    }.pickerStyle(.segmented).labelsHidden().padding(.horizontal, 12)
                    if inventory.watching && source == .registered {
                        Text("Switching to Native stops Watch.").font(.caption).foregroundStyle(.secondary)
                    }
                    if source == .native {
                        NativeScheduleSidebar(dashboard: dashboard)
                    } else {
                        ScheduleSidebar(inventory: inventory)
                    }
                }
            }
        } actions: {
            if tab == .projects {
                Button { addProjectFolder() } label: { Label("Add Project Folder…", systemImage: "folder.badge.plus") }
                    // Held until config.json has been read, and while another hide or add is being saved.
                    .disabled(!store.canChangeSettings || !resume.canSwitch)
                    .help("Add an existing folder to Freehand's project list (config.json web_projects.added), or show a hidden one again. It is not pinned, and nothing in the folder changes.")
                Button { store.refresh(explicit: true) } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .keyboardShortcut("r").disabled(store.phase == .loading || resume.isBusy || store.settingsBusy)
                    .help("Reload the session list (⌘R)")
            }
        } status: {
            // In the toolbar row, so it stays available with the sidebar collapsed, filtered or a project hidden.
            ActivityControl(controller: resume, choose: chooseActivity)
        } detail: {
            VStack(spacing: 0) {
                // In the detail column, so they stay visible with the sidebar collapsed; never alerts.
                notices
                ZStack {
                    projectDetail
                    if tab == .schedules {
                        if source == .native {
                            NativeScheduleDetail(dashboard: dashboard, store: store, draftRoute: $draftRoute)
                        } else {
                            ScheduleDetail(inventory: inventory, investigation: $investigation)
                        }
                    }
                }
            }
            // Mounted with the detail column, so End Terminal… works for any shell, shown or not.
            .modifier(ShellStopPrompt(resume: resume))
        }
        .frame(minWidth: 760, minHeight: 440)
        .background(WindowReader { resume.window = $0 })
        .onReceive(resume.activate) { chooseActivity($0) }
        // A foreground exit returns to that conversation's History; any navigation meanwhile cancels it.
        .onChange(of: resume.exitReturn) { applyExitReturn() }
        // Which History the detail column displays; any navigation away drops one held across an automatic reload.
        .onChange(of: historyRef, initial: true) { _, ref in store.showPreview(ref) }
        .onChange(of: store.commits) { applyExitReturn() }
        .onChange(of: selection) { if selection != nil { unmatchedExit = false } }
        .onChange(of: resume.selectedID) {
            if resume.selectedID != nil {
                showProjects()
                unmatchedExit = false
            }
        }
        // A previous-session action starts from the footer, not a selected history row.
        // Follow only a committed launch, never a failed preflight or menu preview.
        .onChange(of: resume.selectedID) {
            if case .resume(let target, _)? = resume.selected?.launch, target.expectedFolder != nil {
                selection = target.session.ref
                followed = nil
            }
        }
        .onReceive(resume.jumpToUnread) {
            switch resume.firstUnreadActivity {
            case .scheduled(let item, _): openScheduled(item.id)
            case .terminal(let item): item.perform(in: resume, choose: chooseActivity)
            case nil: break
            }
        }
        .task { store.refresh(explicit: true) }
        .task { await pollScheduler() }
        .onChange(of: pinnedSession?.ref) {
            if pinnedSession == nil { pin = nil }
        }
        .task(id: pin?.id) { await validatePin() }
        .task(id: store.phase) {
            if store.phase == .ready { await validatePin() }
        }
        .task(id: resume.selectedID) {
            if resume.selectedID != nil { await validatePin() }
        }
        // While the app is in the background the selected tab is not being watched: a turn finishing then is unread
        // until the app is active again.
        .onAppear { resume.setAppActive(NSApp?.isActive ?? true) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            resume.setAppActive(true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            resume.setAppActive(false)
        }
        // A new session is listed as soon as Freehand writes it, and again when its metadata (title) changes, and the
        // list is reloaded once more when any Freehand exits (its title and last activity). Each reload applies the hidden
        // settings and search as usual. A reload never cancels one still running, and a confirmed session the committed
        // list lacks (or lists with older metadata) is retried a few times by the store (`SessionStore.syncChanged`).
        .onChange(of: store.sessions) { resume.refreshResumedTitles(store.sessions) }
        .onChange(of: resume.newSessionsChanged) { store.syncChanged(resume.syncedSessions) }
        .onChange(of: resume.exits) { store.syncChanged(resume.syncedSessions) }
        // The folders of each tab's found session are captured off the main thread as soon as it is found, and at every
        // Refresh, so one whose project is an alias of a hidden folder stays hidden, also while its metadata is unreadable.
        .onChange(of: resume.terminals.compactMap(\.discovered), initial: true) { _, found in _ = store.track(found) }
        // The shown new-session tab's found session becomes the sidebar selection once listed under its launch folder: at
        // discovery (also when already listed), at the Refresh that lists it, when that tab is shown, and when only its
        // visibility changes (a hidden parent project shown again or hidden, with unchanged metadata).
        .onChange(of: shownNewSession) { followShownNewSession() }
        // Informational notices clear themselves; errors stay until dismissed.
        .task(id: store.notice) {
            guard let shown = store.notice else { return }
            try? await Task.sleep(for: Self.noticeLifetime)
            if !Task.isCancelled, store.notice == shown { store.notice = nil }
        }
        // Freehand stop confirmation: it can interrupt a turn. Pinned to one session ID: it stops that child
        // only, whichever tab is shown, and closes if it ends.
        .alert("Stop Freehand?", isPresented: Binding(get: { resume.stopConfirmation != nil }, set: { if !$0 { resume.cancelStop() } }),
               presenting: resume.stopConfirmation) { id in
            Button("Stop", role: .destructive) { resume.confirmStop(id) }
            Button("Cancel", role: .cancel) { resume.cancelStop() }
        } message: { id in
            Text(resume.stopMessage(id))
        }
    }

    private var pinnedSession: LocalSession? { pin?.current(in: store) }

    private func validatePin() async {
        guard let saved = pin else { return }
        let current = await Task.detached(priority: .utility) { saved.unchanged() }.value
        guard !Task.isCancelled, saved.id == pin?.id else { return }
        if !current || pinnedSession == nil { pin = nil }
    }

    private func unpin() {
        pin = nil
        if let view = resume.terminal { view.window?.makeFirstResponder(view) }
    }

    private func terminalDetail(_ entry: EmbeddedTerminal) -> some View {
        SessionTerminalDetail(entry: entry, controller: resume, store: store,
                              pin: pin, pinnedSession: pinnedSession, unpin: unpin, showHistory: historyAction(entry))
    }

    /// Errors first (each until dismissed), then why a Quit was refused, then a short self-clearing notice. ⇧⌘D dismisses
    /// only the highest-priority dismissible one shown (settings error, then launch error, then why Freehand ended, then
    /// notice); the quit refusal
    /// is not dismissible and never takes it.
    @ViewBuilder private var notices: some View {
        if let message = store.settingsError {
            InlineNotice(style: .error, title: store.settingsErrorHeading, message: message, shortcut: true) {
                store.settingsError = nil  // acknowledges the failure: releases the quit guard and allows saving again
                keepTerminalFocus()
            }
            Divider()
        }
        if let message = resume.error {
            InlineNotice(style: .error, title: "Can't start Freehand", message: message,
                         shortcut: store.settingsError == nil) {
                resume.error = nil
                keepTerminalFocus()
            }
            Divider()
        }
        if let failure = resume.exitFailure {
            // Does not block Resume Here, which the conversation's History offers meanwhile.
            InlineNotice(style: .error, title: "Freehand ended in \(TextSafety.singleLine(failure.project)) / \(TextSafety.singleLine(failure.title))",
                         message: failure.message, shortcut: store.settingsError == nil && resume.error == nil) {
                resume.exitFailure = nil
                keepTerminalFocus()
            }
            Divider()
        }
        if let refusal = saves.quitRefusal {
            InlineNotice(style: .warning, title: nil, message: refusal, onDismiss: nil)
            Divider()
        }
        if let message = store.notice {
            InlineNotice(style: .info, title: nil, message: message,
                         shortcut: store.settingsError == nil && resume.error == nil && resume.exitFailure == nil) {
                store.notice = nil
                keepTerminalFocus()
            }
            Divider()
        }
    }

    /// After a notice is dismissed with the mouse, typing still goes to the shown terminal if nothing else took focus.
    private func keepTerminalFocus() {
        guard let view = resume.terminal, let window = view.window else { return }
        if window.firstResponder == nil || window.firstResponder === window { window.makeFirstResponder(view) }
    }

    /// Tooltip for a session row: everything the single line leaves out.
    private func details(_ session: LocalSession) -> String {
        var lines = [session.displayTitle, session.id]
        if let date = session.lastActivity {
            lines.append("Last activity \(date.formatted(date: .abbreviated, time: .shortened))")
        }
        if session.interactive == false { lines.append("Non-interactive") }
        return lines.joined(separator: "\n")
    }

    /// "now", "5m", "2h", "3d", "2w", "4mo", "1y" since the journal last changed.
    private static func shortAge(_ date: Date, now: Date = Date()) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        let day = 86_400.0
        switch seconds {
        case ..<60.0: return "now"
        case ..<3_600.0: return "\(Int(seconds / 60))m"
        case ..<day: return "\(Int(seconds / 3_600))h"
        case ..<(day * 7): return "\(Int(seconds / day))d"
        case ..<(day * 30): return "\(Int(seconds / (day * 7)))w"
        case ..<(day * 365): return "\(Int(seconds / (day * 30)))mo"
        default: return "\(Int(seconds / (day * 365)))y"
        }
    }

    // MARK: Projects

    /// One listed project and its rows, in sidebar order.
    private struct SidebarSection: Identifiable {
        let project: ProjectEntry
        let folder: FolderInfo
        /// No new-session tab was launched in this folder (search and Focus Mode aside).
        let hasNoTabs: Bool
        let top: [NewSessionRows.Top]
        let rest: [LocalSession]
        var id: String { project.id }
    }

    /// The listed projects with the search applied exactly as before, then, in Focus Mode, only rows whose conversation is
    /// active here, scheduled in progress or awaiting review. Drop projects left empty.
    private func sidebarSections() -> [SidebarSection] {
        if focusMode && resume.terminals.isEmpty && scheduled.isEmpty { return [] }
        let listing = store.listing
        return store.projects(matching: query).compactMap { project in
            let fresh = newTabs(in: project)
            let folder = store.info(project.folder)
            let rows = NewSessionRows.split(tabs: fresh, sessions: project.sessions, listing: listing, query: query)
            guard focusMode else {
                return SidebarSection(project: project, folder: folder, hasNoTabs: fresh.isEmpty, top: rows.top, rest: rows.rest)
            }
            // The same lookup as `sessionRow`; a placeholder row shows its own tab's status.
            let status = { (session: LocalSession) in resume.tab(forSession: session.id, in: folder)?.status }
            guard let kept = FocusMode.rows(top: rows.top, rest: rows.rest,
                                            topStatus: { row in row.session.flatMap(status) ?? row.tab.status },
                                            restStatus: status, scheduled: { session in
                scheduled[session.id]?.outcome == .running || unreadResult(for: session.id) != nil
            }) else { return nil }
            return SidebarSection(project: project, folder: folder, hasNoTabs: fresh.isEmpty, top: kept.top, rest: kept.rest)
        }
    }

    /// The Workspace menu and ⇧⌘F remain available when the sidebar is collapsed.
    private var focusToggle: some View {
        Button { focusMode.toggle() } label: {
            Label("Focus Mode", systemImage: "line.3.horizontal.decrease.circle")
                .labelStyle(.iconOnly)
                .font(.system(size: 16))
                .symbolVariant(focusMode ? .fill : .none)
                .foregroundStyle(Color.secondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(focusMode
              ? "Focus Mode is on: only active conversations and results to review are listed. Click to show all projects (\(FocusMode.shortcutHint))"
              : "Focus Mode: list only projects with active conversations or results to review (\(FocusMode.shortcutHint))")
        .accessibilityLabel("Focus Mode")
        .accessibilityValue(focusMode ? "On" : "Off")
        .accessibilityHint("Shows only active conversations and results to review in the sidebar. Shift-Command-F")
        .accessibilityAddTraits(focusMode ? .isSelected : [])
    }

    /// New-session tabs (live or ended, until closed) launched in this project's folder. Matched by the same launch
    /// path and identity rule as the controller's reservation, against the folder as captured at Refresh, never by
    /// reinterpreting the tab's path through the latest mapping: a launch path that now links to another folder does
    /// not move its tab there. A tab whose folder no project names stays in the tab strip and the footer menu, and so
    /// does one whose found session config.json hides (such as a pinned worktree of a hidden project).
    private func newTabs(in project: ProjectEntry) -> [EmbeddedTerminal] {
        NewSessionRows.tabs(resume.terminals, in: store.info(project.folder), isHidden: { store.hides($0) })
    }

    /// Open tabs counted in a project header: resumed sessions by the folder their session is grouped under,
    /// new sessions as listed by `newTabs`. Sessions hidden by config.json are not counted (their tabs keep running).
    private func liveTabs(in project: ProjectEntry) -> [EmbeddedTerminal] {
        let fresh = Set(newTabs(in: project).map(\.id))
        return resume.terminals.filter { entry in
            if entry.isNew { return fresh.contains(entry.id) }
            if case .resume(let target, _) = entry.launch, store.isHidden(target.session) { return false }
            return store.folder(entry.cwd) == project.folder
        }
    }

    /// The live new session that reserves this project's folder: exactly what `requestNew` would show instead of
    /// starting another, as both use `ResumeController.reservation(matching:)`.
    private func reservation(_ project: ProjectEntry) -> EmbeddedTerminal? {
        resume.reservation(matching: store.info(project.folder))
    }

    /// Explicit New Session: checked, re-checked, then started in a new tab (or the reserving tab is shown).
    private func startNew(_ project: ProjectEntry) {
        guard let home = store.home else { return }
        resume.launchNew(folder: project.folder, name: project.name, home: home)
    }

    private func canStartNew(_ project: ProjectEntry) -> Bool {
        store.home != nil && !project.missing && !resume.isBusy && resume.canSwitch
    }

    /// Lets the user pick an existing folder and adds it to config.json `web_projects.added` (showing it again if it was
    /// hidden). It is not pinned. The panel cannot create folders; nothing is written there.
    private func addProjectFolder() {
        guard resume.canSwitch, store.canChangeSettings else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = "Add Project"
        panel.message = "Choose a project folder to add to Freehand's project list (config.json in FREEHAND_HOME). A hidden folder is shown again. Nothing in the folder is changed."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        store.add(url.path)
    }

    private func canHide(_ project: ProjectEntry) -> Bool { store.canChangeSettings && resume.canSwitch }

    private func projectHeader(_ project: ProjectEntry) -> some View {
        let live = liveTabs(in: project)
        let summary = TerminalSummary(live)
        let reserved = reservation(project) != nil
        return HStack(spacing: 4) {
            // The folder path is not shown; it is in the tooltip and the accessibility label.
            HStack(spacing: 4) {
                let name = Text(project.name).lineLimit(1).truncationMode(.middle)
                if let detail = project.disambiguation {
                    let parent = Text(detail).font(WorkspaceType.detail).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 4) { name; parent }.fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 1) { name; parent }
                    }
                } else {
                    name
                }
                if project.missing {
                    Image(systemName: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                        .help("This pinned folder no longer exists")
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(headerLabel(project))
            Spacer(minLength: 0)
            if !live.isEmpty {
                // One glyph for the most urgent tab (unread, running, open) and the open count; shown collapsed too.
                HStack(spacing: 3) {
                    TerminalStatusGlyph(status: summary.top)
                    Text("\(summary.open)").font(WorkspaceType.badge).foregroundStyle(summary.top.color)
                }
                .help("Freehand in this folder: \(summary.label). \(summary.top.help)")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Freehand in this folder: \(summary.label)")
            }
            Button { startNew(project) } label: {
                Image(systemName: reserved ? "terminal.fill" : "plus")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(!canStartNew(project))
            .help(reserved ? "Show the new session that is open in this folder"
                           : "New Session — check this folder, then start a fresh Freehand here, in a live terminal")
            .accessibilityLabel(reserved ? "Show new session in \(project.name)" : "New session in \(project.name)")
            pinButton(project)
        }
        .help(TextSafety.singleLine(project.folder))
        .contextMenu {
            Button(reserved ? "Show New Session" : "New Session") { startNew(project) }.disabled(!canStartNew(project))
            if let path = project.pinnedPath {
                Button("Unpin Project") { store.unpin(path) }
            } else {
                Button("Pin Project") { store.pin(project.folder) }
            }
            Divider()
            // Reversible: Add Project Folder shows it again. Feedback is an inline notice, not a dialog.
            Button("Hide Project") { store.hide(project.folder, name: project.name) }.disabled(!canHide(project))
        }
    }

    private func pinButton(_ project: ProjectEntry) -> some View {
        Button {
            if let path = project.pinnedPath { store.unpin(path) } else { store.pin(project.folder) }
        } label: {
            // One pin symbol: filled when pinned, outlined when not. Always visible, never hover-only.
            Image(systemName: project.isPinned ? "pin.fill" : "pin")
                .font(.system(size: 11))
                .foregroundStyle(project.isPinned ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(project.isPinned ? "Pinned. Click to unpin this folder from the sidebar. Nothing on disk changes." : "Pin this folder in the sidebar")
        .accessibilityLabel(project.isPinned ? "Unpin \(project.name)" : "Pin \(project.name)")
    }

    /// Spoken project header: name, disambiguation, pin and missing state, and the folder the screen leaves out.
    private func headerLabel(_ project: ProjectEntry) -> String {
        var parts = ["Project \(project.name)"]
        if let detail = project.disambiguation { parts.append(detail) }
        if project.isPinned { parts.append("pinned") }
        if project.missing { parts.append("folder not found") }
        parts.append("folder \(TextSafety.singleLine(project.folder))")
        return parts.joined(separator: ", ")
    }

    /// One line: title, then a short age, or the terminal status when the session has a tab. The full title, session
    /// ID, date and non-interactive flag are in the tooltip and the accessibility label. `project`: the captured folder
    /// of the project the row is listed under; a new-session tab's status is shown only where it was launched.
    private func sessionRow(_ session: LocalSession, in project: FolderInfo) -> some View {
        let entry = resume.tab(forSession: session.id, in: project)
        // A live terminal here wins over the Scheduler's recorded run (FW-013).
        let run = entry == nil ? scheduled[session.id] : nil
        let unread = run != nil && unreadResult(for: session.id) != nil
        var spoken = [session.displayTitle]
        if let date = session.lastActivity { spoken.append(date.formatted(.relative(presentation: .named))) }
        if session.interactive == false { spoken.append("non-interactive") }
        if let entry { spoken.append(statusSpoken(entry)) }
        if let run { spoken.append(run.spoken) }
        if unread { spoken.append("unread") }
        spoken.append("session \(session.id)")
        let selected = resume.selectedID.map { $0 == entry?.id } ?? (guardedSelection.wrappedValue == session.ref)
        return TreeRow(selected: selected) {
            HStack(spacing: 6) {
                Text(session.displayTitle).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 4)
                if let entry {
                    tabStatus(entry)
                } else {
                    if let run {
                        Image(systemName: run.outcome.symbol).font(.system(size: 11))
                            .foregroundStyle(Self.color(run.outcome, unread: unread)).fixedSize().accessibilityHidden(true)
                    }
                    if let date = session.lastActivity {
                        Text(Self.shortAge(date)).font(WorkspaceType.count).foregroundStyle(.secondary).fixedSize()
                    }
                }
            }
        }
        .help(([details(session)] + (run?.details ?? []) + (unread ? ["Unread scheduled result"] : [])).joined(separator: "\n"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken.joined(separator: ", "))
        .contextMenu {
            if unread, let run {
                Button("Mark Scheduled Result as Reviewed") { review([.init(ref: session.ref, run: run)]) }
                    .disabled(!resume.canSwitch)
            }
            Button("Rename…") { editing = TitleEdit(session: session, draft: session.displayTitle) }
                .disabled(!store.canChangeSettings || !resume.canSwitch || checkingDeletion)
            Divider()
            Button("Delete…", role: .destructive) { requestDeletion(session) }
                .disabled(checkingDeletion || !canDelete(session))
                .help(!resume.terminals.isEmpty ? "Close Freehand tabs first" :
                      scheduled[session.id]?.outcome == .running ? "Scheduled run in progress" : "Move to Freehand Trash")
        }
    }

    private func canDelete(_ session: LocalSession) -> Bool {
        editing == nil && store.canDelete(session, resume: resume, scheduled: scheduled[session.id])
    }

    private func requestDeletion(_ session: LocalSession) {
        guard !checkingDeletion, canDelete(session), let home = store.home else { return }
        checkingDeletion = true
        Task {
            defer { checkingDeletion = false }
            do {
                let request = try await Task.detached(priority: .userInitiated) {
                    try SessionTrash.prepare(session, home: home)
                }.value
                guard canDelete(session) else { throw SessionTrash.Failure.changed }
                deletion = request
            } catch {
                store.deletionError(error)
            }
        }
    }

    /// The rename field, directly above the List, naming the session it renames. Shown while its session is not hidden
    /// by config.json: hiding it removes the field, which cancels the edit, so the title is not shown for a hidden
    /// project. Return saves (only a changed title), Escape or moving focus elsewhere cancels; nothing saves by itself.
    @ViewBuilder private var renameBar: some View {
        if let edit = editing, !store.isHidden(edit.session) {
            let id = edit.id
            VStack(alignment: .leading, spacing: 2) {
                Text("Rename \(TextSafety.singleLine(edit.session.projectName)) / \(edit.session.displayTitle)")
                    .font(WorkspaceType.detail).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .help("Session \(edit.session.id)")
                SessionTitleEditor(session: edit.session, draft: Binding(
                    get: { editing?.id == id ? editing?.draft ?? "" : "" },
                    set: { if editing?.id == id { editing?.draft = $0 } }
                )) { title in finishRename(id, title: title) }
            }
            .id(id)
            .padding(.horizontal, 12).padding(.bottom, 4)
            .disabled(!resume.canSwitch)
        }
    }

    /// Ends the edit `id` if it is still the current one; a non-nil title saves the original snapshot under it.
    private func finishRename(_ id: UUID, title: String?) {
        guard let edit = editing, edit.id == id else { return }
        editing = nil
        if let title, resume.canSwitch {
            store.rename(edit.session, to: title, onSaved: resume.didRename)
        }
    }

    private func newSessionRow(_ entry: EmbeddedTerminal) -> some View {
        let detail = "Session not listed yet · folder reserved until it exits"
        return Button { selectTab(entry) } label: {
            TreeRow(selected: resume.selectedID == entry.id) {
                HStack(spacing: 6) {
                    Text(entry.title).italic().lineLimit(1)
                    Spacer(minLength: 4)
                    tabStatus(entry)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show this new session's terminal\n\(detail)")
        .accessibilityLabel("New session, \(detail), \(statusSpoken(entry))")
    }

    static func color(_ outcome: ScheduledRun.Outcome, unread: Bool) -> Color {
        switch outcome {
        case .running: return .blue
        case .completed: return unread ? TerminalStatus.unread.color : .secondary
        case .failed: return .red
        case .interrupted: return .orange
        }
    }

    private func statusSpoken(_ entry: EmbeddedTerminal) -> String {
        let shown = resume.selectedID == entry.id
        let unread = entry.hasUnreadTurn && entry.status != .unread ? ", turn finished, unread" : ""
        return "Terminal \(entry.status.spoken)\(unread)\(shown ? ", shown" : "")\(entry.showsNewOutput ? ", new output" : "")"
    }

    /// New output belongs in the tooltip and spoken label, not a second status glyph.
    private func tabStatus(_ entry: EmbeddedTerminal) -> some View {
        let shown = resume.selectedID == entry.id
        let unread = entry.hasUnreadTurn && entry.status != .unread ? " Turn finished · unread." : ""
        return TerminalStatusBadge(status: entry.status)
            .help("Live terminal\(shown ? " (shown)" : "")\(entry.showsNewOutput ? ", new output since last shown" : ""). \(entry.status.help)\(unread)")
            .accessibilityLabel(statusSpoken(entry))
    }

    @ViewBuilder private func emptyProjectRow(_ project: ProjectEntry) -> some View {
        if project.missing {
            TreeRow {
                HStack(spacing: 6) {
                    Label("Folder not found", systemImage: "exclamationmark.triangle").font(WorkspaceType.detail).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if let path = project.pinnedPath { Button("Unpin") { store.unpin(path) }.controlSize(.small) }
                }
            }
        } else {
            TreeRow {
                HStack(spacing: 6) {
                    Text(query.isEmpty ? "No sessions yet" : "No matching sessions").font(WorkspaceType.detail).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button("New Session") { startNew(project) }.controlSize(.small).disabled(!canStartNew(project))
                        .help("Check this folder, then start a fresh Freehand here, in a live terminal")
                }
            }
        }
    }

    @ViewBuilder private func sidebarOverlay(isEmpty: Bool) -> some View {
        switch store.phase {
        case .loading:
            if store.projects(matching: "").isEmpty { ProgressView("Reading sessions…") }
        case .failed(let message):
            ContentUnavailableView {
                Label("Can't list sessions", systemImage: "exclamationmark.triangle")
            } description: { Text(message) } actions: { Button("Retry") { store.refresh(explicit: true) } }
        case .ready:
            // Any listed project (pinned, discovered or added by config.json) means the sidebar is not empty.
            if store.projects(matching: "").isEmpty {
                ContentUnavailableView {
                    Label("No Freehand sessions", systemImage: "tray")
                } description: {
                    Text((store.folderMissing ? "No sessions folder in \(store.home?.path ?? "FREEHAND_HOME"). " : "")
                         + "Add a project folder to start a new session there, or start one with freehand and refresh.")
                } actions: {
                    Button("Add Project Folder…") { addProjectFolder() }.disabled(!store.canChangeSettings || !resume.canSwitch)
                }
            } else if isEmpty && focusMode {
                ContentUnavailableView {
                    Label("No active conversations", systemImage: "line.3.horizontal.decrease.circle")
                } description: {
                    Text(query.isEmpty ? "Focus Mode lists active conversations and results to review."
                                       : "No activity matches “\(query)”.")
                } actions: {
                    Button(query.isEmpty ? "Show All Projects" : "Search All Projects") { focusMode = false }
                }
            } else if isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
    }

    /// `focusRows`: the rows Focus Mode lists, or nil when it is off.
    @ViewBuilder private func footer(focusRows: Int?) -> some View {
        let visible = store.visibleSessions.count
        let counted: Bool = {
            if case .ready = store.phase { return visible > 0 || !store.skipped.isEmpty || (focusRows ?? 0) > 0 }
            return false
        }()
        VStack(alignment: .leading, spacing: 4) {
            if counted || store.configWarning != nil {
                let previous = resume.reopenOffers(in: store)
                if !previous.isEmpty { reopenMenu(previous) }
            }
            if let warning = store.configWarning {
                Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).lineLimit(4)
            }
            HStack(spacing: 6) {
                if counted {
                    Text((focusRows.map { "\($0) active · " } ?? "") + "\(visible) sessions"
                         + (store.skipped.isEmpty ? "" : " · \(store.skipped.count) skipped"))
                        .help(store.skipped.prefix(10).joined(separator: "\n"))
                }
                Spacer(minLength: 0)
                focusToggle
            }
        }
        .font(WorkspaceType.detail).foregroundStyle(.secondary)
        .padding(8)
    }

    /// The menu lists current catalog titles, never stored copies. Merely opening it has no effect.
    private func reopenMenu(_ sessions: [LocalSession]) -> some View {
        HStack(spacing: 6) {
            Menu {
                ForEach(sessions) { session in
                    Button("\(session.projectName) / \(session.displayTitle) · \(session.id)") {
                        resume.reopen(session.ref, in: store)
                    }
                    .help(details(session))
                }
            } label: {
                Label("Reopen previous (\(sessions.count))", systemImage: "clock.arrow.circlepath")
            }
            .menuStyle(.borderlessButton)
            .help("Choose one previous session to resume here. Nothing starts automatically.")
            Button { resume.dismissPrevious() } label: {
                Label("Dismiss previous sessions", systemImage: "xmark.circle.fill")
            }
            .labelStyle(.iconOnly).buttonStyle(.plain)
            .help("Forget this list without deleting any conversations")
        }
        .disabled(!resume.canSwitch)
    }

}

/// A compact, dismissible message above the detail pane, used instead of an alert. It never takes keyboard focus, so a
/// shown terminal keeps receiving typing. Long text is not clipped: it scrolls within a bounded height, so the window
/// stays usable at its minimum size.
struct InlineNotice: View {
    enum Style { case error, warning, info }

    let style: Style
    let title: String?
    let message: String
    /// ⇧⌘D also dismisses it (shown next to ✕). The workspace sets it on at most one notice: the highest-priority
    /// dismissible one shown. A window-level key equivalent, so it works while the terminal keeps keyboard focus.
    let shortcut: Bool
    /// Nil: not dismissible (it clears when its reason does), and never given the shortcut.
    let onDismiss: (() -> Void)?

    init(style: Style, title: String?, message: String, shortcut: Bool = false, onDismiss: (() -> Void)?) {
        self.style = style
        self.title = title
        self.message = message
        self.shortcut = shortcut && onDismiss != nil
        self.onDismiss = onDismiss
    }

    static let dismissShortcut = KeyboardShortcut("d", modifiers: [.command, .shift])
    static let shortcutHint = "⇧⌘D"

    private static let maxHeight: CGFloat = 96

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon).foregroundStyle(color).accessibilityHidden(true)
            ViewThatFits(in: .vertical) {
                text
                ScrollView { text }.frame(height: Self.maxHeight)
            }
            .frame(maxHeight: Self.maxHeight)
            .fixedSize(horizontal: false, vertical: true)
            if let onDismiss {
                // The same action for a click and for ⇧⌘D, so dismissing by keyboard clears exactly what a click does.
                Button(action: onDismiss) {
                    HStack(spacing: 4) {
                        if shortcut {
                            Text(Self.shortcutHint).font(WorkspaceType.detail).foregroundStyle(.secondary)
                        }
                        Image(systemName: "xmark")
                    }
                }
                .buttonStyle(.borderless)
                .focusable(false)
                .keyboardShortcut(shortcut ? Self.dismissShortcut : nil)
                .help(shortcut ? "Dismiss (\(Self.shortcutHint))" : "Dismiss")
                .accessibilityLabel("Dismiss \(title ?? "message")")
                .accessibilityHint(shortcut ? "Shift-Command-D" : "")
            }
        }
        .font(.callout)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.12))
        .accessibilityElement(children: .contain)
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let title { Text(title).fontWeight(.semibold) }
            Text(message).textSelection(.enabled)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var icon: String {
        switch style {
        case .error: return "exclamationmark.triangle.fill"
        case .warning: return "hand.raised.fill"
        case .info: return "info.circle"
        }
    }

    private var color: Color {
        switch style {
        case .error: return .red
        case .warning: return .orange
        case .info: return .accentColor
        }
    }
}

/// Keep the original session snapshot while editing, even if a refresh changes the displayed title. The draft is the
/// owner's, so it outlives this view's rows and lists; it starts as the snapshot's title.
private struct SessionTitleEditor: View {
    let session: LocalSession
    @Binding var draft: String
    let finish: (String?) -> Void
    @FocusState private var focused: Bool

    var body: some View {
        TextField("Session title", text: $draft)
            .textFieldStyle(.roundedBorder)
            .focused($focused)
            .accessibilityLabel("New title for \(session.displayTitle)")
            .onAppear { focused = true }
            .onSubmit { finish(draft == session.displayTitle ? nil : draft) }
            .onExitCommand { finish(nil) }
            .onChange(of: focused) { if !focused { finish(nil) } }
            .onDisappear { finish(nil) }
            .help("Return to save, Escape to cancel")
    }
}
