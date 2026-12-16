import AppKit
import FreehandCore
import SwiftUI

func describe(_ error: Error) -> String {
    error is CancellationError ? "Cancelled." : error.localizedDescription
}

/// Session list and pinned project folders. Discovery and every folder resolution (`realpath`, `stat`) run off the main
/// thread, at Refresh and when pinning, into one `FolderSnapshot`; the sidebar only compares captured values. A newer
/// refresh cancels and supersedes older ones, and folder captures merge by start order, so an older capture never
/// replaces a newer one.
@MainActor
final class SessionStore: ObservableObject {
    enum Phase: Equatable { case loading, ready, failed(String) }

    /// App-specific preferences domain. Only pinned folder paths are stored, keyed by `FREEHAND_HOME`.
    static let defaultsSuite = "FreehandWorkspace.Projects"

    private struct Snapshot: Sendable {
        let found: Result<DiscoveryResult, Error>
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
    let home: FreehandHome?
    private let homeError: String?
    private let pins: ProjectPins?
    private var generation = 0
    /// Orders folder captures (refreshes and pins) by when they started.
    private var stamp: UInt64 = 0
    private var work: Task<Snapshot, Never>?

    /// Replaceable for tests. Always called off the main thread.
    var captureFolders: @Sendable ([String], UInt64) -> FolderSnapshot = { @Sendable paths, stamp in
        FolderSnapshot.capture(paths, stamp: stamp)
    }

    /// Canonical folder for each captured session cwd and pinned path.
    var canonical: [String: String] { folders.canonicalMap }

    /// Pinned paths that were not folders when last captured, whether that was at Refresh or when they were pinned.
    var missingPins: Set<String> { Set(pinned.filter(folders.isMissing)) }

    /// The sidebar's projects for a search.
    func projects(matching query: String) -> [ProjectEntry] {
        ProjectCatalog.entries(sessions: sessions, pinned: pinned, canonical: canonical, missing: missingPins, matching: query)
    }

    /// `storage` defaults to the app's own `UserDefaults` suite; tests pass memory storage.
    init(environment: [String: String] = ProcessInfo.processInfo.environment, userHome: String = NSHomeDirectory(),
         storage: PinStorage? = nil) {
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
        let pinnedNow = pinned
        let task = Task.detached(priority: .userInitiated) { () -> Snapshot in
            let found = Result { try SessionDiscovery.discover(home: home, isCancelled: { Task.isCancelled }) }
            // Pins are captured even when discovery fails, so their availability is still known.
            let cwds = (try? found.get())?.sessions.map(\.cwd) ?? []
            return Snapshot(found: found, folders: captureFolders(cwds + pinnedNow, started))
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
        }
    }

    /// Removes a pin. Nothing on disk changes.
    func unpin(_ path: String) {
        guard let pins else { return }
        pinned = pins.unpin(path)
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
                    Button("Resume Here… (folder reserved)") {}
                        .disabled(true)
                        .help("A new Freehand session is open in this folder. Its ID is not known yet and could be this session, so resuming here waits until it exits.")
                } else {
                    Menu {
                        Button(resume.hasChild ? "Resume in Terminal… (unavailable while Freehand runs here)" : "Resume in Terminal…") {
                            resume.request(session, home: model.home, destination: .terminalApp)
                        }
                        .disabled(resume.hasChild)
                        .help("Open a new Terminal window running freehand --resume in the session's folder")
                    } label: {
                        Text("Resume Here…")
                    } primaryAction: {
                        resume.request(session, home: model.home, destination: .embedded)
                    }
                    .fixedSize()
                    .disabled(resume.isBusy || !resume.canSwitch)
                    .help("Run freehand --resume in a new tab in this window after confirmation. The menu opens Terminal instead.")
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
    @StateObject private var store = SessionStore()
    @ObservedObject private var resume = ResumeController.shared
    @State private var selection: LocalSession.Ref?
    @State private var query = ""

    /// Selection cannot change while a resume is being checked, confirmed or handed off, a stop is being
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
                    Section {
                        ForEach(project.sessions) { session in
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
                    .disabled(store.home == nil || !resume.canSwitch)
                    .help("Pin an existing folder in the sidebar to start new sessions there. Nothing in the folder changes.")
                Button { store.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .keyboardShortcut("r").disabled(store.phase == .loading || resume.isBusy).help("Reload the session list (⌘R)")
            }
        } detail: {
            VStack(spacing: 0) {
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
                } else if let selection, let home = store.home, let session = store.sessions.first(where: { $0.ref == selection }) {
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
        .alert("Start a new Freehand session?",
               isPresented: Binding(get: { resume.newConfirmation != nil }, set: { if !$0 { resume.cancelConfirmation() } }),
               presenting: resume.newConfirmation) { _ in
            Button("Start Here") { resume.confirm() }
            Button("Cancel", role: .cancel) { resume.cancelConfirmation() }
        } message: { pending in
            Text(newSessionText(pending.target, pending.plan))
        }
        .alert(resume.confirmation?.target.destination == .terminalApp ? "Resume in Terminal?" : "Resume here?",
               isPresented: Binding(get: { resume.confirmation != nil }, set: { if !$0 { resume.cancelConfirmation() } }),
               presenting: resume.confirmation) { pending in
            Button(pending.target.destination == .terminalApp ? "Open Terminal" : "Resume Here") { resume.confirm() }
            Button("Cancel", role: .cancel) { resume.cancelConfirmation() }
        } message: { pending in
            Text(confirmationText(pending.target.destination, pending.plan))
        }
        // Pinned to one session ID: it stops that child only, whichever tab is shown, and closes if it ends.
        .alert("Stop Freehand?", isPresented: Binding(get: { resume.stopConfirmation != nil }, set: { if !$0 { resume.cancelStop() } }),
               presenting: resume.stopConfirmation) { id in
            Button("Stop", role: .destructive) { resume.confirmStop(id) }
            Button("Cancel", role: .cancel) { resume.cancelStop() }
        } message: { id in
            Text("Stopping sends SIGTERM to Freehand in \(resume.entry(id)?.summary ?? "session \(id)") only and can interrupt a turn in progress. To exit cleanly, cancel and press Ctrl+D in its terminal.")
        }
        .alert("Can't start Freehand", isPresented: Binding(get: { resume.error != nil }, set: { if !$0 { resume.error = nil } }),
               presenting: resume.error) { _ in
            Button("OK") {}
        } message: { Text($0) }
    }

    private func confirmationText(_ destination: ResumeController.Destination, _ plan: ResumePlan) -> String {
        let place = destination == .terminalApp
            ? "Opens a new Terminal window in\n\(plan.cwd)\nand runs\n\(plan.executable) --resume \(plan.sessionID)"
            : "Runs Freehand in this window, in\n\(plan.cwd)\nas\n\(ResumePlan.embeddedLauncher) \(plan.embeddedArguments.joined(separator: " "))"
        return """
        Session \(plan.sessionID)
        \(place)
        with FREEHAND_HOME=\(plan.freehandHome)

        No prompt is sent. The busy check only sees a turn in progress; a Freehand window that is open but idle on this session is not detected.
        """
    }

    private func newSessionText(_ target: ResumeController.NewTarget, _ plan: NewSessionPlan) -> String {
        """
        New session in \(target.name)
        Runs Freehand in this window, in
        \(plan.cwd)
        as
        \(NewSessionPlan.embeddedLauncher) \(plan.embeddedArguments.joined(separator: " "))
        with FREEHAND_HOME=\(plan.freehandHome)

        No session is resumed and nothing is typed. If Freehand asks whether to trust this folder or to log in, answer it in the terminal. Freehand assigns the session ID; the app does not guess it. Until this Freehand exits, the app does not resume or start another session in this folder. When it exits, the list refreshes.
        """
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
    /// new sessions by the reservation rule.
    private func liveTabs(in project: ProjectEntry) -> [EmbeddedTerminal] {
        let info = store.info(project.folder)
        return resume.terminals.filter { entry in
            entry.isAlive && (entry.isNew ? entry.isNewSession(in: info) : store.folder(entry.cwd) == project.folder)
        }
    }

    /// The live new session that reserves this project's folder: exactly what `requestNew` would show instead of
    /// starting another, as both use `ResumeController.reservation(matching:)`.
    private func reservation(_ project: ProjectEntry) -> EmbeddedTerminal? {
        resume.reservation(matching: store.info(project.folder))
    }

    private func requestNew(_ project: ProjectEntry) {
        guard let home = store.home else { return }
        resume.requestNew(folder: project.folder, name: project.name, home: home)
    }

    private func canStartNew(_ project: ProjectEntry) -> Bool {
        store.home != nil && !project.missing && !resume.isBusy && resume.canSwitch
    }

    /// Lets the user pick an existing folder and pins it. The panel cannot create folders; nothing is written there.
    private func addProjectFolder() {
        guard resume.canSwitch else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = "Add Project"
        panel.message = "Choose a project folder to pin in the sidebar. Nothing in it is changed."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        store.pin(url.path)
    }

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
            Button { requestNew(project) } label: {
                Image(systemName: reserved ? "terminal.fill" : "plus.bubble")
            }
            .buttonStyle(.borderless)
            .disabled(!canStartNew(project))
            .help(reserved ? "Show the new session that is open in this folder"
                           : "New Session… — start a fresh Freehand in this folder after confirmation")
            .accessibilityLabel(reserved ? "Show new session in \(project.name)" : "New session in \(project.name)")
            pinButton(project)
        }
        .help(TextSafety.singleLine(project.folder))
        .contextMenu {
            Button(reserved ? "Show New Session" : "New Session…") { requestNew(project) }.disabled(!canStartNew(project))
            if let path = project.pinnedPath {
                Button("Unpin Project") { store.unpin(path) }
            } else {
                Button("Pin Project") { store.pin(project.folder) }
            }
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
                Button("New Session…") { requestNew(project) }.controlSize(.small).disabled(!canStartNew(project))
                    .help("Start a fresh Freehand in this folder after confirmation")
            }.padding(.vertical, 2)
        }
    }

    @ViewBuilder private func sidebarOverlay(isEmpty: Bool) -> some View {
        switch store.phase {
        case .loading:
            if store.sessions.isEmpty && store.pinned.isEmpty { ProgressView("Reading sessions…") }
        case .failed(let message):
            ContentUnavailableView {
                Label("Can't list sessions", systemImage: "exclamationmark.triangle")
            } description: { Text(message) } actions: { Button("Retry") { store.refresh() } }
        case .ready:
            if store.sessions.isEmpty && store.pinned.isEmpty {
                ContentUnavailableView {
                    Label("No Freehand sessions", systemImage: "tray")
                } description: {
                    Text((store.folderMissing ? "No sessions folder in \(store.home?.path ?? "FREEHAND_HOME"). " : "")
                         + "Add a project folder to start a new session there, or start one with freehand and refresh.")
                } actions: {
                    Button("Add Project Folder…") { addProjectFolder() }.disabled(store.home == nil || !resume.canSwitch)
                }
            } else if isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
    }

    @ViewBuilder private var footer: some View {
        let counted: Bool = {
            if case .ready = store.phase { return !store.sessions.isEmpty || !store.skipped.isEmpty }
            return false
        }()
        if counted || !resume.terminals.isEmpty {
            HStack {
                if counted {
                    Text("\(store.sessions.count) sessions" + (store.skipped.isEmpty ? "" : " · \(store.skipped.count) skipped"))
                        .help(store.skipped.prefix(10).joined(separator: "\n"))
                }
                Spacer(minLength: 0)
                if !resume.terminals.isEmpty { terminalsMenu }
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
