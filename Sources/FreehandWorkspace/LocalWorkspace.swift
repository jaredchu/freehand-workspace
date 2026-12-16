import AppKit
import FreehandCore
import SwiftUI

func describe(_ error: Error) -> String {
    error is CancellationError ? "Cancelled." : error.localizedDescription
}

/// Hide Project and Add Project Folder saves that Quit and closing the window must not interrupt. Main actor only: a save
/// is registered synchronously, before its first suspension, and every change calls `onChange` at once (the owner's
/// window guard), so neither Quit nor the close button depends on a SwiftUI update. Each `ResumeController` owns one;
/// there is no global instance, and a `SessionStore` created without one (as in tests) registers nothing.
///
/// While a save runs, or its failure has not been acknowledged (dismissing the inline error clears
/// `SessionStore.settingsError`), Quit is refused with `quitRefusal` shown inline, and the window cannot be closed, so a
/// requested change is neither cut short nor its failure lost.
@MainActor
final class SettingsSaveGuard: ObservableObject {
    static let savingRefusal = "Saving the project list… Try quitting again when the save finishes."
    static let failureRefusal = "Couldn’t save the project list. Dismiss that error (✕ or ⇧⌘D), then quit again."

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

    /// Registers a save before it starts. False, and nothing registered, while a quit is pending.
    func begin() -> Bool {
        if isQuitting?() == true { return false }
        saving += 1
        changed()
        return true
    }

    func end(failed: Bool) {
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
    /// A hide or add is being saved to config.json. Other hides and adds wait for it.
    @Published private(set) var settingsBusy = false
    /// Why the last hide or add was not saved. Names files and folders, never config.json's contents. Shown inline until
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

    /// Replaceable for tests. Always called off the main thread.
    var captureFolders: @Sendable ([String], UInt64) -> FolderSnapshot = { @Sendable paths, stamp in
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

    func refresh() {
        guard let home else {
            phase = .failed(homeError ?? "FREEHAND_HOME is invalid.")
            return
        }
        work?.cancel()
        generation += 1
        stamp += 1
        let (current, started, captureFolders) = (generation, stamp, captureFolders)
        phase = .loading
        let (pinnedNow, previousWeb) = (pinned, webProjects)
        let task = Task.detached(priority: .userInitiated) { () -> Snapshot in
            let found = Result { try SessionDiscovery.discover(home: home, isCancelled: { Task.isCancelled }) }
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
            let paths = listed.map(\.cwd) + projects + pinnedNow + web.added + web.hidden
            return Snapshot(found: found, config: config, folders: captureFolders(paths, started))
        }
        work = task
        Task {
            let snapshot = await task.value
            guard current == generation else { return }
            // Keep what pins captured after this refresh started (they may cover paths this one did not).
            var next = snapshot.folders
            next.merge(folders.captured(after: started))
            // A pin that started before this refresh but was published while it ran is not in its snapshot: keep that
            // pin's own capture (and its canonical entry). Newer results still win per path; unpinned entries are dropped.
            next.merge(folders.entries(for: pinned.filter { !snapshot.folders.contains($0) }))
            folders = next
            if let web = snapshot.config.projects {
                webProjects = web
                configWarning = nil
            } else {
                configWarning = Self.configWarningText  // keep the last good lists
            }
            configured = true
            switch snapshot.found {
            case .success(let found):
                sessions = found.sessions
                skipped = found.skipped
                folderMissing = found.sessionsFolderMissing
                phase = .ready
            case .failure(let error):
                sessions = []
                skipped = []
                phase = .failed(describe(error))
            }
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
                    notice = Self.hiddenNotice(name: name ?? FolderPath.displayName(folder),
                                               missing: folders.isMissing(folder))
                }
                refresh()
                saveGuard?.end(failed: false)
            case .failure(let error):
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
    static let pageSize = 30

    let session: LocalSession
    let home: FreehandHome
    @Published private(set) var phase = Phase.indexing
    @Published private(set) var index = JournalIndex.empty
    @Published private(set) var page = 0
    @Published private(set) var messages: [JournalMessage] = []
    @Published private(set) var pageError: String?
    private var generation = 0
    private var pageToken = 0
    private var indexTask: Task<JournalIndex, Error>?
    private var pageTask: Task<[JournalMessage], Error>?

    init(session: LocalSession, home: FreehandHome) {
        self.session = session
        self.home = home
    }

    var range: Range<Int> {
        let upper = max(0, index.entries.count - page * Self.pageSize)
        return max(0, upper - Self.pageSize)..<upper
    }

    func load() {
        cancel()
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
                show(page: 0)
            case .failure(let error):
                phase = .failed(describe(error))
            }
        }
    }

    func show(page newPage: Int) {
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
            case .success(let loaded): messages = loaded
            case .failure(let error):
                messages = []
                pageError = describe(error)
            }
        }
    }

    func cancel() {
        generation += 1
        indexTask?.cancel()
        pageTask?.cancel()
    }
}

struct LocalHistory: View {
    @StateObject private var model: PreviewModel
    @ObservedObject private var resume: ResumeController

    /// A live new session in this session's folder: resuming here is refused until it exits.
    private let reserved: Bool

    init(session: LocalSession, home: FreehandHome, resume: ResumeController, reserved: Bool) {
        _model = StateObject(wrappedValue: PreviewModel(session: session, home: home))
        self.resume = resume
        self.reserved = reserved
    }

    private var session: LocalSession { model.session }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(session.projectName, systemImage: "folder")
                Text("/").foregroundStyle(.tertiary)
                Text(session.displayTitle).fontWeight(.semibold).lineLimit(1)
                Spacer()
                Text("LOCAL · READ-ONLY").font(.caption2.bold()).foregroundStyle(.green)
                if resume.entry(session.id) != nil {
                    // One terminal per session ID: show it instead of starting another.
                    Button("Show Terminal") { resume.select(session.id) }
                        .disabled(!resume.canSwitch)
                        .help("This session already has a terminal tab here")
                } else if reserved {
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
                    .fixedSize()
                    .disabled(resume.isBusy || !resume.canSwitch)
                    .help("Check the session, then run freehand --resume in a new tab in this window. No prompt is sent. The menu opens Terminal instead.")
                }
            }.padding([.horizontal, .top])
            Text("\(session.id)  ·  \(TextSafety.singleLine(session.cwd))")
                .font(.caption.monospaced()).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding([.horizontal, .bottom])
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(model.messages) { message in
                        VStack(alignment: .leading, spacing: 4) {
                            if message.role == .user {
                                Text("#\(message.turn)  ›  \(message.queued ? "(queued) " : "")\(message.text.isEmpty ? "[context hidden]" : message.text)")
                                    .foregroundStyle(.mint)
                            } else {
                                Text(message.text)
                            }
                            if message.truncated {
                                Text("… shortened for preview").foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .defaultScrollAnchor(.bottom)
            .id(model.page)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(white: 0.08))
            .overlay { overlay }
            .environment(\.colorScheme, .dark)
            Divider()
            HStack {
                Button("Older") { model.show(page: model.page + 1) }
                    .disabled(model.range.lowerBound == 0).keyboardShortcut("[")
                Button("Newer") { model.show(page: model.page - 1) }
                    .disabled(model.page == 0).keyboardShortcut("]")
                Spacer()
                Text(status).monospacedDigit()
                Button("Latest") { model.show(page: 0) }.disabled(model.page == 0).keyboardShortcut("l")
            }.padding()
        }
        .task { model.load() }
        .onDisappear { model.cancel() }
    }

    private var status: String {
        guard case .ready = model.phase, !model.index.entries.isEmpty else { return "" }
        let range = model.range
        var text = "\(range.lowerBound + 1)–\(range.upperBound) of \(model.index.entries.count) messages · \(model.index.turnCount) turns"
        if model.index.skippedLines > 0 { text += " · \(model.index.skippedLines) lines skipped" }
        return text
    }

    @ViewBuilder private var overlay: some View {
        switch model.phase {
        case .indexing:
            ProgressView("Reading journal…")
        case .failed(let message):
            ContentUnavailableView {
                Label("Can't preview this session", systemImage: "exclamationmark.triangle")
            } description: { Text(message) } actions: { Button("Retry") { model.load() } }
        case .ready:
            if let error = model.pageError {
                ContentUnavailableView {
                    Label("Can't read this page", systemImage: "exclamationmark.triangle")
                } description: { Text(error) } actions: { Button("Reload") { model.load() } }
            } else if model.index.entries.isEmpty {
                ContentUnavailableView("No messages yet", systemImage: "text.bubble")
            }
        }
    }
}

struct LocalWorkspace: View {
    /// Its saves are registered with the controller's guard, which the quit and window-close guards consult directly.
    @StateObject private var store = SessionStore(saveGuard: ResumeController.shared.settingsSaves)
    @ObservedObject private var resume = ResumeController.shared
    /// Only for showing why a Quit was refused.
    @ObservedObject private var saves = ResumeController.shared.settingsSaves
    @State private var selection: LocalSession.Ref?
    @State private var query = ""

    /// How long an informational notice (not an error) stays before it clears itself.
    private static let noticeLifetime: Duration = .seconds(10)

    /// Selection cannot change while a resume is being checked or handed off, a stop is being
    /// confirmed or a quit is pending. Choosing a session that has a terminal tab shows that tab; any other
    /// session shows its history while every terminal keeps running in its tab.
    private var guardedSelection: Binding<LocalSession.Ref?> {
        Binding(get: { selection }, set: { ref in
            guard resume.canSwitch else { return }
            selection = ref
            resume.select(ref.flatMap { resume.entry($0.id) == nil ? nil : $0.id })
        })
    }

    /// Tabs are switched by tab ID, so a tab whose session was filtered out or vanished after Refresh is still
    /// reachable. A resumed tab also selects its session in the sidebar; a new session has none to select.
    private func selectTab(_ entry: EmbeddedTerminal?) {
        guard resume.select(entry?.id) else { return }
        if case .resume(let target, _)? = entry?.launch { selection = target.session.ref }
    }

    var body: some View {
        NavigationSplitView {
            let projects = store.projects(matching: query)
            List(selection: guardedSelection) {
                ForEach(projects) { project in
                    let fresh = newTabs(in: project)
                    ProjectSection(name: project.name, count: project.sessions.count, query: query) { limit in
                        ForEach(project.sessions.prefix(limit)) { session in
                            sessionRow(session).tag(session.ref)
                        }
                        ForEach(fresh) { entry in
                            newSessionRow(entry)
                        }
                        if project.sessions.isEmpty && fresh.isEmpty {
                            emptyProjectRow(project)
                        }
                    } header: {
                        projectHeader(project)
                    }
                }
            }
            .disabled(!resume.canSwitch)
            .overlay { sidebarOverlay(isEmpty: projects.isEmpty) }
            .safeAreaInset(edge: .bottom) { footer }
            .searchable(text: $query, prompt: "Project or title")
            .navigationSplitViewColumnWidth(min: 210, ideal: 255)
            .toolbar {
                Button { addProjectFolder() } label: { Label("Add Project Folder…", systemImage: "folder.badge.plus") }
                    // Held until config.json has been read, and while another hide or add is being saved.
                    .disabled(!store.canChangeSettings || !resume.canSwitch)
                    .help("Add an existing folder to Freehand's project list (config.json web_projects.added), or show a hidden one again. It is not pinned, and nothing in the folder changes.")
                Button { store.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .keyboardShortcut("r").disabled(store.phase == .loading || resume.isBusy || store.settingsBusy)
                    .help("Reload the session list (⌘R)")
            }
        } detail: {
            VStack(spacing: 0) {
                // In the detail column, so they stay visible with the sidebar collapsed; never alerts.
                notices
                if !resume.terminals.isEmpty {
                    TerminalTabs(controller: resume, onSelect: selectTab)
                    Divider()
                }
                if let entry = resume.selected {
                    // Driven by the controller's tabs, not the sidebar, so a terminal stays until it is closed.
                    TerminalPane(controller: resume, entry: entry) {
                        resume.close(entry.id)
                        store.refresh()  // the journal changed; the history reloads when it reappears
                    }
                } else if let selection, let home = store.home,
                          let session = store.visibleSessions.first(where: { $0.ref == selection }) {
                    // Keyed on the whole value, so Refresh reloads the preview when the journal's mtime changed.
                    LocalHistory(session: session, home: home, resume: resume,
                                 reserved: resume.reservation(matching: store.info(session.cwd)) != nil).id(session)
                } else {
                    ContentUnavailableView("Select a conversation", systemImage: "terminal")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(minWidth: 760, minHeight: 440)
        .background(WindowReader { resume.window = $0 })
        .task { store.refresh() }
        // A new session's ID is only known once Freehand has written it; list it after the child exits.
        .onChange(of: resume.newSessionsEnded) { store.refresh() }
        // Informational notices clear themselves; errors stay until dismissed.
        .task(id: store.notice) {
            guard let shown = store.notice else { return }
            try? await Task.sleep(for: Self.noticeLifetime)
            if !Task.isCancelled, store.notice == shown { store.notice = nil }
        }
        // The only confirmation besides Quit: it can interrupt a turn. Pinned to one session ID: it stops that child
        // only, whichever tab is shown, and closes if it ends.
        .alert("Stop Freehand?", isPresented: Binding(get: { resume.stopConfirmation != nil }, set: { if !$0 { resume.cancelStop() } }),
               presenting: resume.stopConfirmation) { id in
            Button("Stop", role: .destructive) { resume.confirmStop(id) }
            Button("Cancel", role: .cancel) { resume.cancelStop() }
        } message: { id in
            Text("Stopping sends SIGTERM to Freehand in \(resume.entry(id)?.summary ?? "session \(id)") only and can interrupt a turn in progress. To exit cleanly, cancel and press Ctrl+D in its terminal.")
        }
    }

    /// Errors first (each until dismissed), then why a Quit was refused, then a short self-clearing notice. ⇧⌘D dismisses
    /// only the highest-priority dismissible one shown (settings error, then launch error, then notice); the quit refusal
    /// is not dismissible and never takes it.
    @ViewBuilder private var notices: some View {
        if let message = store.settingsError {
            InlineNotice(style: .error, title: "Can't change the project list", message: message, shortcut: true) {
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
        if let refusal = saves.quitRefusal {
            InlineNotice(style: .warning, title: nil, message: refusal, onDismiss: nil)
            Divider()
        }
        if let message = store.notice {
            InlineNotice(style: .info, title: nil, message: message,
                         shortcut: store.settingsError == nil && resume.error == nil) {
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

    private func subtitle(_ session: LocalSession) -> String {
        var parts: [String] = []
        if let date = session.lastActivity { parts.append(date.formatted(.relative(presentation: .named))) }
        if session.interactive == false { parts.append("non-interactive") }
        parts.append(session.id)
        return parts.joined(separator: " · ")
    }

    // MARK: Projects

    /// New-session tabs (live or ended, until closed) launched in this project's folder. Matched by the same launch
    /// path and identity rule as the controller's reservation, against the folder as captured at Refresh, never by
    /// reinterpreting the tab's path through the latest mapping: a launch path that now links to another folder does
    /// not move its tab there. A tab whose folder no project names stays in the tab strip and the footer menu.
    private func newTabs(in project: ProjectEntry) -> [EmbeddedTerminal] {
        let info = store.info(project.folder)
        return resume.terminals.filter { $0.isNewSession(in: info) }
    }

    /// Open tabs counted in a project header: resumed sessions by the folder their session is grouped under,
    /// new sessions by the reservation rule. Sessions hidden by config.json are not counted (their tabs keep running).
    private func liveTabs(in project: ProjectEntry) -> [EmbeddedTerminal] {
        let info = store.info(project.folder)
        return resume.terminals.filter { entry in
            guard entry.isAlive else { return false }
            if entry.isNew { return entry.isNewSession(in: info) }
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
        let unseen = live.contains(where: \.unseenOutput)
        let reserved = reservation(project) != nil
        return HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    if project.isPinned {
                        Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.secondary).accessibilityLabel("pinned")
                    }
                    Text(project.name).lineLimit(1)
                    if let detail = project.disambiguation {
                        Text("· \(detail)").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    if project.missing {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            .help("This pinned folder no longer exists").accessibilityLabel("folder not found")
                    }
                }
                Text(TextSafety.singleLine(project.folder)).font(.caption2).foregroundStyle(.tertiary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if !live.isEmpty {
                HStack(spacing: 3) {
                    if unseen { NewOutputBadge() }
                    Circle().fill(Color.green).frame(width: 6, height: 6)
                    Text("\(live.count)").font(.caption2.bold().monospacedDigit()).foregroundStyle(.green)
                }
                .help("\(live.count) Freehand \(live.count == 1 ? "process is" : "processes are") open in this folder\(unseen ? ", with new output" : ""). Open does not mean working on a turn.")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(live.count) open in this folder\(unseen ? ", new output" : "")")
            }
            Button { startNew(project) } label: {
                Image(systemName: reserved ? "terminal.fill" : "plus.bubble")
            }
            .buttonStyle(.borderless)
            .disabled(!canStartNew(project))
            .help(reserved ? "Show the new session that is open in this folder"
                           : "New Session — check this folder, then start a fresh Freehand in a new tab")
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
            Image(systemName: project.isPinned ? "pin.slash" : "pin")
        }
        .buttonStyle(.borderless)
        .help(project.isPinned ? "Unpin this folder from the sidebar. Nothing on disk changes." : "Pin this folder in the sidebar")
        .accessibilityLabel(project.isPinned ? "Unpin \(project.name)" : "Pin \(project.name)")
    }

    private func sessionRow(_ session: LocalSession) -> some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading) {
                Text(session.displayTitle).lineLimit(1)
                Text(subtitle(session)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if let entry = resume.entry(session.id) { tabStatus(entry) }
        }.padding(.vertical, 3)
    }

    private func newSessionRow(_ entry: EmbeddedTerminal) -> some View {
        Button { selectTab(entry) } label: {
            HStack(spacing: 6) {
                VStack(alignment: .leading) {
                    Label("New session", systemImage: "sparkles").lineLimit(1)
                    Text(entry.isAlive ? "No session ID yet · folder reserved until it exits" : "Ended · its session appears after Refresh")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                tabStatus(entry)
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show this new session's terminal tab")
    }

    /// Status of a row's terminal tab: process state, whether it is the shown tab, and new background output.
    private func tabStatus(_ entry: EmbeddedTerminal) -> some View {
        let shown = resume.selectedID == entry.id
        return HStack(spacing: 4) {
            if entry.unseenOutput { NewOutputBadge() }
            if shown { Image(systemName: "eye").font(.caption2).foregroundStyle(.secondary) }
            Circle().fill(entry.state.color).frame(width: 7, height: 7)
            Text(entry.state.label).font(.caption2.bold()).foregroundStyle(entry.state.color)
        }
        .help("Terminal tab: \(entry.state.spoken)\(shown ? ", shown" : "")\(entry.unseenOutput ? ", new output since last shown" : ""). LIVE means the process is open, not that it is working.")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Terminal \(entry.state.spoken)\(shown ? ", shown" : "")\(entry.unseenOutput ? ", new output" : "")")
    }

    @ViewBuilder private func emptyProjectRow(_ project: ProjectEntry) -> some View {
        if project.missing {
            HStack {
                Label("Folder not found", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if let path = project.pinnedPath { Button("Unpin") { store.unpin(path) }.controlSize(.small) }
            }.padding(.vertical, 2)
        } else {
            HStack {
                Text(query.isEmpty ? "No sessions yet" : "No matching sessions").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("New Session") { startNew(project) }.controlSize(.small).disabled(!canStartNew(project))
                    .help("Check this folder, then start a fresh Freehand in a new tab")
            }.padding(.vertical, 2)
        }
    }

    @ViewBuilder private func sidebarOverlay(isEmpty: Bool) -> some View {
        switch store.phase {
        case .loading:
            if store.projects(matching: "").isEmpty { ProgressView("Reading sessions…") }
        case .failed(let message):
            ContentUnavailableView {
                Label("Can't list sessions", systemImage: "exclamationmark.triangle")
            } description: { Text(message) } actions: { Button("Retry") { store.refresh() } }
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
            } else if isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
    }

    @ViewBuilder private var footer: some View {
        let visible = store.visibleSessions.count
        let counted: Bool = {
            if case .ready = store.phase { return visible > 0 || !store.skipped.isEmpty }
            return false
        }()
        if counted || !resume.terminals.isEmpty || store.configWarning != nil {
            VStack(alignment: .leading, spacing: 4) {
                if let warning = store.configWarning {
                    Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).lineLimit(4)
                }
                HStack {
                    if counted {
                        Text("\(visible) sessions" + (store.skipped.isEmpty ? "" : " · \(store.skipped.count) skipped"))
                            .help(store.skipped.prefix(10).joined(separator: "\n"))
                    }
                    Spacer(minLength: 0)
                    if !resume.terminals.isEmpty { terminalsMenu }
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading).padding(8)
        }
    }

    /// Every terminal tab, whatever the search shows: a way back to an open session.
    private var terminalsMenu: some View {
        let open = resume.terminals.filter(\.isAlive).count
        let unseen = resume.terminals.filter(\.unseenOutput).count
        return Menu {
            ForEach(resume.terminals) { entry in
                Button("\(entry.projectName) / \(entry.title) — \(entry.state.label)"
                       + (entry.unseenOutput ? " · new output" : "") + (resume.selectedID == entry.id ? " · shown" : "")) {
                    selectTab(entry)
                }
            }
            Divider()
            Button("History") { selectTab(nil) }
        } label: {
            Label(unseen > 0 ? "\(open) open · \(unseen) new output" : "\(open) open", systemImage: "terminal")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(!resume.canSwitch)
        .help("Terminal tabs in this window. Open means Freehand's process is running, not that it is working on a turn.")
        .accessibilityLabel("Terminals: \(open) open\(unseen > 0 ? ", \(unseen) with new output" : "")")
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
                            Text(Self.shortcutHint).font(.caption.monospaced()).foregroundStyle(.secondary)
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
