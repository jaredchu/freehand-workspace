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
    /// Fixture identity only. Not a credential or a real host grant.
    struct Permit: Codable, Equatable {
        let id: UUID
        let issued: Date
        let expires: Date

        var valid: Bool {
            let duration = expires.timeIntervalSince(issued)
            return duration > 0 && duration <= 7 * 86_400 &&
                (try? NativeRunLedger.minute(issued)) != nil && (try? NativeRunLedger.minute(expires)) != nil
        }
        func includes(_ date: Date) -> Bool { date >= issued && date < expires }
    }
    enum Outcome: String, Codable { case succeeded, failed, cancelled, timedOut }
    enum Stop: String, Codable { case cancel, timeout }
    struct Attempt: Codable, Equatable {
        let claim: Claim
        var permit: Permit?
        var claimedAt: Date?
        var started: Date?
        var stopRequested: Stop?
        var stopTime: Date?
        var finished: Date?
        var outcome: Outcome?
        // Owner acknowledgement is NOT an exit event. Preserve the missing outcome forever.
        var acknowledged: Date?
        var open: Bool { outcome == nil && acknowledged == nil }

        // Synthetic demo rows have no claim timestamp and are never persisted.
        func ordered(through observed: Int64) -> Bool {
            guard let claimedAt, (try? NativeRunLedger.minute(claimedAt)) == claim.slotUTC,
                  (stopTime == nil) == (stopRequested == nil),
                  (finished == nil) == (outcome == nil) else { return false }
            var previous = claimedAt
            for event in [started, stopTime, finished, acknowledged].compactMap({ $0 }) {
                guard event >= previous, let minute = try? NativeRunLedger.minute(event), minute <= observed else { return false }
                previous = event
            }
            return true
        }
    }
    private struct Record: Codable {
        let id: UUID
        let rule: CalendarRule
        let approval: RehearsalApproval?
        var permit: Permit?
        var paused: Bool
        var observedThrough: Int64
        var history: [Attempt] = []

        var valid: Bool {
            guard rule.schedule != nil, NativeRunLedger.validMinute(observedThrough) else { return false }
            if let approval { guard approval.id == id, approval.rule == rule, approval.valid else { return false } }
            if let permit { guard approval != nil, permit.valid else { return false } }
            var last: Int64?
            for attempt in history {
                let slot = attempt.claim.slotUTC
                guard id == attempt.claim.scheduleID, attempt.ordered(through: observedThrough), slot <= observedThrough,
                      slot > (last ?? .min), !attempt.open || slot == history.last?.claim.slotUTC else { return false }
                if attempt.acknowledged != nil {
                    guard approval != nil, attempt.outcome == nil else { return false }
                }
                guard (approval != nil) == (attempt.permit != nil) else { return false }
                if let grant = attempt.permit {
                    guard approval != nil, grant.valid, let admission = attempt.claimedAt, grant.includes(admission),
                          grant.includes(Date(timeIntervalSince1970: Double(slot))),
                          !attempt.open || grant == permit || (paused && permit == nil) else { return false }
                }
                if approval != nil {
                    guard attempt.started != nil || (attempt.stopRequested == nil &&
                              (attempt.outcome == nil || attempt.outcome == .failed)),
                          attempt.outcome != .timedOut || attempt.stopRequested == .timeout,
                          attempt.outcome != .cancelled || attempt.stopRequested == .cancel else { return false }
                }
                last = slot
            }
            return true
        }
    }
    enum Failure: Error { case invalid, missing, unresolved, unauthorized }
    private var file: EncryptedDraftFile
    private var records: [Record]
    private var current: (@Sendable (UUID) throws -> RehearsalApproval?)?

    private func verify(_ expected: RehearsalApproval) throws {
        if let current, try current(expected.id) != expected { throw Failure.unauthorized }
    }

    static func open(path: String, password: String, create: Bool = false) throws -> Self {
        let (file, clear) = try EncryptedDraftFile.unlock(.rehearsal, path: path, password: password, create: create)
        return try decode(file, clear, create: create)
    }

    static func execution(path: String, slot: UUID, keys: any ExecutionFixtureKeys, create: Bool,
                          current: @escaping @Sendable (UUID) throws -> RehearsalApproval?) throws -> Self {
        let (file, clear) = try EncryptedDraftFile.execution(path: path, slot: slot, keys: keys, create: create)
        var ledger = try decode(file, clear, create: create)
        guard ledger.records.count <= 1, ledger.records.allSatisfy({ $0.approval != nil }) else { throw Failure.invalid }
        ledger.current = current
        return ledger
    }

    private static func decode(_ file: EncryptedDraftFile, _ clear: Data?, create: Bool) throws -> Self {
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
        guard current == nil else { throw Failure.unauthorized }
        try register(id, rule: rule, approval: nil, at: now)
    }

    mutating func register(_ approval: RehearsalApproval, at now: Date) throws {
        guard approval.valid else { throw Failure.invalid }
        try register(approval.id, rule: approval.rule, approval: approval, at: now)
    }

    private mutating func register(_ id: UUID, rule: CalendarRule, approval: RehearsalApproval?, at now: Date) throws {
        guard rule.schedule != nil, !records.contains(where: { $0.id == id }) else { throw Failure.invalid }
        // All writes compare the whole file. Keep unrelated schedules out of a
        // worker's execution vault so they cannot invalidate a pending completion.
        guard current == nil || records.isEmpty else { throw Failure.invalid }
        let record = Record(id: id, rule: rule, approval: approval, paused: true, observedThrough: try Self.minute(now))
        let snapshot = self
        try persist(records + [record], beforePublish: {
            if let approval { try snapshot.verify(approval) }
        })
    }

    private func index(_ id: UUID) throws -> Int {
        guard let index = records.firstIndex(where: { $0.id == id }) else { throw Failure.missing }
        return index
    }

    func history(_ id: UUID) throws -> [Attempt] { records[try index(id)].history }

    func admission(_ id: UUID) throws -> (RehearsalApproval, Permit)? {
        let record = records[try index(id)]
        guard let approval = record.approval, let permit = record.permit else { return nil }
        return (approval, permit)
    }

    /// A separate explicit decision, only while paused and with no pending attempt.
    /// A permit never enables the schedule or refreshes its own expiry.
    mutating func issue(_ approval: RehearsalApproval, at now: Date, expires: Date) throws -> Permit {
        let i = try index(approval.id), record = records[i]
        let permit = Permit(id: UUID(), issued: now, expires: expires)
        guard record.paused, record.approval == approval, record.permit == nil, permit.valid,
              record.history.last?.open != true, try Self.minute(now) >= record.observedThrough
        else { throw Failure.unauthorized }
        var next = records
        next[i].permit = permit
        next[i].observedThrough = try Self.minute(now)
        let snapshot = self
        try persist(next, beforePublish: { try snapshot.verify(approval) })
        return permit
    }

    /// Only between attempts. In flight: cancel through the worker, wait for exit, then revoke.
    mutating func revoke(_ permit: Permit, id: UUID, at now: Date) throws {
        let i = try index(id)
        guard records[i].permit == permit else { throw Failure.unauthorized }
        guard records[i].history.last?.open != true else { throw Failure.unresolved }
        try clearPermit(index: i, at: now)
    }

    private mutating func clearPermit(index i: Int, at now: Date) throws {
        var next = records
        next[i].permit = nil
        next[i].paused = true
        next[i].observedThrough = max(records[i].observedThrough, try Self.minute(now))
        guard next[i].valid else { throw Failure.invalid }
        try persist(next)
    }

    /// Rehearsal only: an external owner must first establish that the worker and child
    /// can no longer act. Neither wall time nor the missing exit constitutes that proof.
    mutating func acknowledgeUnknown(_ reviewed: Attempt, confirmedStopped: Bool, at now: Date) throws {
        let i = try index(reviewed.claim.scheduleID), record = records[i]
        let minute = try Self.minute(now)
        guard confirmedStopped, record.approval != nil, reviewed.open, record.history.last == reviewed,
              minute >= record.observedThrough else { throw Failure.invalid }
        var next = records
        next[i].history[record.history.count - 1].acknowledged = now
        next[i].paused = true
        next[i].permit = nil
        next[i].observedThrough = minute
        guard next[i].valid else { throw Failure.invalid }
        try persist(next)
    }

    func monitor(_ id: UUID, at now: Date) throws -> NativeRunSnapshot {
        let record = records[try index(id)]
        guard let approval = record.approval else { throw Failure.invalid }
        return NativeRunSnapshot(revision: approval.revision, paused: record.paused,
                                 expires: record.permit?.expires, currentPermit: record.permit?.includes(now) == true, sampled: now,
                                 clockBehind: try Self.minute(now) < record.observedThrough,
                                 attempts: record.history.reversed().map(NativeRunSnapshot.Row.init))
    }

    mutating func setPaused(_ paused: Bool, id: UUID, at now: Date) throws {
        let i = try index(id)
        var next = records
        if !paused {
            if let permit = records[i].permit { try check(permit, index: i, at: now) }
            if records[i].history.last?.open == true { throw Failure.unresolved }
            if records[i].approval != nil && records[i].permit == nil { throw Failure.unauthorized }
        }
        next[i].paused = paused
        next[i].observedThrough = max(records[i].observedThrough, try Self.minute(now))
        let snapshot = self
        try persist(next, beforePublish: {
            if !paused, let approval = next[i].approval { try snapshot.verify(approval) }
        })
    }

    private mutating func check(_ permit: Permit, index i: Int, at now: Date) throws {
        if now >= permit.expires {
            // Latch expiry observed by a matching resume or dispatch request. Read-only
            // snapshots do not advance time or make authorization decisions.
            // The attempt keeps its admission stamp. A concurrent worker must not
            // overwrite this newer snapshot from an old handle.
            let open = records[i].history.last?.open == true
            try clearPermit(index: i, at: now)
            throw open ? Failure.unresolved : Failure.unauthorized
        }
        guard permit.includes(now) else { throw Failure.unauthorized }
    }

    /// Sample the current minute only. A claim is returned only after durable publication.
    /// Reload on conflict. An interrupted publication is never permission to retry a run.
    mutating func tick(_ id: UUID, at now: Date, approval: RehearsalApproval? = nil,
                       permit: Permit? = nil, beforePublish: () throws -> Void = {}, afterRename: () -> Void = {}) throws -> Claim? {
        let i = try index(id), record = records[i], minute = try Self.minute(now)
        guard record.approval == approval else { throw Failure.invalid }
        if let permit, permit == record.permit { try check(permit, index: i, at: now) }
        if record.history.last?.open == true { throw Failure.unresolved }
        guard !record.paused else { return nil }
        guard permit == record.permit, (approval == nil) == (permit == nil) else { throw Failure.unauthorized }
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
        next[i].history.append(Attempt(claim: claim, permit: permit, claimedAt: now))
        let snapshot = self
        try persist(next, beforePublish: {
            try beforePublish()
            if let approval { try snapshot.verify(approval) }
        }, afterRename: afterRename)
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
              last.claim == claim, last.open else { throw Failure.invalid }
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
            attempt.stopTime = now
        }
    }

    mutating func finish(_ claim: Claim, outcome: Outcome, at now: Date, approval: RehearsalApproval? = nil) throws {
        try change(claim, at: now, approval: approval) { attempt in
            attempt.outcome = outcome
            attempt.finished = now
        }
    }
}
