import FreehandCore
import SwiftUI

/// One entry of the toolbar Activity menu: a Freehand conversation that is running or stopping, or a project shell that
/// is still running. Finished processes are never listed. Labels hold project names, titles and short IDs, never paths.
struct ActivityItem: Identifiable, Equatable {
    enum Target: Hashable {
        /// A Freehand tab, by tab ID.
        case conversation(String)
        /// A project shell, by `ProjectShell.id`.
        case shell(UInt64)
    }

    enum Category: Int, CaseIterable {
        case questions, attention, unread, working, idle, stopping, shells

        var title: String {
            switch self {
            case .questions: return "Questions"
            case .attention: return "Needs Attention"
            case .unread: return "Unread"
            case .working: return "Working"
            case .idle: return "Idle"
            case .stopping: return "Stopping"
            case .shells: return "Project terminals"
            }
        }
    }

    let target: Target
    let category: Category
    let project: String
    let title: String
    /// Tells identical project and title apart: a short session ID, else an ordinal.
    let distinction: String?
    /// The Freehand status, or for a shell `.live` (running) or `.stopping`.
    let status: TerminalStatus
    let newOutput: Bool
    /// Shown in the detail column now.
    let shown: Bool
    /// A shell whose Freehand has exited.
    let alone: Bool

    // A saved conversation can be resumed under the same tab ID while a menu is open.
    // Shell targets already contain a unique run ID.
    let runSerial: UInt64?
    struct ID: Hashable {
        let target: Target
        let runSerial: UInt64?
    }
    var id: ID { ID(target: target, runSerial: runSerial) }

    @MainActor func perform(in controller: ResumeController, choose: (Target) -> Void) {
        if case .conversation(let id) = target {
            guard let current = controller.entry(id), current.serial == runSerial else { return }
        }
        choose(target)
    }

    /// A stopping shell stays listed (it still holds a PTY) but cannot be chosen: it refuses keyboard input.
    var selectable: Bool {
        if case .shell = target { return status != .stopping }
        return true
    }

    var label: String {
        var text = "\(TextSafety.singleLine(project)) / \(TextSafety.singleLine(title))"
        if let distinction { text += " (\(distinction))" }
        switch target {
        case .conversation:
            text += " — \(status.label)"
            if category == .unread && status != .unread { text += " · unread" }
            if newOutput { text += " · new output" }
        case .shell:
            text += alone ? " — Freehand exited" : ""
            if status == .stopping { text += " — STOPPING…" }
        }
        if shown { text += " · shown" }
        return text
    }
}

/// Only visible, unmatched saved sessions are offered. Carry the exact run and catalog reference
/// through menu tracking and confirmation rather than resolving stale choices by session ID alone.
struct ScheduledActivity: Identifiable, Equatable {
    struct ID: Hashable {
        let ref: LocalSession.Ref
        let run: ScheduledRun
    }
    let id: ID
    let project: String
    let title: String
    var date: Date { id.run.finished ?? id.run.started }
    var category: ActivityItem.Category {
        switch id.run.outcome {
        case .running: return .working
        case .completed: return .unread
        case .failed, .interrupted: return .attention
        }
    }

    static func items(visible: [LocalSession], runs: [String: ScheduledRun], reads: ScheduledReads,
                      hasTab: (LocalSession) -> Bool) -> [Self] {
        visible.compactMap { session in
            guard let run = runs[session.id], run.outcome == .running || reads.isUnread(run, sessionID: session.id),
                  !hasTab(session) else { return nil }
            // projectName can fall back to the whole cwd when its last component is blank.
            let name = TextSafety.singleLine((session.projectName as NSString).lastPathComponent)
            let project = name.isEmpty || name == "/" ? "Project" : name
            return Self(id: ID(ref: session.ref, run: run), project: project, title: session.displayTitle)
        }.sorted { $0.date == $1.date ? $0.id.ref.id < $1.id.ref.id : $0.date < $1.date }
    }

    static func results(_ requested: Set<ID>, current: [Self]) -> [String: ScheduledRun] {
        var results: [String: ScheduledRun] = [:]
        for item in current where item.id.run.outcome != .running && requested.contains(item.id) {
            results[item.id.ref.id] = item.id.run
        }
        return results
    }
}

/// A saved result is not a terminal. Keep its identity, status and actions separate even in a shared section.
enum ActivityRow: Identifiable {
    case terminal(ActivityItem)
    case scheduled(ScheduledActivity, distinction: String?)
    enum ID: Hashable {
        case terminal(ActivityItem.ID)
        case scheduled(ScheduledActivity.ID)
    }
    var id: ID {
        switch self {
        case .terminal(let item): return .terminal(item.id)
        case .scheduled(let item, _): return .scheduled(item.id)
        }
    }
    var category: ActivityItem.Category {
        switch self {
        case .terminal(let item): return item.category
        case .scheduled(let item, _): return item.category
        }
    }
}

/// Counts for the toolbar label. Shells are counted on their own, never as live conversations.
struct ActivitySummary: Equatable {
    let conversations: TerminalSummary
    let shells: Int

    var scheduledRunning = 0
    var scheduledUnread = 0
    var attention = 0
    var running: Int { conversations.running + scheduledRunning }
    var unread: Int { conversations.unread + scheduledUnread }
    var isEmpty: Bool { conversations.open == 0 && shells == 0 && running == 0 && unread == 0 && attention == 0 }

    /// "3 live · 1 running · 1 unread · 1 shell".
    var label: String {
        var parts = [conversations.label(extraRunning: scheduledRunning, extraUnread: scheduledUnread)].filter { !$0.isEmpty }
        if attention > 0 { parts.append("\(attention) to review") }
        if shells > 0 { parts.append(shells == 1 ? "1 shell" : "\(shells) shells") }
        return parts.joined(separator: " · ")
    }
}

enum Activity {
    /// Questions first, then unread conversations oldest first (`unreadOrder`), then working, idle and stopping ones in opening
    /// order, then running and stopping shells (beside Freehand or on their own) in opening order.
    /// `shown`: the entry's pane is actually displayed now (not merely its conversation selected).
    static func items(terminals: [EmbeddedTerminal], unreadOrder: [String], shells: [ProjectShell],
                      shown: (ActivityItem.Target) -> Bool) -> [ActivityItem] {
        func category(_ entry: EmbeddedTerminal) -> ActivityItem.Category {
            // A question may outlast a turn. Keep the finished result in unread order for ⇧⌘U.
            if entry.hasUnreadTurn { return .unread }
            switch entry.status {
            case .waiting, .question: return .questions
            case .unread: return .unread
            case .running: return .working
            case .stopping: return .stopping
            case .live, .ended: return .idle
            }
        }
        let rank = Dictionary(unreadOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let ordered = terminals.enumerated().sorted { lhs, rhs in
            let (a, b) = (category(lhs.element), category(rhs.element))
            if a != b { return a.rawValue < b.rawValue }
            if a == .questions, lhs.element.status != rhs.element.status { return lhs.element.status == .waiting }
            if a == .unread, let x = rank[lhs.element.id], let y = rank[rhs.element.id], x != y { return x < y }
            return lhs.offset < rhs.offset
        }.map(\.element)
        let distinctions = distinctions(terminals.map { (key: "\($0.projectName)\u{0}\($0.title)", id: $0.shownSessionID) })
        let conversations = ordered.map { entry -> ActivityItem in
            ActivityItem(target: .conversation(entry.id), category: category(entry), project: entry.projectName,
                         title: entry.title, distinction: distinctions[terminals.firstIndex { $0.id == entry.id }!],
                         status: entry.status, newOutput: entry.showsNewOutput,
                         shown: shown(.conversation(entry.id)), alone: false, runSerial: entry.serial)
        }
        let live = shells.filter(\.live).sorted { $0.id < $1.id }
        var shellSeen: [String: Int] = [:]
        let lone = live.map { shell -> ActivityItem in
            let key = "\(shell.projectName)\u{0}\(shell.title)"
            shellSeen[key, default: 0] += 1
            let duplicated = live.filter { $0.projectName == shell.projectName && $0.title == shell.title }.count > 1
            return ActivityItem(target: .shell(shell.id), category: .shells, project: shell.projectName,
                                title: "Terminal · \(shell.title)", distinction: duplicated ? "#\(shellSeen[key]!)" : nil,
                                status: shell.state == .stopping ? .stopping : .live, newOutput: false,
                                shown: shown(.shell(shell.id)), alone: shell.owner == nil, runSerial: nil)
        }
        return conversations + lone
    }

    /// Tells entries with the same key (project and title) apart, in opening order so the result stays put. Entries with a
    /// session ID get its last six characters, extended to time and suffix (`HHMMSS-xxxxxx`), then the full ID while
    /// another entry of the group shares them; the same ID twice also gets its place (`#n`). Entries without an ID get an
    /// ordinal among those. Nil for a key nothing else has.
    static func distinctions(_ entries: [(key: String, id: String?)]) -> [String?] {
        var ordinal: [String: Int] = [:]
        var repeated: [String: Int] = [:]
        return entries.map { entry in
            let group = entries.filter { $0.key == entry.key }
            guard group.count > 1 else { return nil }
            guard let id = entry.id else {
                ordinal[entry.key, default: 0] += 1
                return "#\(ordinal[entry.key]!)"
            }
            let ids = group.compactMap(\.id)
            let short = [6, 13].lazy.map { String(id.suffix($0)) }
                .first { part in ids.filter { $0.hasSuffix(part) }.count == 1 }
            if let short { return short }
            guard ids.filter({ $0 == id }).count > 1 else { return id }
            repeated["\(entry.key)\u{0}\(id)", default: 0] += 1
            return "\(id) #\(repeated["\(entry.key)\u{0}\(id)"]!)"
        }
    }

    static func summary(terminals: [EmbeddedTerminal], shells: [ProjectShell]) -> ActivitySummary {
        ActivitySummary(conversations: TerminalSummary(terminals), shells: shells.filter(\.live).count)
    }
}

extension ResumeController {
    var activityItems: [ActivityItem] {
        Activity.items(terminals: terminals, unreadOrder: unreadIDs, shells: Array(shells.values)) { target in
            switch target {
            case .conversation(let id): return entry(id).map(showsFreehand) ?? false
            case .shell(let id): return shells[id].map(showsShell) ?? false
            }
        }
    }

    var activitySummary: ActivitySummary {
        var summary = Activity.summary(terminals: terminals, shells: Array(shells.values))
        for item in scheduledActivity {
            switch item.id.run.outcome {
            case .running: summary.scheduledRunning += 1
            case .completed: summary.scheduledUnread += 1
            case .failed, .interrupted: summary.attention += 1
            }
        }
        return summary
    }

    /// Stable sort retains the live queue's tie order and the existing order outside Unread.
    var activityRows: [ActivityRow] {
        let live = activityItems.map(ActivityRow.terminal)
        guard !scheduledActivity.isEmpty else { return live }
        let keys = scheduledActivity.map { "\($0.project)\u{0}\($0.title)" }
        var counts = [String: Int]()
        for key in keys { counts[key, default: 0] += 1 }
        let saved = zip(scheduledActivity, keys).map { item, key in
            ActivityRow.scheduled(item, distinction: counts[key] == 1 ? nil : item.id.ref.id)
        }
        func date(_ row: ActivityRow) -> Date {
            switch row {
            case .scheduled(let item, _): return item.date
            case .terminal(let item):
                if case .conversation(let id) = item.target { return unreadOrder.since[id] ?? .distantPast }
                return .distantPast
            }
        }
        return (live + saved).sorted { a, b in
            if a.category != b.category { return a.category.rawValue < b.category.rawValue }
            return a.category == .unread && date(a) < date(b)
        }
    }

    var firstUnreadActivity: ActivityRow? {
        activityRows.first { $0.category == .unread }
    }
}

/// Menu entries shared by the toolbar control and the Workspace menu. Opening a menu changes nothing; only choosing an
/// entry shows it (never launching anything). Bulk review requires a separate confirmation.
struct ActivityMenuContent: View {
    @ObservedObject var controller: ResumeController
    let choose: (ActivityItem.Target) -> Void
    /// Offer Jump to Oldest Unread first (the Workspace menu has its own item with the shortcut).
    var jump = true

    var body: some View {
        let items = controller.activityRows
        let results = Set(controller.scheduledActivity.filter { $0.category != .working }.map(\.id))
        if jump, items.contains(where: { $0.category == .unread }) {
            Button("Jump to Oldest Unread (⇧⌘U)") { controller.jumpToUnread.send() }
        }
        if !results.isEmpty {
            Button("Mark All Scheduled Results as Reviewed…") { controller.reviewScheduled.send(results) }
        }
        if !results.isEmpty || (jump && controller.activitySummary.unread > 0) { Divider() }
        ForEach(ActivityItem.Category.allCases, id: \.self) { category in
            let members = items.filter { $0.category == category }
            if !members.isEmpty {
                Section(category.title) {
                    ForEach(members) { row in
                        switch row {
                        case .terminal(let item):
                            Button(item.label) { item.perform(in: controller, choose: choose) }
                                .disabled(!item.selectable)
                                .accessibilityLabel(item.label)
                        case .scheduled(let item, let distinction):
                            let suffix = distinction.map { " (\($0))" } ?? ""
                            let label = "\(item.project) / \(item.title)\(suffix) — Scheduled · \(item.id.run.outcome.title)"
                            Button { controller.openScheduled.send(item.id) } label: {
                                Label(label, systemImage: "calendar")
                            }
                        }
                    }
                }
            }
        }
    }
}

/// The toolbar Activity control: hidden while empty. It fits its label to the space (full counts, glyph counts,
/// icon) so it stays usable beside the sidebar buttons and with the sidebar collapsed.
struct ActivityControl: View {
    @ObservedObject var controller: ResumeController
    let choose: (ActivityItem.Target) -> Void

    var body: some View {
        let summary = controller.activitySummary
        if !summary.isEmpty {
            Menu {
                ActivityMenuContent(controller: controller, choose: choose)
            } label: {
                ViewThatFits(in: .horizontal) {
                    Label(summary.label, systemImage: "waveform.path.ecg")
                        .labelStyle(.titleAndIcon).font(WorkspaceType.count).fixedSize()
                    compact(summary).fixedSize()
                    Image(systemName: "waveform.path.ecg")
                }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: false, vertical: true)
            .disabled(!controller.canSwitch)
            .help("Activity: \(summary.label). Choose an entry to show it. Opening this menu marks nothing read.")
            .accessibilityLabel("Activity: \(summary.label)")
        }
    }

    private func compact(_ summary: ActivitySummary) -> some View {
        HStack(spacing: 4) {
            if summary.conversations.waiting > 0 {
                TerminalStatusGlyph(status: .waiting)
                Text("\(summary.conversations.waiting)")
            }
            if summary.conversations.questions > 0 {
                TerminalStatusGlyph(status: .question)
                Text("\(summary.conversations.questions)")
            }
            if summary.attention > 0 {
                Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                Text("\(summary.attention)")
            }
            if summary.unread > 0 {
                TerminalStatusGlyph(status: .unread)
                Text("\(summary.unread)")
            }
            if summary.running > 0 {
                TerminalStatusGlyph(status: .running)
                Text("\(summary.running)")
            }
            if summary.conversations.open > 0 {
                TerminalStatusGlyph(status: summary.conversations.top == .stopping ? .stopping : .live)
                Text("\(summary.conversations.open)")
            }
            if summary.shells > 0 {
                Image(systemName: "terminal").font(.caption)
                Text("\(summary.shells)")
            }
        }
        .font(WorkspaceType.badge)
    }
}
