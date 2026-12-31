import FreehandCore
import SwiftUI

/// A projection of one sample. Sections overlap: a paused job can still have a live runner.
struct ScheduleOverview {
    struct Row: Identifiable {
        let id: String
        let title: String
        let detail: String
        let status: String
    }

    var running: [Row] = []
    var attention: [Row] = []
    var upcoming: [Row] = []
    var enabled = 0
    var paused = 0
    var sampled = false

    init(list: ScheduleList) {
        sampled = list.watching
        guard let snapshot = list.snapshot else { return }
        for job in list.jobs {
            let detail = "\(job.kind.rawValue) · \(job.timerTitle)"
            if job.timer == .paused { paused += 1 }
            if job.timer == .enabled { enabled += 1 }
            if ScheduleList.Filter.running.includes(job, watching: list.watching), let attempt = job.latest {
                let milestone = attempt.events?.last?.stage.milestone ?? "Started"
                running.append(Row(id: job.id, title: job.id, detail: "\(detail) · \(milestone)",
                                   status: Self.duration(snapshot.observed - attempt.started)))
            }
            if ScheduleList.Filter.attention.includes(job, watching: list.watching) {
                let status = job.configuration == .drift ? "Configuration drift" : job.evidence(watching: list.watching)
                let issue = job.configuration == .matched ? job.failureDiagnostic?.title : job.registeredChecks
                attention.append(Row(id: job.id, title: job.id, detail: detail + (issue.map { " · " + $0 } ?? ""), status: status))
            }
        }
        upcoming = list.jobs.filter { $0.timer == .enabled && $0.configuration == .matched && $0.nextNominal != nil }
            .sorted { ($0.nextNominal ?? 0, $0.id) < ($1.nextNominal ?? 0, $1.id) }
            .prefix(5).map { Row(id: $0.id, title: $0.id, detail: $0.timezone, status: $0.localTime($0.nextNominal)) }
    }

    init(demo: ScheduleDemo) {
        sampled = true
        for job in demo.jobs {
            let detail = "\(job.kind) · \(job.timerLabel)"
            if job.timer == .paused { paused += 1 }
            if job.timer == .active { enabled += 1 }
            if job.status == .running {
                running.append(Row(id: job.id, title: job.name, detail: "\(detail) · \(job.events.last?.title ?? "Started")",
                                   status: Self.duration(demo.second)))
            }
            if ScheduleDemo.Filter.attention.includes(job) {
                attention.append(Row(id: job.id, title: job.name, detail: detail,
                                     status: job.drift ? "Configuration drift" : job.status.rawValue))
            }
        }
        upcoming = demo.jobs.filter { $0.timer == .active && !$0.drift }
            .sorted { ($0.slot, $0.id) < ($1.slot, $1.id) }.prefix(5)
            .map { Row(id: $0.id, title: $0.name, detail: $0.projectName, status: $0.nextSlot) }
    }

    static func duration(_ seconds: Int) -> String {
        Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
    }
}

struct ScheduleDashboard: View {
    let summary: ScheduleOverview
    let select: (String) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Overview").font(.title2.bold())
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { activity; timers }
                    VStack(spacing: 10) {
                        HStack(spacing: 10) { activity }
                        HStack(spacing: 10) { timers }
                    }
                }
                if summary.sampled {
                    section("Running now", rows: summary.running, color: .green, empty: "No confirmed runners in this sample.")
                } else {
                    Label("Choose Watch to check for active runners.", systemImage: "waveform.path.ecg").foregroundStyle(.secondary)
                }
                section("Needs attention", rows: summary.attention, color: .orange, empty: "No matching jobs in this sample.")
                section("Upcoming · nominal", rows: summary.upcoming, color: .secondary, empty: "No verified upcoming times for enabled jobs.")
                Text("Counts overlap. Times are scheduled slots, not guaranteed starts.").font(.callout).foregroundStyle(.secondary)
            }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var activity: some View {
        metric("Running", "waveform.path.ecg", .green, summary.sampled ? summary.running.count : nil)
        metric("Needs attention", "exclamationmark.triangle", .orange, summary.attention.count)
    }

    @ViewBuilder private var timers: some View {
        metric("Enabled", "calendar", .blue, summary.enabled)
        metric("Paused", "pause.circle", .secondary, summary.paused)
    }

    private func metric(_ title: String, _ symbol: String, _ color: Color, _ count: Int?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: symbol).font(.callout.weight(.medium)).foregroundStyle(.secondary)
            Text(count.map(String.init) ?? "—").font(.title.bold().monospacedDigit()).foregroundStyle(count == 0 ? .secondary : color)
        }
        .padding(12).frame(minWidth: 152, maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .ignore).accessibilityLabel("\(title): \(count.map(String.init) ?? "Not sampled")")
    }

    private func section(_ title: String, rows: [ScheduleOverview.Row], color: Color, empty: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            if rows.isEmpty { Text(empty).foregroundStyle(.secondary) }
            ForEach(rows) { row in
                Button { select(row.id) } label: {
                    HStack(spacing: 10) {
                        Circle().fill(color).frame(width: 7, height: 7)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(row.title).fontWeight(.medium)
                            Text(row.detail).font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        Text(row.status).monospacedDigit().foregroundStyle(color).multilineTextAlignment(.trailing)
                        Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                    }.padding(.vertical, 6).contentShape(Rectangle())
                }.buttonStyle(.plain)
                Divider()
            }
        }
    }
}

/// Compact, non-modal status in Projects. Counts are snapshot evidence, never inferred from elapsed time.
struct WatchStrip: View {
    let title: String
    let counts: String?
    let stop: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Label(title, systemImage: "waveform.path.ecg").font(.callout.weight(.semibold))
                if let counts { Text(counts).monospacedDigit().font(.caption) }
            }
            Spacer(minLength: 2)
            Button("Stop", action: stop).controlSize(.small)
        }.padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 9))
            .padding(.horizontal, 12).padding(.bottom, 6)
    }
}

struct RunMilestone: View {
    let time: String
    let title: String
    var detail: String? = nil
    var color: Color = .accentColor
    var symbol = "checkmark.circle.fill"

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(time).font(.callout.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
            Image(systemName: symbol).foregroundStyle(color).frame(width: 16)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.medium)
                if let detail { Text(detail).font(.callout).foregroundStyle(.secondary) }
            }
        }.padding(.vertical, 3).accessibilityElement(children: .combine)
    }
}
