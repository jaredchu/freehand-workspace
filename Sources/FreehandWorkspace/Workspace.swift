import AppKit
import SwiftUI

/// Use the same face and metrics for live terminals and saved conversation text. The size comes from
/// `ConversationTextSize`; IDs and paths use this face at their own fixed size.
enum ConversationTypography {
    static func font(size: CGFloat) -> NSFont {
        NSFont(name: "FiraCode Nerd Font Mono", size: size)
            ?? NSFont(name: "Menlo-Regular", size: size)
            ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }
}

/// Keep navigation in the system face. Only conversation text and paths need fixed-width letters.
enum WorkspaceType {
    static let heading = Font.system(size: 14)
    static let title = heading.weight(.semibold)
    static let toolIcon = heading.weight(.medium)
    static let detail = Font.callout
    static let count = detail.monospacedDigit()
    static let badge = Font.subheadline.weight(.semibold).monospacedDigit()
    static let path = Font(ConversationTypography.font(size: NSFont.preferredFont(forTextStyle: .callout).pointSize))
}

/// Behind the header content so controls and selectable text keep their own mouse events.
private struct TitleBarBackground: NSViewRepresentable {
    final class Surface: NSView {
        // Hand the original press to AppKit only if the pointer actually moves.
        private var dragStart: NSEvent?
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDragged(with event: NSEvent) {
            guard let start = dragStart else { return }
            dragStart = nil
            window?.performDrag(with: start)
        }

        override func mouseUp(with event: NSEvent) { dragStart = nil }

        override func mouseDown(with event: NSEvent) {
            dragStart = event.clickCount == 1 ? event : nil
            guard event.clickCount == 2, let window, !window.styleMask.contains(.fullScreen) else { return }
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "Minimize": window.performMiniaturize(nil)
            case "None": break
            default: window.performZoom(nil)
            }
        }
    }

    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) {}
}

// Center the first row at 22 pt, level with the sidebar toolbar. Keep the metadata
// gap independent of the native height of a button, picker or plain title.
extension View {
    func paneHeaderRow(singleLine: Bool = false) -> some View {
        font(.body)
            .frame(minHeight: 28)
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, singleLine ? 8 : 4)
            .background { TitleBarBackground() }
    }

    func paneHeaderDetail() -> some View {
        foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
    }
}

/// Secondary actions share a hit target and native toolbar hover and press feedback.
struct HeaderToolIcon: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        Label(configuration)
            .labelStyle(.iconOnly)
            .font(WorkspaceType.toolIcon)
            .frame(width: 18, height: 18)
            .contentShape(Rectangle())
    }
}

/// Keep the ID first when space is tight. Hover exposes the same unabridged, selectable information.
struct SessionHeaderInfo: View {
    let info: String
    var hint: String? = nil

    var body: some View {
        Text(verbatim: info)
            .font(WorkspaceType.path)
            .lineLimit(1)
            .truncationMode(.tail)
            .textSelection(.enabled)
            .help(hint.map { "\(info)\n\n\($0)" } ?? info)
            .accessibilityHint(hint ?? "")
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Prefer a full breadcrumb. Drop the project name before truncating the conversation title.
struct ConversationHeading: View {
    let project: String
    let title: String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Label(project, systemImage: "folder").foregroundStyle(.secondary)
                Text("/").foregroundStyle(.tertiary)
                Text(title).font(WorkspaceType.title)
            }.fixedSize(horizontal: true, vertical: false)
            Label(title, systemImage: "folder").font(WorkspaceType.title)
        }
        .font(WorkspaceType.heading)
        .lineLimit(1)
        .help("\(project) / \(title)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(project), \(title)")
    }
}

// The demo can open a deep history without allocating a transcript.
struct Conversation: Identifiable, Hashable {
    let project: String
    let title: String
    let turns: Int
    var id: String { project + "/" + title }

    static let pageSize = 20
    var model: String { "gpt-6-astra" }
    var effort: String { project == "Orchard" ? "medium" : "low" }

    func request(at turn: Int) -> String {
        if self == Self.releaseBuild { return "Summarize release readiness from the sample notes." }
        if turns == 10_000 && turn == 9_980 { return "Explain the preview delay and suggest one fix." }
        return "Run preview check"
    }

    static let releaseBuild = Conversation(project: "Orchard", title: "Check the release build", turns: 1)
    static let examples = [
        Conversation(project: "Harbor", title: "Trace the preview delay", turns: 10_000),
        Conversation(project: "Harbor", title: "Fix the preview delay", turns: 42),
        Conversation(project: "Orchard", title: "Trace the preview delay", turns: 13),
        releaseBuild
    ]

    func reply(at turn: Int) -> String {
        if turns == 10_000 && turn == 9_980 {
            return "The image cache missed. Reuse thumbnails between previews."
        }
        return "\(project) · Preview ready in \(80 + turn % 17) ms. All checks passed."
    }
}

struct History: View {
    let session: Conversation
    let drafts: ScheduleDraftBook
    @State private var route: ScheduleDraftView.Route?
    @State private var page = 0
    private let size = Conversation.pageSize
    private var last: Int { session.turns - page * size }
    private var first: Int { max(1, last - size + 1) }

    var body: some View {
        let current = ScheduleConversation(session, turns: first...last)
        VStack(spacing: 0) {
            HStack {
                ConversationHeading(project: session.project, title: session.title)
                Spacer()
                Text("SAMPLE DATA").font(WorkspaceType.badge).foregroundStyle(.orange)
                Button("Create schedule…", systemImage: "calendar.badge.plus") {
                    route = ScheduleDraftView.Route(editor: nil, conversation: current)
                }.fixedSize().help("Create schedule from sample messages…")
            }.padding()
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if current.excluded > 0 {
                        Text("Mixed sample · \(current.excluded) non-importable events hidden")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(first...last, id: \.self) { turn in
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(current.messages.filter { $0.id.turn == turn }, id: \.id.position) { message in
                                if message.role == .request {
                                    Text(verbatim: "#\(turn)  ›  \(message.text)").foregroundStyle(.mint)
                                } else {
                                    Text(verbatim: message.text)
                                }
                            }
                        }
                    }
                }
                .conversationFont()
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .defaultScrollAnchor(.bottom)
            .id(page)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(white: 0.08))
            .environment(\.colorScheme, .dark)
            Divider()
            HStack {
                Button("Older") { page += 1 }.disabled(first == 1).keyboardShortcut("[")
                Button("Newer") { page -= 1 }.disabled(page == 0).keyboardShortcut("]")
                Spacer()
                Text("\(first)–\(last) of \(session.turns) turns").font(WorkspaceType.count)
                Button("Latest") { page = 0 }.disabled(page == 0).keyboardShortcut("l")
            }.padding()
        }
        .sheet(item: $route) { route in
            ScheduleDraftView(book: drafts, project: session.project, now: ScheduleDraft.demoDate, route: route)
        }
    }
}

/// A nonselectable row keeps project actions out of macOS's hover-only section header.
struct ProjectSection<Header: View, Content: View>: View {
    let name: String
    let count: Int
    let query: String
    /// False in Focus Mode: every row is listed, with no Show more.
    var paged = true
    @ViewBuilder let content: (Int) -> Content
    @ViewBuilder let header: () -> Header
    @State private var isExpanded = true
    @State private var page = 1

    var body: some View {
        HStack(spacing: 6) {
            header()
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button { isExpanded.toggle() } label: {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.forward")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.primary)
                    .frame(width: 22, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isExpanded ? "Collapse \(name)" : "Expand \(name)")
            .help(isExpanded ? "Collapse project" : "Expand project")
        }
        .padding(.horizontal, SidebarTree.bandPadding)
        .padding(.vertical, 2)
        // Neutral tonal band that follows light and dark appearance.
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .padding(.top, 8)
        .selectionDisabled()
        .onChange(of: query) {
            page = 1
            if !query.isEmpty { isExpanded = true }
        }

        if isExpanded {
            let limit = SectionPaging.limit(page: page, paged: paged)
            content(limit)
            if SectionPaging.showsControls(count: count, paged: paged) {
                TreeRow {
                    HStack(spacing: 12) {
                        if count > limit {
                            Button("Show more (\(count - limit))") { page += 1 }
                        }
                        if page > 1 {
                            Button("Show less") { page = 1 }
                        }
                    }
                    .font(.callout)
                    .buttonStyle(.borderless)
                }
                .selectionDisabled()
            }
        }
    }
}

/// Keep the guide and child titles indented beneath the project name.
enum SidebarTree {
    static let bandPadding: CGFloat = 6
    static let guideX: CGFloat = 14
    static let indent: CGFloat = 36
    /// Keep tabs and Activity stable as the trailing toolbar buttons change.
    static let columnMin: CGFloat = 260
    static let columnIdeal: CGFloat = 290
}

/// A vertical guide with a short horizontal branch, like `├─` in a file tree.
struct TreeBranch: Shape {
    let showBranch: Bool

    func path(in rect: CGRect) -> Path {
        let x = rect.minX + SidebarTree.guideX.rounded(.down) + 0.5
        var path = Path()
        path.move(to: CGPoint(x: x, y: rect.minY))
        path.addLine(to: CGPoint(x: x, y: rect.maxY))
        guard showBranch else { return path }
        path.move(to: CGPoint(x: x, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.minX + SidebarTree.indent - 4, y: rect.midY))
        return path
    }
}

/// One child line of a project: indented under the project with the tree guide on its left. Decoration only; the
/// content keeps its own controls, tag and accessibility.
struct TreeRow<Content: View>: View {
    var selected = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .font(.body)
            .padding(.leading, SidebarTree.indent)
            .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
            .background(alignment: .leading) {
                // Slightly taller than the row so consecutive guides read as one line.
                TreeBranch(showBranch: !selected)
                    .stroke(.tertiary, lineWidth: 1)
                    .padding(.vertical, -4)
                    .accessibilityHidden(true)
            }
            .overlay(alignment: .leading) {
                if selected {
                    Image(systemName: "arrow.right")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.blue)
                        .frame(width: SidebarTree.indent - 3, alignment: .trailing)
                        .background(SidebarSelectionStyle())
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

/// Keep the sidebar's native keyboard navigation, but let the arrow mark selection instead of a filled row.
private struct SidebarSelectionStyle: NSViewRepresentable {
    final class Marker: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            var parent = superview
            while let view = parent {
                if let table = view as? NSTableView {
                    table.selectionHighlightStyle = .none
                    return
                }
                parent = view.superview
            }
        }
    }

    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) {}
}

enum WorkspaceTab: String, CaseIterable {
    case projects = "Projects", schedules = "Schedules"
}

extension View {
    /// Keep a History's page, scroll position and Find state while browsing schedules.
    func projectPane(active: Bool) -> some View {
        opacity(active ? 1 : 0)
            .allowsHitTesting(active)
            .disabled(!active)
            .accessibilityHidden(!active)
    }
}

/// Keep the window title for the Window menu, but use the sidebar for navigation and search. The toolbar row (above the
/// sidebar, or above the detail with the sidebar collapsed) holds `status` after the window buttons and `actions` last.
struct WorkspaceSplit<Sidebar: View, Actions: View, Status: View, Detail: View>: View {
    @Binding var tab: WorkspaceTab
    @Binding var query: String
    let canSwitch: Bool
    @ViewBuilder let sidebar: () -> Sidebar
    @ViewBuilder let actions: () -> Actions
    @ViewBuilder let status: () -> Status
    @ViewBuilder let detail: () -> Detail
    let localToolbar: Bool

    init(tab: Binding<WorkspaceTab>, query: Binding<String>, canSwitch: Bool = true,
         localToolbar: Bool = false, @ViewBuilder sidebar: @escaping () -> Sidebar,
         @ViewBuilder actions: @escaping () -> Actions,
         @ViewBuilder status: @escaping () -> Status, @ViewBuilder detail: @escaping () -> Detail) {
        _tab = tab
        _query = query
        self.canSwitch = canSwitch
        self.localToolbar = localToolbar
        self.sidebar = sidebar
        self.actions = actions
        self.status = status
        self.detail = detail
    }
    @State private var columns: NavigationSplitViewVisibility = .all
    @State private var searches: Set<WorkspaceTab> = []
    @FocusState private var focusedSearch: WorkspaceTab?

    private func closeSearch() {
        query = ""
        focusedSearch = nil
        searches.remove(tab)
    }

    private struct ToolIcon: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            Label(configuration).labelStyle(.iconOnly)
                .font(WorkspaceType.toolIcon)
                .frame(width: 26, height: 28)
                .contentShape(Rectangle())
        }
    }

    private var controls: some View {
        HStack(spacing: 4) {
            // Reserve the compact Activity slot even when no terminal is running.
            HStack(spacing: 0) {
                status()
                Spacer(minLength: 0)
            }
            .frame(minWidth: localToolbar ? 36 : 0, alignment: .leading)
            .layoutPriority(-1)
            Button {
                columns = columns == .detailOnly ? .all : .detailOnly
            } label: { Label("Toggle Sidebar", systemImage: "sidebar.left") }
                .keyboardShortcut("s", modifiers: [.command, .control])
                .help("Toggle Sidebar (⌃⌘S)")
            Button {
                columns = .all
                searches.insert(tab)
                focusedSearch = tab
            } label: { Label("Search", systemImage: "magnifyingglass") }
                .keyboardShortcut("f")
                .help(tab == .projects ? "Search projects and sessions (⌘F)" : "Search schedules (⌘F)")
            actions()
        }
        .labelStyle(ToolIcon())
        .buttonStyle(.borderless)
        .controlSize(.large)
        .padding(.leading, 86) // Leave room for the native window buttons.
        .padding(.trailing, 10)
        .frame(height: 44)
        .background { TitleBarBackground() }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            VStack(spacing: 0) {
                if columns != .detailOnly { controls }
                Picker("Sidebar", selection: $tab) {
                    ForEach(WorkspaceTab.allCases, id: \.self) { Text($0.rawValue) }
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.large)
                .disabled(!canSwitch)
                .padding(.horizontal, 12).padding(.bottom, 10)
                if searches.contains(tab) {
                    HStack {
                        TextField(tab == .projects ? "Project or title" : "Search schedules", text: $query)
                            .textFieldStyle(.roundedBorder)
                            .focused($focusedSearch, equals: tab)
                            .onExitCommand(perform: closeSearch)
                        Button(action: closeSearch) { Label("Close Search", systemImage: "xmark.circle.fill") }
                            .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                            .help("Close Search (Esc)")
                    }
                    .padding(.horizontal, 12).padding(.bottom, 4)
                    .id(tab)
                }
                // Switch tables only when entering or leaving filtered results, not on every keystroke.
                sidebar().id(query.isEmpty)
            }
            .ignoresSafeArea(.container, edges: .top)
            .frame(minWidth: SidebarTree.columnMin)
            .navigationSplitViewColumnWidth(min: SidebarTree.columnMin,
                                           ideal: SidebarTree.columnIdeal)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            VStack(spacing: 0) {
                if columns == .detailOnly { controls }
                detail()
            }
            .ignoresSafeArea(.container, edges: .top)
        }
        .onChange(of: tab) { focusedSearch = nil }
        .toolbar(.hidden, for: .windowToolbar)
        .ignoresSafeArea(.container, edges: .top)
    }
}

struct Workspace: View {
    @State private var drafts = ScheduleDraftBook()
    @State private var tab = WorkspaceTab.projects
    @State private var selected = Conversation.examples.first
    @State private var query = ""
    @State private var scheduleQuery = ""
    @State private var demo: ScheduleDemo = {
        var sample = ScheduleDemo(project: nil)
        sample.overview()
        return sample
    }()

    var body: some View {
        WorkspaceSplit(tab: $tab, query: tab == .projects ? $query : $scheduleQuery) {
            if tab == .projects {
                VStack(spacing: 0) {
                    if demo.background && demo.playing {
                        let summary = ScheduleOverview(demo: demo)
                        WatchStrip(title: "Sample playback", counts: "\(summary.running.count) running · \(summary.attention.count) attention") {
                            demo.playing = false
                        }
                    }
                    projects
                }
            } else {
                ScheduleDemoSidebar(demo: $demo, query: scheduleQuery)
            }
        } actions: {
            EmptyView()
        } status: {
            EmptyView()
        } detail: {
            ZStack {
                if let selected {
                    History(session: selected, drafts: drafts).id(selected.id)
                        .projectPane(active: tab == .projects)
                } else if tab == .projects {
                    ContentUnavailableView("Select a conversation", systemImage: "terminal")
                }
                if tab == .schedules {
                    ScheduleDemoView(demo: $demo, query: $scheduleQuery, drafts: drafts)
                }
            }
        }
        .onChange(of: scheduleQuery) { syncSearch() }
        .onChange(of: demo.project) { syncSearch() }
        .onChange(of: demo.filter) { syncSearch() }
        .onChange(of: tab) { if tab == .projects { demo.leaveSchedules() } }
        .task(id: demo.playing) {
            while demo.playing {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard !Task.isCancelled, demo.playing else { return }
                demo.advance()
            }
        }
        .frame(minWidth: 760, minHeight: 440)
    }

    private func syncSearch() {
        if scheduleQuery.isEmpty && demo.filter == .all && demo.selection == nil { return }
        let matches = demo.rows(matching: scheduleQuery)
        if !matches.contains(where: { $0.id == demo.selection }) { demo.selection = matches.first?.id }
    }

    private var projects: some View {
        List(selection: $selected) {
            ForEach(["Harbor", "Orchard"], id: \.self) { project in
                let matches = Conversation.examples.filter {
                    $0.project == project && (query.isEmpty || $0.id.localizedCaseInsensitiveContains(query))
                }
                if !matches.isEmpty {
                    ProjectSection(name: project, count: matches.count, query: query) { limit in
                        ForEach(matches.prefix(limit)) { session in
                            TreeRow(selected: selected == session) {
                                HStack(spacing: 6) {
                                    Text(session.title).lineLimit(1)
                                    Spacer(minLength: 4)
                                    Text(Self.shortTurns(session.turns))
                                        .font(WorkspaceType.count).foregroundStyle(.secondary).fixedSize()
                                }
                            }
                            .help("\(session.title)\n\(session.turns) turns · sample data")
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(session.title), \(session.turns) turns")
                            .tag(session)
                        }
                    } header: {
                        Text(project).lineLimit(1)
                            .accessibilityLabel("Project \(project)")
                    }
                }
            }
        }
    }

    /// "42 turns", "10k turns": short enough for one sidebar line; the exact count is in the tooltip.
    static func shortTurns(_ turns: Int) -> String {
        turns >= 1_000 ? "\(turns / 1_000)k turns" : "\(turns) \(turns == 1 ? "turn" : "turns")"
    }
}

@main
enum WorkspaceEntry {
    @MainActor static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.first == "schedules" {
            NativeScheduleCLI.run(Array(args.dropFirst()))
        } else {
            FreehandWorkspace.main()
        }
    }
}

struct FreehandWorkspace: App {
    // `--demo` shows the generated sample sessions; otherwise local Freehand sessions are read.
    private let demo = CommandLine.arguments.dropFirst().contains("--demo")
    // Holds ⌘Q (and closing the last window) while an embedded Freehand is running.
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window(demo ? "Freehand Workspace — Sample Data" : "Freehand Workspace", id: "workspace") {
            Group {
                if demo { Workspace() } else { LocalWorkspace() }
            }.onAppear {
                NSApp.setActivationPolicy(.regular)
                NSApp.activate(ignoringOtherApps: true)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1020, height: 680)
        .commands {
            TextSizeCommands(size: .shared)
            if !demo { UnreadCommands(controller: ResumeController.shared, alerts: ResumeController.shared.alerts) }
        }
    }
}
