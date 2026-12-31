import SwiftUI

/// Read-only projection. No worker token, grant identity, payload or command channel.
struct NativeRunSnapshot: Equatable {
    struct Row: Identifiable, Equatable {
        let id: Int64
        let started: Date?
        let stop: NativeRunLedger.Stop?
        let finished: Date?
        let outcome: NativeRunLedger.Outcome?
        let acknowledged: Date?

        init(_ attempt: NativeRunLedger.Attempt) {
            id = attempt.claim.slotUTC
            started = attempt.started
            stop = attempt.stopRequested
            finished = attempt.finished
            outcome = attempt.outcome
            acknowledged = attempt.acknowledged
        }

        var open: Bool { outcome == nil && acknowledged == nil }
        var title: String {
            switch outcome {
            case .succeeded: return "Succeeded"
            case .failed: return "Failed"
            case .cancelled: return "Cancelled"
            case .timedOut: return "Timed out"
            case nil: return open ? "Unknown · unresolved" : "Unknown · reviewed"
            }
        }
    }
    let revision: Int
    let paused: Bool
    let expires: Date?
    let currentPermit: Bool
    let sampled: Date
    let clockBehind: Bool
    let attempts: [Row]
    var status: String {
        if attempts.first?.open == true { return "Blocked · unresolved attempt" }
        if paused { return "Paused" }
        if clockBehind { return "Blocked · clock behind" }
        guard currentPermit else { return "Blocked · no current permit" }
        return "Permit on file"
    }

    /// Illustrative only. No ledger is opened when viewing the sample.
    static var example: Self {
        let id = UUID(), slot: Int64 = 1_735_689_600
        func row(_ day: Int64, _ outcome: NativeRunLedger.Outcome?, reviewed: Bool = false) -> Row {
            let time = slot + day * 86_400
            let start = Date(timeIntervalSince1970: Double(time + 1))
            let claim = NativeRunLedger.Claim(scheduleID: id, slotUTC: time, owner: UUID())
            return Row(.init(claim: claim, started: start,
                             stopRequested: outcome == .timedOut ? .timeout : outcome == nil ? .cancel : nil,
                             finished: outcome == nil ? nil : start.addingTimeInterval(3), outcome: outcome,
                             acknowledged: reviewed ? start.addingTimeInterval(600) : nil))
        }
        return Self(revision: 1, paused: false, expires: Date(timeIntervalSince1970: Double(slot + 5 * 86_400)),
                    currentPermit: true, sampled: Date(timeIntervalSince1970: Double(slot + 3 * 86_400 + 30)),
                    clockBehind: false, attempts: [row(3, nil), row(2, .timedOut), row(1, nil, reviewed: true), row(0, .succeeded)])
    }
}

struct NativeRunMonitor: View {
    let snapshot: NativeRunSnapshot
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Run history", systemImage: "clock.arrow.circlepath").font(.title2.bold())
                Spacer()
                Text("Sample · Read-only").foregroundStyle(.secondary)
            }
            Text(snapshot.status).font(.headline)
            Text("Revision \(snapshot.revision) · UTC · This snapshot cannot verify process liveness.")
                .foregroundStyle(.secondary)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(snapshot.attempts) { row in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(row.title).font(.headline)
                                    .foregroundStyle(row.outcome == .succeeded ? Color.green : .orange)
                                Spacer()
                                Text("Slot · " + Date(timeIntervalSince1970: Double(row.id)).ISO8601Format())
                                    .font(.callout.monospacedDigit())
                            }
                            if let started = row.started { event("Start recorded", started) }
                            if let stop = row.stop {
                                Text(stop == .cancel ? "Cancellation requested" : "Timeout stop requested")
                            }
                            if let finished = row.finished { event("Result recorded", finished) }
                            if let reviewed = row.acknowledged { event("Reviewed without a result", reviewed) }
                            if row.open {
                                Text("No result recorded. Verify the worker and child have stopped before review. Do not retry this slot.")
                                    .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
                            }
                        }
                        Divider()
                    }
                }
            }
            HStack { Spacer(); Button("Close") { dismiss() }.keyboardShortcut(.cancelAction) }
        }.padding(20).frame(width: 580, height: 500)
    }

    private func event(_ title: String, _ date: Date) -> some View {
        HStack { Text(title); Spacer(); Text(date.ISO8601Format()).monospacedDigit() }
    }
}
