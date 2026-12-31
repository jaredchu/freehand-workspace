import FreehandCore
import ScheduleBridge
import SwiftUI

extension ScheduleSnapshot.Job {
    var timerTitle: String {
        switch timer {
        case .paused: return "Paused"
        case .enabled: return "Enabled"
        case .conflicting: return "Conflicting"
        case .unknown: return "Unknown"
        case .draft: return "Draft"
        }
    }

    var evidenceTitle: String {
        switch history {
        case .recorded:
            switch latest?.status {
            case .succeeded: return "Succeeded"
            case .failed: return "Failed"
            case .interrupted: return "Interrupted"
            case .uncertain: return "Uncertain"
            case nil: return "Unknown"
            }
        case .published: return "Receipt present"
        case .held: return "Claim only"
        case .noReceipt: return "No receipt"
        case .noRecord: return "No record"
        case .unknown: return timer == .enabled ? "Not inspected" : "Unknown"
        }
    }

    var openRecord: Bool { latest?.status == .uncertain }

    var running: Bool { openRecord && latest?.runner == .present }

    func evidence(watching: Bool) -> String {
        if watching && history == .unknown { return "Unknown" }
        if watching && openRecord {
            switch latest?.runner {
            case .present: return "Running"
            case .suspended: return "Unresponsive"
            case .gone: return "Interrupted*"
            case nil: return "Unknown"
            }
        }
        return evidenceTitle
    }

    var needsAttention: Bool {
        if timer == .draft { return false }
        if timer == .conflicting || timer == .unknown || configuration != .matched { return true }
        if history == .unknown { return timer != .enabled }
        if running { return false }
        return history == .held || latest?.status == .failed || latest?.status == .interrupted || latest?.status == .uncertain
    }

    var cadence: String {
        let names = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
        let days = weekdays.count == 7 ? "Daily" : weekdays.map { names[$0] }.joined(separator: ", ")
        return "\(days) · \(at) · \(timezone)"
    }

    var summary: String { summary(watching: false) }

    func summary(watching: Bool) -> String {
        "\(id), timer \(timerTitle), configuration \(configuration.rawValue), \(evidence(watching: watching)), \(cadence)"
    }

    func localTime(_ epoch: Int?) -> String {
        guard let epoch, let zone = TimeZone(identifier: timezone) else { return "Unknown" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = "dd MMM yyyy · HH:mm:ss Z"
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(epoch)))
    }
}

struct ScheduleList {
    enum Filter: String, CaseIterable {
        case all = "All", attention = "Needs attention", paused = "Paused", enabled = "Enabled", running = "Running", open = "Open records"
        func includes(_ job: ScheduleSnapshot.Job, watching: Bool = false) -> Bool {
            switch self {
            case .all: return true
            case .attention: return job.needsAttention || (watching && job.timer == .enabled && job.history == .unknown)
            case .paused: return job.timer == .paused
            case .enabled: return job.timer == .enabled
            case .running: return watching && job.running
            case .open: return job.openRecord
            }
        }
    }

    private(set) var snapshot: ScheduleSnapshot?
    private(set) var filter = Filter.all
    private(set) var watching = false
    var selectedID: String?
    var jobs: [ScheduleSnapshot.Job] { snapshot?.jobs ?? [] }
    var selected: ScheduleSnapshot.Job? { jobs.first { $0.id == selectedID } }
    var rows: [ScheduleSnapshot.Job] { jobs.filter { filter.includes($0, watching: watching) || $0.id == selectedID } }

    mutating func choose(_ next: Filter) {
        filter = next
        selectedID = jobs.first { next.includes($0, watching: watching) }?.id
    }

    mutating func replace(_ next: ScheduleSnapshot, watching: Bool = false) {
        self.watching = watching
        snapshot = next
        if selected == nil { selectedID = jobs.first { filter.includes($0, watching: watching) }?.id }
    }

    func fresh(at now: Date) -> Bool {
        guard let snapshot else { return false }
        return (0...(watching ? 15.0 : 60.0)).contains(now.timeIntervalSince1970 - Double(snapshot.observed))
    }
}

/// One model per window. The workspace owns the task, even when the sidebar is collapsed.
@MainActor @Observable final class ScheduleInventory {
    private(set) var list = ScheduleList()
    private(set) var request: UUID?
    private(set) var problem: String?
    private(set) var watching = false
    private(set) var reading = false
    private(set) var firstRead = false
    var background = false
    private(set) var showingOverview = true
    private(set) var newResults: Set<String> = []
    private var inProjects = false
    var query = "" {
        didSet {
            if !query.isEmpty { showingOverview = false }
            alignSelection()
        }
    }

    private func alignSelection() {
        if showingOverview { list.selectedID = nil; return }
        let visible = rows
        if !visible.contains(where: { $0.id == list.selectedID }) { list.selectedID = visible.first?.id }
    }
    private let capture: (Bool) async throws -> ScheduleSnapshot

    init(capture: @escaping (Bool) async throws -> ScheduleSnapshot = { try await ScheduleCapture.read(watch: $0) }) {
        self.capture = capture
    }

    var rows: [ScheduleSnapshot.Job] {
        list.rows.filter { query.isEmpty || $0.id.localizedCaseInsensitiveContains(query) }
    }

    func choose(_ filter: ScheduleList.Filter) {
        showingOverview = false
        list.choose(filter)
        list.selectedID = rows.first?.id
    }

    func select(_ id: String?) {
        guard let id, rows.contains(where: { $0.id == id }) else { return }
        showingOverview = false
        list.selectedID = id
    }

    func overview() {
        showingOverview = true
        query = ""
        list.choose(.all)
        list.selectedID = nil
    }

    func leaveSchedules() {
        guard watching && background else { stop(); return }
        inProjects = true
    }

    func returnToSchedules() {
        inProjects = false
        newResults.removeAll()
    }

    func counts(at now: Date) -> String? {
        guard watching, !firstRead, list.fresh(at: now) else { return nil }
        let running = list.jobs.filter(\.running).count
        let attention = list.jobs.filter { ScheduleList.Filter.attention.includes($0, watching: true) }.count
        return "\(running) running · \(attention) attention" + (newResults.isEmpty ? "" : " · \(newResults.count) new")
    }

    private func accept(_ snapshot: ScheduleSnapshot) {
        // Compare adjacent observations, never count first sight of an old result as new.
        if inProjects, list.watching, let prior = list.snapshot {
            for job in snapshot.jobs {
                guard let finish = job.latest?.finished, finish >= prior.observed,
                      let old = prior.jobs.first(where: { $0.id == job.id && $0.kind == job.kind }),
                      old.history == .recorded || old.history == .noRecord,
                      old.latest?.finished != finish || old.latest?.slot != job.latest?.slot else { continue }
                newResults.insert(job.id)
            }
        }
        list.replace(snapshot, watching: watching)
        alignSelection()
        firstRead = false
    }

    func begin(watch: Bool) {
        guard request == nil, !reading else { return }
        firstRead = true
        problem = nil
        watching = watch
        request = UUID()
    }

    func stop() {
        request = nil
        background = false
        returnToSchedules()
        showingOverview = query.isEmpty
        watching = false
        list = ScheduleList()
        firstRead = false
        problem = nil
    }

    func read(_ current: UUID?, wait: () async throws -> Void = { try await Task.sleep(for: .seconds(5)) }) async {
        guard let current else { return }
        repeat {
            guard !Task.isCancelled, current == request, !reading else { return }
            reading = true
            do {
                let snapshot = try await capture(watching)
                reading = false
                guard !Task.isCancelled, current == request else { return }
                accept(snapshot)
            } catch {
                reading = false
                guard !Task.isCancelled, current == request else { return }
                stop()
                problem = Self.message(for: error)
                return
            }
            guard watching else { request = nil; return }
            do { try await wait() } catch { return }
        } while current == request
    }

    nonisolated static func message(for error: Error) -> String {
        switch error {
        case ScheduleCapture.Failure.missingRuntime:
            return ScheduleCapture.hasPackagedReader ? "Workspace needs Homebrew Python 3.14 on Apple silicon."
                : "Scheduler’s uv Python installation was not found."
        case ScheduleCapture.Failure.missingResource: return "The packaged schedule reader is missing or changed."
        case ScheduleCapture.Failure.timeout: return "The schedule reader timed out."
        case ScheduleSnapshot.Failure.stale: return "The snapshot is stale or the clock changed. Refresh to check again."
        case ScheduleSnapshot.Failure.incompatible: return "Incompatible reader or snapshot. Use Scheduler 0.5.2 or a supported Workspace build."
        case ScheduleSnapshot.Failure.invalid: return "The snapshot is incomplete, invalid or too large."
        default: return "The reader could not verify the inventory. The number of schedules is unknown."
        }
    }
}

struct ScheduleSidebar: View {
    let inventory: ScheduleInventory

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            if !inventory.firstRead && inventory.list.fresh(at: Date()) {
                jobs
            } else {
                VStack {
                    Spacer()
                    if inventory.firstRead || inventory.list.snapshot != nil {
                        Label(inventory.firstRead ? "Reading schedules…" : "Snapshot expired", systemImage: "calendar.badge.clock")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        Button("Read schedules", systemImage: "calendar") { inventory.begin(watch: false) }
                            .buttonStyle(.borderedProminent).disabled(inventory.reading)
                        Button("Watch", systemImage: "waveform.path.ecg") { inventory.begin(watch: true) }
                            .disabled(inventory.reading)
                    }
                    Spacer()
                }.frame(maxWidth: .infinity)
            }
        }
    }

    private var jobs: some View {
        let list = inventory.list
        let rows = inventory.rows
        return VStack(spacing: 0) {
            HStack {
                Button("Overview", systemImage: "square.grid.2x2", action: inventory.overview)
                    .buttonStyle(.plain).font(.headline).foregroundStyle(inventory.showingOverview ? Color.accentColor : .primary)
                Spacer()
                Text("\(rows.count) shown").font(.callout).foregroundStyle(.secondary)
            }.padding(.horizontal, 16).padding(.bottom, 8)
            Divider()
            List(rows, selection: Binding(get: { inventory.list.selectedID }, set: inventory.select)) { job in
                VStack(alignment: .leading, spacing: 4) {
                    Text(job.id).font(.headline).lineLimit(2)
                    HStack(spacing: 5) {
                        Text(job.timerTitle)
                        Spacer(minLength: 0)
                        Text(job.evidence(watching: list.watching))
                            .foregroundStyle(job.running && list.watching ? Color.green :
                                job.openRecord ? .orange : job.latest?.status == .failed ? .red : .primary)
                    }.font(.callout)
                    if job.configuration == .drift {
                        Label("Configuration drift", systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                    }
                    Text(job.cadence).font(.caption).foregroundStyle(.secondary)
                    if !list.filter.includes(job, watching: list.watching) { Text("Selected · outside filter").italic() }
                }
                .padding(.vertical, 4).help(job.summary(watching: list.watching))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(job.summary(watching: list.watching) + (list.filter.includes(job, watching: list.watching) ? "" : ", outside filter"))
                .tag(job.id)
            }
            .listStyle(.sidebar).accessibilityLabel("Schedules")
            .overlay { if rows.isEmpty { Text("No matching schedules").foregroundStyle(.secondary) } }
        }
    }
}

struct ScheduleDetail: View {
    let inventory: ScheduleInventory
    @Binding var investigation: Investigation?
    let store: SessionStore
    @Binding var draftRoute: NativeDraftActions.Route?

    var body: some View {
        let request = inventory.request
        VStack(spacing: 0) {
            HStack {
                Label("Schedules", systemImage: "calendar.badge.clock").font(WorkspaceType.title)
                Spacer()
                if inventory.watching {
                    Label(inventory.reading ? "Checking…" : "Watching", systemImage: "waveform.path.ecg")
                        .foregroundStyle(.tint)
                    Button("Stop watching") { inventory.stop() }
                } else if inventory.list.snapshot != nil {
                    Button("Watch") { inventory.begin(watch: true) }
                        .help("Sample scheduled attempts every five seconds after each read")
                        .disabled(request != nil || inventory.reading)
                    Button("Refresh") { inventory.begin(watch: false) }
                        .disabled(request != nil || inventory.reading)
                }
            }.paneHeaderRow(singleLine: true)
            HStack {
                if inventory.watching {
                    Toggle("Watch in Projects", isOn: Bindable(inventory).background)
                        .help("Keep sampling while in Projects until stopped or the workspace closes")
                } else {
                    Text("Registered schedules · Read-only")
                }
                Spacer()
                if !inventory.firstRead, let snapshot = inventory.list.snapshot {
                    Text(Date(timeIntervalSince1970: Double(snapshot.observed)), format: .dateTime.hour().minute().second())
                        .help("Observed at · Mac local time").accessibilityLabel("Snapshot time, Mac local time")
                }
            }.font(.callout).paneHeaderDetail()
            Divider()
            NativeDraftActions(store: store, route: $draftRoute)
            Divider()
            contents.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private var contents: some View {
        let list = inventory.list
        if inventory.firstRead {
            ProgressView("Reading registered schedules…")
        } else if let problem = inventory.problem {
            ContentUnavailableView("Schedule status unavailable", systemImage: "exclamationmark.triangle",
                                   description: Text(problem))
        } else if let snapshot = list.snapshot {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                if !list.fresh(at: Date()) {
                    ContentUnavailableView("Snapshot expired", systemImage: "clock.badge.exclamationmark",
                        description: Text(list.watching ? "Waiting for a fresh sample…" : "Refresh to check current status."))
                } else if snapshot.jobs.isEmpty {
                    ContentUnavailableView("No registered schedules", systemImage: "calendar")
                } else {
                    VStack(spacing: 0) {
                        HStack {
                            if !inventory.showingOverview {
                                Button("Overview", systemImage: "chevron.left", action: inventory.overview)
                            }
                            Spacer()
                            ViewThatFits(in: .horizontal) {
                                filters.pickerStyle(.segmented).fixedSize()
                                filters.pickerStyle(.menu).fixedSize()
                            }
                        }.padding(.horizontal, 16).padding(.vertical, 8)
                        Divider()
                        selection(snapshot)
                    }
                }
            }
        } else {
            ContentUnavailableView {
                Label("Inspect registered schedules", systemImage: "calendar.badge.clock")
            } description: {
                let runtime = ScheduleCapture.hasPackagedReader
                    ? "Workspace uses the bundled Scheduler and Homebrew Python 3.14."
                    : "Trust Scheduler 0.5.2 or a supported Workspace build in ~/.local/share/uv/tools/freehand-scheduler."
                VStack(spacing: 10) {
                    Text("Choose Read schedules while jobs are idle to see paused history. Watch samples enabled and paused jobs every five seconds after each read. Neither starts jobs.")
                    Text(runtime).font(.callout)
                }.frame(maxWidth: 440)
            }
        }
    }

    private var filters: some View {
        let list = inventory.list
        let options = ScheduleList.Filter.allCases.filter { list.watching || ($0 != .open && $0 != .running) }
        return Picker("Filter schedules", selection: Binding(get: { inventory.list.filter }, set: inventory.choose)) {
            ForEach(options, id: \.self) { filter in
                let count = list.jobs.filter { filter.includes($0, watching: list.watching) }.count
                Text("\(filter.rawValue) (\(count))")
            }
        }.labelsHidden()
    }

    @ViewBuilder private func selection(_ snapshot: ScheduleSnapshot) -> some View {
        let list = inventory.list
        if inventory.showingOverview {
            ScheduleDashboard(summary: ScheduleOverview(list: list)) { inventory.select($0) }
        } else if let job = list.selected {
            VStack(spacing: 0) {
                ScheduleFacts(job: job, watching: list.watching, observed: snapshot.observed).id(job.id)
                if job.timer != .draft {
                    Divider()
                    HStack {
                        Text("Pin this sample").foregroundStyle(.secondary)
                        Spacer()
                        Button("Ask Freehand…") {
                            investigation = Investigation(job: job, observed: snapshot.observed)
                        }
                    }.padding(12)
                }
            }
        } else {
            ContentUnavailableView("No selection", systemImage: "calendar", description: Text("Choose another filter or select a schedule."))
        }
    }
}

extension ScheduleSnapshot.Event.Stage {
    var milestone: String {
        switch self {
        case .scriptVerified: "Script digest verified"
        case .scriptSpawned: "Bash process started"
        case .promptRead: "Prompt loaded"
        case .sessionCreated: "Freehand session recorded"
        case .promptSent: "Prompt sent"
        case .firstTool: "First tool start reported"
        case .firstText: "First text received"
        }
    }
}

private struct ScheduleFacts: View {
    let job: ScheduleSnapshot.Job
    let watching: Bool
    let observed: Int

    @ViewBuilder private var runnerDetail: some View {
        switch job.latest?.runner {
        case .present:
            Label("Running · runner present", systemImage: "play.circle.fill").foregroundStyle(.green)
            Text("The scheduler process was present at the last check. Child or AI progress is not verified.")
        case .suspended:
            Label("Unresponsive · runner suspended", systemImage: "pause.circle.fill").foregroundStyle(.orange)
            Text("macOS reported a stopped scheduler process. It may resume. The child may still be active.")
        case .gone:
            Label("Interrupted* · runner gone", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text("* Inferred from the missing original runner. No final outcome recorded. The child may still be active.")
        case nil:
            Label("Unknown · open record", systemImage: "questionmark.circle")
            Text("No matching runner evidence. This is not proof of a live or interrupted run.")
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(job.id).font(.title2.bold()).textSelection(.enabled)
                HStack(spacing: 12) {
                    Label(job.timerTitle, systemImage: job.timer == .paused ? "pause.circle" : "calendar")
                    if job.configuration == .drift {
                        Label("Configuration drift", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                    Text(job.evidence(watching: watching)).foregroundStyle(job.latest?.status == .failed ? Color.red : .secondary)
                }.font(.headline)
                if job.timer != .draft { ScheduleDiagnostics(job: job) }
                if watching && job.timer != .draft {
                    VStack(alignment: .leading, spacing: 8) {
                        if job.openRecord {
                            runnerDetail
                            Divider()
                        }
                        Text("Run timeline · latest scheduled attempt").font(.headline)
                        if let attempt = job.latest {
                            RunMilestone(time: job.localTime(attempt.started), title: "Started", symbol: "play.circle.fill")
                            ForEach(attempt.events ?? [], id: \.stage) { event in
                                RunMilestone(time: job.localTime(event.at), title: event.stage.milestone)
                            }
                            if attempt.sessionRecorded == true && attempt.events?.contains(where: { $0.stage == .sessionCreated }) != true {
                                Label("Freehand session recorded · time unknown", systemImage: "bubble.left.and.bubble.right")
                            }
                            if let end = attempt.finished {
                                let success = attempt.status == .succeeded
                                RunMilestone(time: job.localTime(end), title: job.evidenceTitle,
                                             detail: ScheduleOverview.duration(end - attempt.started),
                                             color: success ? .green : .red,
                                             symbol: success ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                            } else if job.running {
                                RunMilestone(time: job.localTime(observed), title: "Runner present at check",
                                             detail: "\(ScheduleOverview.duration(observed - attempt.started)) since start · no finish recorded",
                                             color: .green, symbol: "waveform.path.ecg")
                            } else {
                                Label("No finish recorded", systemImage: "clock.badge.questionmark").foregroundStyle(.orange)
                            }
                            Text("Slot · \(job.localTime(attempt.slot))").font(.callout).foregroundStyle(.secondary)
                            if job.nominalResult == nil { Text("Not evidence for the last nominal slot.") }
                        } else {
                            Text("History · \(job.evidence(watching: true))")
                            Text("No verified attempt shown. This does not establish a missed run.")
                        }
                        Text("Sampled history, not proof of delivery.").font(.callout).foregroundStyle(.secondary)
                    }
                    Divider()
                }
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                    fact("Type", job.kind.rawValue)
                    fact("Timer", job.timerTitle)
                    if job.timer != .draft {
                        fact("Loaded", flag(job.loaded))
                        fact("Disabled", flag(job.disabled))
                        fact("Configuration", job.configuration.rawValue.capitalized)
                    }
                    fact("Schedule", job.cadence)
                    if job.timer != .draft {
                        fact("Grace", "\(job.graceMinutes) min")
                        fact("Last nominal", job.localTime(job.nominal))
                        fact("Next nominal", job.localTime(job.nextNominal))
                    }
                }
                if job.timer == .paused { Text("Paused. Nominal times are calendar entries, not dispatches.").foregroundStyle(.secondary) }
                if !watching && job.timer != .draft {
                    Divider()
                    if let attempt = job.latest {
                        Text("Latest scheduled attempt · \(job.evidenceTitle)").font(.headline)
                        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                            fact("Slot", job.localTime(attempt.slot))
                            fact("Started", job.localTime(attempt.started))
                            fact("Finished", job.localTime(attempt.finished))
                        }
                        if job.nominalResult == nil { Text("This attempt does not establish an outcome for the last nominal slot.") }
                        if attempt.status == .uncertain { Text("Recorded as running. Current activity is unknown.") }
                    } else {
                        Text("History · \(job.evidenceTitle)").font(.headline)
                        Text("No verified attempt shown. This does not establish a missed run.")
                    }
                    Text("History is checked only for paused, matching registrations. Delivery is not verified.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
        }
    }

    private func flag(_ value: Bool?) -> String { value.map { $0 ? "Yes" : "No" } ?? "Unknown" }
    private func fact(_ label: String, _ value: String) -> some View {
        GridRow { Text(label).foregroundStyle(.secondary); Text(value).monospacedDigit() }
            .accessibilityElement(children: .combine)
    }
}
