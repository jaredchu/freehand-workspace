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

struct ScheduleInventory: View {
    @Environment(\.dismiss) private var dismiss
    @State private var investigation: Investigation?
    @State private var list = ScheduleList()
    @State private var request: UUID?
    @State private var problem: String?
    @State private var watching = false
    @State private var reading = false
    @State private var firstRead = false
    // Injection lets UI checks exercise the same presentation without reading this Mac.
    var capture: (Bool) async throws -> ScheduleSnapshot = { try await ScheduleCapture.read(watch: $0) }

    private func begin(watch: Bool) {
        firstRead = true
        problem = nil
        watching = watch
        request = UUID()
    }

    private func stop() {
        request = nil
        watching = false
        list = ScheduleList()
        firstRead = false
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Schedules", systemImage: "calendar.badge.clock").font(.title2.bold())
                if watching {
                    Label(reading ? "Checking…" : "Watching", systemImage: "waveform.path.ecg")
                        .foregroundStyle(.tint)
                    Spacer()
                    Button("Stop watching") { stop() }
                } else {
                    Text("Read-only · This account").foregroundStyle(.secondary)
                    Spacer()
                    Button("Watch") { begin(watch: true) }
                        .help("Sample scheduled attempts every five seconds after each read while this sheet is open")
                        .disabled(request != nil || reading)
                    Button(list.snapshot == nil ? "Read schedules" : "Refresh") { begin(watch: false) }
                        .disabled(request != nil || reading)
                }
                Button("Done") { stop(); dismiss() }.keyboardShortcut(.cancelAction)
            }.padding()
            Divider()
            contents.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 740, height: 520)
        .sheet(item: $investigation) { ScheduleAsk(pin: $0) }
        .task(id: request) {
            guard let current = request else { return }
            repeat {
                guard !Task.isCancelled, current == request else { return }
                reading = true
                do {
                    let snapshot = try await capture(watching)
                    reading = false
                    guard !Task.isCancelled, current == request else { return }
                    list.replace(snapshot, watching: watching)
                    firstRead = false
                } catch {
                    reading = false
                    guard !Task.isCancelled, current == request else { return }
                    stop()
                    problem = Self.message(for: error)
                    return
                }
                guard watching else { request = nil; return }
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            } while current == request
        }
    }

    @ViewBuilder private var contents: some View {
        if firstRead {
            ProgressView("Reading registered schedules…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let problem {
            ContentUnavailableView("Schedule status unavailable", systemImage: "exclamationmark.triangle",
                                   description: Text(problem))
        } else if let snapshot = list.snapshot {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                if !list.fresh(at: context.date) {
                    ContentUnavailableView("Snapshot expired", systemImage: "clock.badge.exclamationmark",
                        description: Text(watching ? "Waiting for a fresh sample…" : "Refresh to check current status."))
                } else if snapshot.jobs.isEmpty {
                    ContentUnavailableView("No registered schedules", systemImage: "calendar")
                } else {
                    inventory(snapshot)
                }
            }
        } else {
            ContentUnavailableView {
                Label("Inspect registered schedules", systemImage: "calendar.badge.clock")
            } description: {
                let runtime = ScheduleCapture.isPreview
                    ? "Preview uses the bundled Scheduler and Homebrew Python 3.14."
                    : "Trust Scheduler 0.5.2 or a supported Workspace build in ~/.local/share/uv/tools/freehand-scheduler."
                Text("\(runtime) Read schedules once while idle for paused history. Watch checks enabled and paused jobs across this account every 5 seconds after each read, using temporary ledger copies in memory. Neither starts jobs.")
                    .frame(maxWidth: 440)
            }
        }
    }

    static func message(for error: Error) -> String {
        switch error {
        case ScheduleCapture.Failure.missingRuntime:
            return ScheduleCapture.isPreview ? "Preview needs Homebrew Python 3.14 on Apple silicon."
                : "Scheduler’s uv Python installation was not found."
        case ScheduleCapture.Failure.missingResource: return "The packaged schedule reader is missing or changed."
        case ScheduleCapture.Failure.timeout: return "The schedule reader timed out."
        case ScheduleSnapshot.Failure.stale: return "The snapshot is stale or the clock changed. Refresh to check again."
        case ScheduleSnapshot.Failure.incompatible: return "Incompatible reader or snapshot. Use Scheduler 0.5.2 or a supported Workspace build."
        case ScheduleSnapshot.Failure.invalid: return "The snapshot is incomplete, invalid or too large."
        default: return "The reader could not verify the inventory. The number of schedules is unknown."
        }
    }

    private func inventory(_ snapshot: ScheduleSnapshot) -> some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Filter schedules", selection: Binding(get: { list.filter }, set: { list.choose($0) })) {
                    ForEach(ScheduleList.Filter.allCases.filter { watching || ($0 != .open && $0 != .running) }, id: \.self) { filter in
                        Text("\(filter.rawValue) (\(list.jobs.filter { filter.includes($0, watching: watching) }.count))")
                    }
                }.pickerStyle(.segmented).labelsHidden()
                Spacer()
                Text(Date(timeIntervalSince1970: Double(snapshot.observed)), format: .dateTime.hour().minute().second())
                    .font(.callout).foregroundStyle(.secondary).help("Observed at · Mac local time")
                    .accessibilityLabel("Snapshot time, Mac local time")
            }.padding(12)
            Divider()
            HStack(spacing: 0) {
                List(list.rows, selection: $list.selectedID) { job in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(job.id).font(.headline).lineLimit(2)
                        HStack {
                            Text(watching && job.openRecord ? "Timer: \(job.timerTitle)" : job.timerTitle)
                            if job.configuration == .drift { Label("Drift", systemImage: "exclamationmark.triangle") }
                            Spacer()
                            Text(job.evidence(watching: watching))
                                .foregroundStyle(job.running && watching ? Color.green : (job.openRecord ? Color.orange : Color.primary))
                        }.font(.callout)
                        Text(job.cadence).font(.caption).foregroundStyle(.secondary)
                        if !list.filter.includes(job, watching: watching) { Text("Selected · outside filter").italic() }
                    }
                    .padding(.vertical, 4).help(job.summary(watching: watching))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(job.summary(watching: watching) + (list.filter.includes(job, watching: watching) ? "" : ", outside filter"))
                    .tag(job.id)
                }.listStyle(.inset).frame(width: 294)
                Divider()
                if let job = list.selected {
                    VStack(spacing: 0) {
                        ScheduleFacts(job: job, watching: watching).id(job.id)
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
    }
}

private extension ScheduleSnapshot.Event.Stage {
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
                Text(job.id).font(.title3.bold()).textSelection(.enabled)
                if watching && job.timer != .draft {
                    VStack(alignment: .leading, spacing: 8) {
                        if job.openRecord {
                            runnerDetail
                            Divider()
                        }
                        Text("Latest scheduled attempt").font(.headline)
                        if let attempt = job.latest {
                            Label("Started · \(job.localTime(attempt.started))", systemImage: "play.circle")
                            ForEach(attempt.events ?? [], id: \.stage) { event in
                                Label("\(event.stage.milestone) · \(job.localTime(event.at))", systemImage: "circle.fill")
                                    .font(.callout)
                            }
                            if attempt.sessionRecorded == true && attempt.events?.contains(where: { $0.stage == .sessionCreated }) != true {
                                Label("Freehand session recorded", systemImage: "bubble.left.and.bubble.right")
                            }
                            if let end = attempt.finished {
                                Label("\(job.evidenceTitle) · \(job.localTime(end))",
                                      systemImage: attempt.status == .succeeded ? "checkmark.circle" : "exclamationmark.circle")
                                    .foregroundStyle(attempt.status == .succeeded ? Color.green : Color.red)
                            } else {
                                Label("No finish recorded", systemImage: "clock.badge.questionmark")
                                    .foregroundStyle(.orange)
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
