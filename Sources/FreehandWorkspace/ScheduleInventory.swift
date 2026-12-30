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

    var needsAttention: Bool {
        if timer == .draft { return false }
        if timer == .conflicting || timer == .unknown || configuration != .matched { return true }
        if history == .unknown { return timer != .enabled }
        return history == .held || latest?.status == .failed || latest?.status == .interrupted || latest?.status == .uncertain
    }

    var cadence: String {
        let names = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
        let days = weekdays.count == 7 ? "Daily" : weekdays.map { names[$0] }.joined(separator: ", ")
        return "\(days) · \(at) · \(timezone)"
    }

    var summary: String {
        "\(id), \(timerTitle), configuration \(configuration.rawValue), \(evidenceTitle), \(cadence)"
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
        case all = "All", attention = "Needs attention", paused = "Paused", enabled = "Enabled"
        func includes(_ job: ScheduleSnapshot.Job) -> Bool {
            switch self {
            case .all: return true
            case .attention: return job.needsAttention
            case .paused: return job.timer == .paused
            case .enabled: return job.timer == .enabled
            }
        }
    }

    private(set) var snapshot: ScheduleSnapshot?
    private(set) var filter = Filter.all
    var selectedID: String?
    var jobs: [ScheduleSnapshot.Job] { snapshot?.jobs ?? [] }
    var selected: ScheduleSnapshot.Job? { jobs.first { $0.id == selectedID } }
    var rows: [ScheduleSnapshot.Job] { jobs.filter { filter.includes($0) || $0.id == selectedID } }

    mutating func choose(_ next: Filter) {
        filter = next
        selectedID = jobs.first(where: next.includes)?.id
    }

    mutating func replace(_ next: ScheduleSnapshot) {
        snapshot = next
        if selected == nil { selectedID = jobs.first(where: filter.includes)?.id }
    }

    func fresh(at now: Date) -> Bool {
        guard let snapshot else { return false }
        return (0...60).contains(now.timeIntervalSince1970 - Double(snapshot.observed))
    }
}

struct ScheduleInventory: View {
    @Environment(\.dismiss) private var dismiss
    @State private var list = ScheduleList()
    @State private var request: UUID?
    @State private var problem: String?
    // Injection lets UI checks exercise the same presentation without reading this Mac.
    var capture: () async throws -> ScheduleSnapshot = { try await ScheduleCapture.read() }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Schedules", systemImage: "calendar.badge.clock").font(.title2.bold())
                Text("Read-only · This account").foregroundStyle(.secondary)
                Spacer()
                Button(list.snapshot == nil ? "Read schedules" : "Refresh") {
                    problem = nil
                    request = UUID()
                }.disabled(request != nil)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding()
            Divider()
            contents.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 740, height: 520)
        .task(id: request) {
            guard let current = request else { return }
            do {
                let snapshot = try await capture()
                guard !Task.isCancelled, current == request else { return }
                list.replace(snapshot)
            } catch {
                guard !Task.isCancelled, current == request else { return }
                problem = Self.message(for: error)
            }
            request = nil
        }
    }

    @ViewBuilder private var contents: some View {
        if request != nil {
            ProgressView("Reading registered schedules…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let problem {
            ContentUnavailableView("Schedule status unavailable", systemImage: "exclamationmark.triangle",
                                   description: Text(problem))
        } else if let snapshot = list.snapshot {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                if !list.fresh(at: context.date) {
                    ContentUnavailableView("Snapshot expired", systemImage: "clock.badge.exclamationmark",
                        description: Text("Refresh to check current status. Nothing runs automatically."))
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
                Text("Read across projects and profiles on this Mac account. Continue only if you trust the Scheduler 0.5.2 installation in ~/.local/share/uv/tools/freehand-scheduler and the jobs are idle. Only paused timers are checked for history. No jobs are started.")
                    .frame(maxWidth: 440)
            }
        }
    }

    static func message(for error: Error) -> String {
        switch error {
        case ScheduleCapture.Failure.missingRuntime: return "Scheduler’s uv Python installation was not found."
        case ScheduleCapture.Failure.missingResource: return "The packaged schedule reader is missing or changed."
        case ScheduleCapture.Failure.timeout: return "The schedule reader timed out."
        case ScheduleSnapshot.Failure.stale: return "The snapshot is stale or the clock changed. Refresh to check again."
        case ScheduleSnapshot.Failure.incompatible: return "Incompatible reader or snapshot. Scheduler 0.5.2 is required."
        case ScheduleSnapshot.Failure.invalid: return "The snapshot is incomplete, invalid or too large."
        default: return "The reader could not verify the inventory. The number of schedules is unknown."
        }
    }

    private func inventory(_ snapshot: ScheduleSnapshot) -> some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Filter schedules", selection: Binding(get: { list.filter }, set: { list.choose($0) })) {
                    ForEach(ScheduleList.Filter.allCases, id: \.self) { filter in
                        Text("\(filter.rawValue) (\(list.jobs.filter(filter.includes).count))")
                    }
                }.pickerStyle(.segmented).labelsHidden()
                Spacer()
                Text(Date(timeIntervalSince1970: Double(snapshot.observed)), style: .time)
                    .font(.callout).foregroundStyle(.secondary).help("Observed at · Mac local time")
                    .accessibilityLabel("Snapshot time, Mac local time")
            }.padding(12)
            Divider()
            HStack(spacing: 0) {
                List(list.rows, selection: $list.selectedID) { job in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(job.id).font(.headline).lineLimit(2)
                        HStack {
                            Text(job.timerTitle)
                            if job.configuration == .drift { Label("Drift", systemImage: "exclamationmark.triangle") }
                            Spacer()
                            Text(job.evidenceTitle)
                        }.font(.callout)
                        Text(job.cadence).font(.caption).foregroundStyle(.secondary)
                        if !list.filter.includes(job) { Text("Selected · outside filter").italic() }
                    }
                    .padding(.vertical, 4).help(job.summary)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(job.summary + (list.filter.includes(job) ? "" : ", outside filter"))
                    .tag(job.id)
                }.listStyle(.inset).frame(width: 294)
                Divider()
                if let job = list.selected {
                    ScheduleFacts(job: job).id(job.id)
                } else {
                    ContentUnavailableView("No selection", systemImage: "calendar", description: Text("Choose another filter or select a schedule."))
                }
            }
        }
    }
}

private struct ScheduleFacts: View {
    let job: ScheduleSnapshot.Job

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(job.id).font(.title3.bold()).textSelection(.enabled)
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
                if job.timer != .draft {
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
