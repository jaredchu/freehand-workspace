import Foundation
import FreehandCore

/// Offline runner kernel. One encrypted fixture per test registry. No executable, session,
/// job payload, dispatch authority or connection to the disabled library.
struct NativeRunLedger {
    struct CalendarRule: Codable, Equatable {
        let weekdays: Set<String>
        let time: String
        let zone: String
        var schedule: NativeSchedule? { NativeSchedule(weekdays: weekdays, at: time, zone: zone) }
    }
    struct Claim: Codable, Equatable {
        let scheduleID: UUID
        let slotUTC: Int64
        let owner: UUID
    }
    enum Outcome: String, Codable { case succeeded, failed, cancelled, timedOut }
    enum Stop: String, Codable { case cancel, timeout }
    struct Attempt: Codable, Equatable {
        let claim: Claim
        var started: Date?
        var stopRequested: Stop?
        var finished: Date?
        var outcome: Outcome?
    }
    private struct Record: Codable {
        let id: UUID
        let rule: CalendarRule
        let approval: RehearsalApproval?
        var paused: Bool
        var observedThrough: Int64
        var history: [Attempt] = []

        var valid: Bool {
            guard rule.schedule != nil, NativeRunLedger.validMinute(observedThrough) else { return false }
            if let approval { guard approval.id == id, approval.rule == rule, approval.valid else { return false } }
            var last: Int64?
            for attempt in history {
                let slot = attempt.claim.slotUTC
                guard id == attempt.claim.scheduleID, NativeRunLedger.validMinute(slot), slot <= observedThrough,
                      slot > (last ?? .min), attempt.outcome != nil || slot == history.last?.claim.slotUTC else { return false }
                if approval != nil {
                    guard (attempt.finished == nil) == (attempt.outcome == nil),
                          attempt.started != nil || (attempt.stopRequested == nil &&
                              (attempt.outcome == nil || attempt.outcome == .failed)),
                          attempt.outcome != .timedOut || attempt.stopRequested == .timeout,
                          attempt.outcome != .cancelled || attempt.stopRequested == .cancel else { return false }
                }
                last = slot
            }
            return true
        }
    }
    enum Failure: Error { case invalid, missing, unresolved }
    private var file: EncryptedDraftFile
    private var records: [Record]

    static func open(path: String, password: String, create: Bool = false) throws -> Self {
        let (file, clear) = try EncryptedDraftFile.unlock(.rehearsal, path: path, password: password, create: create)
        let records = try clear.map { try JSONDecoder().decode([Record].self, from: $0) } ?? []
        guard records.allSatisfy(\.valid), Set(records.map(\.id)).count == records.count else { throw Failure.invalid }
        var ledger = Self(file: file, records: records)
        if create { try ledger.persist([]) }
        return ledger
    }

    private static func validMinute(_ value: Int64) -> Bool {
        (0..<4_102_444_800).contains(value) && value % 60 == 0
    }

    private static func minute(_ date: Date) throws -> Int64 {
        let seconds = date.timeIntervalSince1970
        guard seconds.isFinite, seconds >= 0, seconds < 4_102_444_800 else { throw Failure.invalid }
        return Int64(seconds / 60) * 60
    }

    private mutating func persist(_ next: [Record], beforePublish: () throws -> Void = {},
                                  afterRename: () -> Void = {}) throws {
        file = try file.saving(JSONEncoder().encode(next), beforePublish: beforePublish, afterRename: afterRename)
        records = next
    }

    mutating func register(_ id: UUID, rule: CalendarRule, at now: Date) throws {
        try register(id, rule: rule, approval: nil, at: now)
    }

    mutating func register(_ approval: RehearsalApproval, at now: Date) throws {
        guard approval.valid else { throw Failure.invalid }
        try register(approval.id, rule: approval.rule, approval: approval, at: now)
    }

    private mutating func register(_ id: UUID, rule: CalendarRule, approval: RehearsalApproval?, at now: Date) throws {
        guard rule.schedule != nil, !records.contains(where: { $0.id == id }) else { throw Failure.invalid }
        try persist(records + [Record(id: id, rule: rule, approval: approval, paused: true, observedThrough: try Self.minute(now))])
    }

    private func index(_ id: UUID) throws -> Int {
        guard let index = records.firstIndex(where: { $0.id == id }) else { throw Failure.missing }
        return index
    }

    func history(_ id: UUID) throws -> [Attempt] { records[try index(id)].history }

    mutating func setPaused(_ paused: Bool, id: UUID, at now: Date) throws {
        let i = try index(id)
        var next = records
        if !paused, let last = records[i].history.last, last.outcome == nil { throw Failure.unresolved }
        next[i].paused = paused
        next[i].observedThrough = max(records[i].observedThrough, try Self.minute(now))
        try persist(next)
    }

    /// Sample the current minute only. A claim is returned only after durable publication.
    /// Reload on conflict. An interrupted publication is never permission to retry a run.
    mutating func tick(_ id: UUID, at now: Date, approval: RehearsalApproval? = nil,
                       beforePublish: () throws -> Void = {}, afterRename: () -> Void = {}) throws -> Claim? {
        let i = try index(id), record = records[i], minute = try Self.minute(now)
        guard record.approval == approval else { throw Failure.invalid }
        guard !record.paused else { return nil }
        if let last = record.history.last, last.outcome == nil { throw Failure.unresolved }
        guard minute > record.observedThrough else { return nil }
        guard let schedule = record.rule.schedule else { throw Failure.invalid }
        var next = records
        next[i].observedThrough = minute
        let boundary = Date(timeIntervalSince1970: Double(minute) - 1)
        guard schedule.nextThree(after: boundary).first?.timeIntervalSince1970 == Double(minute) else {
            try persist(next)
            return nil
        }
        let claim = Claim(scheduleID: id, slotUTC: minute, owner: UUID())
        next[i].history.append(Attempt(claim: claim))
        try persist(next, beforePublish: beforePublish, afterRename: afterRename)
        return claim
    }

    /// An observation is a snapshot, not a live process check.
    func clockBehind(_ id: UUID, at now: Date) throws -> Bool {
        try Self.minute(now) < records[index(id)].observedThrough
    }

    private mutating func change(_ claim: Claim, at now: Date, approval: RehearsalApproval?,
                                 _ edit: (inout Attempt) throws -> Void) throws {
        let i = try index(claim.scheduleID)
        guard records[i].approval == approval, var last = records[i].history.last,
              last.claim == claim, last.outcome == nil else { throw Failure.invalid }
        try edit(&last)
        var next = records
        next[i].history[records[i].history.count - 1] = last
        next[i].observedThrough = max(records[i].observedThrough, try Self.minute(now))
        guard next[i].valid else { throw Failure.invalid }
        try persist(next)
    }

    mutating func started(_ claim: Claim, approval: RehearsalApproval, at now: Date) throws {
        try change(claim, at: now, approval: approval) { attempt in
            guard attempt.started == nil else { throw Failure.invalid }
            attempt.started = now
        }
    }

    mutating func requestStop(_ claim: Claim, approval: RehearsalApproval, reason: Stop, at now: Date) throws {
        try change(claim, at: now, approval: approval) { attempt in
            guard attempt.started != nil, attempt.stopRequested == nil else { throw Failure.invalid }
            attempt.stopRequested = reason
        }
    }

    mutating func finish(_ claim: Claim, outcome: Outcome, at now: Date, approval: RehearsalApproval? = nil) throws {
        try change(claim, at: now, approval: approval) { attempt in
            attempt.outcome = outcome
            attempt.finished = now
        }
    }
}
