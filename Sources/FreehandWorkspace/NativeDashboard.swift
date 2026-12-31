import FreehandCore
import SwiftUI

enum ScheduleSource { case native, registered }

/// Do not retain the decrypted store, project paths, command lines or prompts in navigation state.
struct NativeDashboardRow: Identifiable, Equatable, Sendable {
    let id: UUID
    let revision: Int
    let name, project, kind, cadence: String
    let model: String?
    let access, timeout, zone: String
    private let weekdays: Set<String>
    private let time: String

    init(_ item: NativeDraft) {
        id = item.id
        revision = item.revision
        let plan = item.plan
        name = plan.name
        project = String(plan.project.split(separator: "/").last ?? "")
        kind = plan.kind.rawValue
        cadence = plan.cadence
        model = plan.kind == .agent ? "\(plan.model) · \(plan.effort)" : nil
        access = plan.access.rawValue
        timeout = plan.timeout
        zone = plan.zone
        weekdays = plan.weekdays
        time = plan.time
    }

    func preview(after date: Date) -> [Date] {
        NativeSchedule(weekdays: weekdays, at: time, zone: zone)?.nextThree(after: date) ?? []
    }

    func matches(_ text: String) -> Bool {
        text.isEmpty || [name, project, kind, cadence, id.uuidString].contains { $0.localizedCaseInsensitiveContains(text) }
    }
}

@MainActor @Observable final class NativeDashboard {
    enum State: Equatable { case idle, loading, ready(Date), locked, keyUnavailable, unavailable }
    typealias Read = @Sendable (String, String?) async throws -> [NativeDashboardRow]
    private let read: Read
    private var token = UUID()
    private var task: Task<Void, Never>?
    private(set) var state = State.idle
    private(set) var rows: [NativeDashboardRow] = []
    private(set) var selected: UUID?
    var query = "" {
        didSet { if selectedRow?.matches(query) != true { selected = nil } }
    }
    var visible: [NativeDashboardRow] { rows.filter { $0.matches(query) } }
    var selectedRow: NativeDashboardRow? { rows.first { $0.id == selected } }

    init(read: @escaping Read = { home, password in
        try await Task.detached(priority: .userInitiated) {
            try NativeDraftStore.dashboard(home: home, password: password)
        }.value
    }) { self.read = read }

    func select(_ id: UUID?) {
        if let id, !visible.contains(where: { $0.id == id }) { return }
        selected = id
    }

    func close() {
        token = UUID()
        task?.cancel()
        task = nil
        state = .idle
        rows = []
        selected = nil
        query = ""
    }

    @discardableResult func refresh(home: String?, password: String? = nil) -> Task<Void, Never>? {
        let selection = selected, filter = query
        close()
        guard let home else { state = .unavailable; return nil }
        query = filter
        state = .loading
        let current = token
        task = Task { [weak self, read] in
            let result: State
            let items: [NativeDashboardRow]
            do {
                items = try await read(home, password)
                result = .ready(Date())
            } catch {
                items = []
                switch error {
                case NativeDraftAccess.passphraseRequired: result = .locked
                case NativeDraftAccess.keyUnavailable: result = .keyUnavailable
                default: result = password == nil ? .unavailable : .locked
                }
            }
            guard let self, current == self.token, !Task.isCancelled else { return }
            self.rows = items
            self.state = result
            self.select(selection)
            self.task = nil
        }
        return task
    }
}

struct NativeScheduleSidebar: View {
    let dashboard: NativeDashboard
    var body: some View {
        let rows = dashboard.visible
        VStack(spacing: 0) {
            HStack {
                Button("Overview", systemImage: "square.grid.2x2") { dashboard.select(nil) }
                    .buttonStyle(.plain).font(.headline)
                    .foregroundStyle(dashboard.selected == nil ? Color.accentColor : .primary)
                Spacer()
                if case .ready = dashboard.state { Text("\(rows.count) shown").font(.callout).foregroundStyle(.secondary) }
            }.padding(.horizontal, 16).padding(.bottom, 8)
            Divider()
            List(rows, selection: Binding(get: { dashboard.selected }, set: { if let id = $0 { dashboard.select(id) } })) { row in
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: row.name).font(.headline).lineLimit(2)
                    Text(verbatim: row.project + " · " + row.kind).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    Label("Disabled", systemImage: "pause.circle").font(.callout)
                    Text(verbatim: row.cadence).font(.caption).foregroundStyle(.secondary)
                }.padding(.vertical, 4).tag(row.id)
            }.listStyle(.sidebar).accessibilityLabel("Native schedules")
        }
    }
}

struct NativeScheduleDetail: View {
    let dashboard: NativeDashboard
    let store: SessionStore
    @Binding var draftRoute: NativeDraftActions.Route?
    @State private var password = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Native schedules", systemImage: "calendar.badge.clock").font(WorkspaceType.title)
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") {
                    password = ""
                    dashboard.refresh(home: store.home?.path)
                }.disabled(dashboard.state == .loading)
            }.paneHeaderRow(singleLine: true)
            if case .ready(let date) = dashboard.state {
                HStack {
                    Text("Local drafts · No jobs will run")
                    Spacer()
                    Text(date, format: .dateTime.hour().minute().second()).help("Last read · Mac local time")
                }.font(.callout).paneHeaderDetail()
            }
            Divider()
            NativeDraftActions(store: store, route: $draftRoute)
            Divider()
            HelperCheckRow()
            contents.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { dashboard.refresh(home: store.home?.path) }
    }

    @ViewBuilder private var contents: some View {
        switch dashboard.state {
        case .idle, .loading: ProgressView("Reading local drafts…")
        case .locked:
            VStack(spacing: 12) {
                Label("Library locked", systemImage: "lock").font(.headline)
                Text("Check the original passphrase or library format.")
                SecureField("Library passphrase", text: $password).textFieldStyle(.roundedBorder)
                Button("Show schedules") {
                    dashboard.refresh(home: store.home?.path, password: password)
                    password = ""
                }.disabled(password.count < 12 || password.utf8.count > 1024)
            }.frame(maxWidth: 300)
        case .keyUnavailable, .unavailable:
            ContentUnavailableView("Drafts unavailable", systemImage: "lock.trianglebadge.exclamationmark",
                description: Text(dashboard.state == .keyUnavailable ? NativeDraftAccess.keyMessage :
                                  "Check the library and folder permissions, then refresh. The count is unknown."))
        case .ready:
            if let row = dashboard.selectedRow { detail(row).id(row.id) }
            else if dashboard.rows.isEmpty {
                ContentUnavailableView("No native schedules yet", systemImage: "calendar.badge.plus",
                    description: Text("Ask Freehand to propose a schedule, save it, then refresh here."))
            } else if dashboard.visible.isEmpty {
                ContentUnavailableView("No matching schedules", systemImage: "magnifyingglass")
            } else { overview }
        }
    }

    private var overview: some View {
        let rows = dashboard.visible
        let agents = rows.filter { $0.model != nil }.count
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                Text(dashboard.query.isEmpty ? "Overview" : "Search results").font(.title2.bold())
                HStack(spacing: 10) {
                    metric("Disabled", rows.count, "pause.circle", .secondary)
                    metric("AI agents", agents, "bubble.left", .blue)
                    metric("Scripts", rows.count - agents, "terminal", .purple)
                }
                Text("Saved schedules").font(.headline)
                ForEach(rows) { row in
                    Button { dashboard.select(row.id) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: row.model == nil ? "terminal" : "bubble.left").foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: row.name).font(.headline)
                                Text(verbatim: row.project + " · " + row.cadence).font(.callout).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("Disabled").foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Divider()
                }
            }.padding(18)
        }
    }

    private func metric(_ name: String, _ count: Int, _ symbol: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(name, systemImage: symbol).font(.callout.weight(.medium))
            Text("\(count)").font(.title.bold()).foregroundStyle(color)
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
    }

    private func detail(_ row: NativeDashboardRow) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Button("Overview", systemImage: "chevron.left") { dashboard.select(nil) }
                Text(verbatim: row.name).font(.title2.bold())
                Label("Disabled · Not registered", systemImage: "pause.circle").font(.headline)
                GroupBox {
                    VStack(alignment: .leading, spacing: 5) {
                        Label("Execution not authorized", systemImage: "lock").font(.headline)
                        Text("Revision \(row.revision) is saved only. No access has been granted.")
                        if NativeExecutionIdentity.configured == nil {
                            Text("Background execution is unavailable in this build. No trusted service identity is configured.")
                                .foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(5)
                }
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                    fact("Project", row.project)
                    fact("Type", row.kind)
                    if let model = row.model { fact("Model · effort", model) }
                    fact("Requested access", row.access)
                    fact("Timeout", row.timeout + " sec")
                    fact("Revision", String(row.revision))
                    fact("ID", row.id.uuidString)
                }.textSelection(.enabled)
                Divider()
                Text("Calendar preview").font(.headline)
                Text(verbatim: row.cadence)
                TimelineView(.everyMinute) { context in
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(row.preview(after: context.date), id: \.self) { date in
                            Text(date, format: .dateTime.weekday().day().month().year().hour().minute())
                        }
                    }.environment(\.timeZone, TimeZone(identifier: row.zone) ?? .gmt)
                }
                Text("Calendar only. These times are not scheduled runs.")
                    .foregroundStyle(.secondary).font(.callout)
            }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func fact(_ title: String, _ value: String) -> some View {
        GridRow { Text(title).foregroundStyle(.secondary); Text(verbatim: value) }
    }
}
