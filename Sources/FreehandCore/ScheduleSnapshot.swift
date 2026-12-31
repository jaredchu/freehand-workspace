import Foundation

/// Version 1 of the schedule metadata projection. No I/O, commands or automatic refresh.
public struct ScheduleSnapshot: Sendable {
    public enum Failure: Error { case unavailable, incompatible, invalid, stale }
    public enum Timer: Sendable { case paused, enabled, conflicting, unknown, draft }
    public enum Kind: String, Decodable, Sendable {
        case scheduler, script, draft
        case localTimer = "local-timer"
    }
    public enum Configuration: String, Decodable, Sendable { case matched, drift, unknown }
    public enum History: String, Decodable, Sendable { case recorded, noRecord, held, published, noReceipt, unknown }
    public enum Result: String, Decodable, Sendable {
        case succeeded, failed, interrupted
        // A running ledger row has no fresh process evidence.
        case uncertain = "running"
    }

    public struct Event: Decodable, Sendable {
        public enum Stage: String, Sendable, Decodable {
            case scriptVerified, scriptSpawned, promptRead, sessionCreated, promptSent, firstTool, firstText
        }
        public let stage: Stage
        public let at: Int
    }

    /// Sampled Python parent, not the child, ACP service or authoritative attempt outcome.
    public enum Runner: String, Decodable, Sendable { case present, suspended, gone }

    public enum Pin: String, Decodable, Sendable { case plist, config, script }
    public enum Reason: String, Decodable, Sendable {
        case late, timeout, scriptPin, promptPin, helperPin, missingSource, invalidInput, cursor

        var kind: Kind {
            switch self {
            case .late, .timeout, .scriptPin: return .script
            case .promptPin, .helperPin, .missingSource, .invalidInput, .cursor: return .scheduler
            }
        }
    }

    public struct Attempt: Decodable, Sendable {
        public let runner: Runner?
        public let slot, started: Int
        public let finished: Int?
        public let status: Result
        public let reason: Reason?
        public let exitCode: Int?
        public let sessionRecorded: Bool?
        public let events: [Event]?

        fileprivate func valid(at time: Int, kind: Kind) -> Bool {
            if let reason, status != .failed || reason.kind != kind { return false }
            if let exitCode, status != .failed || kind != .script || reason != nil || !(1...255).contains(exitCode) {
                return false
            }
            if runner != nil && (status != .uncertain || events?.isEmpty != false) { return false }
            if let events {
                let names = events.map(\.stage)
                let allowed: [[Event.Stage]] = kind == .script ? [[.scriptVerified, .scriptSpawned]] : [
                    [.promptRead, .sessionCreated, .promptSent, .firstTool, .firstText],
                    [.promptRead, .sessionCreated, .promptSent, .firstText, .firstTool]
                ]
                let times = [started] + events.map(\.at) + [finished ?? time]
                guard events.count <= 5, allowed.contains(where: { $0.starts(with: names) }),
                      !names.contains(.sessionCreated) || sessionRecorded == true,
                      times == times.sorted() else { return false }
            }
            return slot >= 0 && slot <= started && started <= (finished ?? time) && (finished ?? time) <= time
                && (status == .uncertain) == (finished == nil)
        }
    }

    public struct Job: Decodable, Identifiable, Sendable {
        public let id: String
        public let kind: Kind
        public let timezone, at: String
        public let weekdays: [Int]
        public let graceMinutes: Int
        public let nominal, nextNominal: Int?
        public let loaded, disabled, pathMatches: Bool?
        public let configuration: Configuration
        public let mismatch: Pin?
        public let history: History
        public let latest: Attempt?
        public let previous: [Attempt]?

        public var timer: Timer {
            guard kind != .draft else { return .draft }
            guard let loaded, let disabled else { return .unknown }
            if !loaded && disabled { return .paused }
            if loaded && !disabled {
                guard let pathMatches else { return .unknown }
                return pathMatches ? .enabled : .conflicting
            }
            return .conflicting
        }

        /// Absent evidence never means a missed run, even after the grace window.
        public var nominalResult: Result? {
            guard let latest, latest.slot == nominal else { return nil }
            return latest.status
        }

        fileprivate func valid(at time: Int) -> Bool {
            guard id.wholeMatch(of: #/[a-z0-9][a-z0-9-]{0,63}/#) != nil,
                  at.wholeMatch(of: #/(?:[01][0-9]|2[0-3]):[0-5][0-9]/#) != nil,
                  timezone.utf8.count <= 256,
                  timezone.wholeMatch(of: #/[A-Za-z][A-Za-z0-9_+-]{0,63}(?:\/[A-Za-z0-9_+-]{1,64}){0,3}/#) != nil,
                  TimeZone(identifier: timezone) != nil,
                  !weekdays.isEmpty, weekdays == Array(Set(weekdays)).sorted(),
                  weekdays.allSatisfy((0...6).contains),
                  nominal.map({ (0...time).contains($0) }) ?? true,
                  nextNominal.map({ $0 > time && $0 <= 253402300799 }) ?? true else { return false }
            if let mismatch {
                guard configuration == .drift, mismatch != .script || kind == .script,
                      mismatch != .config || kind != .localTimer else { return false }
            }
            if let previous {
                guard let latest, previous.count <= 3 else { return false }
                var last = latest.started, seen: Set<Int> = [latest.slot]
                for attempt in previous {
                    guard attempt.valid(at: time, kind: kind), attempt.started <= last,
                          seen.insert(attempt.slot).inserted, attempt.events == nil,
                          attempt.reason == nil, attempt.exitCode == nil, attempt.runner == nil, attempt.sessionRecorded == nil else { return false }
                    last = attempt.started
                }
            }
            if kind == .draft {
                return graceMinutes == 0 && loaded == nil && disabled == nil && pathMatches == nil
                    && nominal == nil && nextNominal == nil && configuration == .unknown && history == .unknown && latest == nil
            }
            guard (1...1440).contains(graceMinutes), pathMatches == nil || loaded == true else { return false }
            if latest?.sessionRecorded != nil && kind != .scheduler { return false }
            if configuration != .matched { return history == .unknown && latest == nil }
            switch history {
            case .recorded: return kind != .localTimer && latest?.valid(at: time, kind: kind) == true
            case .noRecord: return kind != .localTimer && latest == nil
            case .published, .held, .noReceipt: return kind == .localTimer && nominal != nil && latest == nil
            case .unknown: return latest == nil
            }
        }
    }

    private struct Header: Decodable { let schema: Int }
    private struct Payload: Decodable { let observed: Int; let jobs: [Job] }
    public let observed: Int
    public let jobs: [Job]

    // Require callers to distinguish a failed capture from a genuinely empty registry.
    public static func read(_ data: Data?, now: Date) throws -> Self {
        guard let data, !data.isEmpty else { throw Failure.unavailable }
        guard data.count <= 128 * 1024 else { throw Failure.invalid }
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(Header.self, from: data) else { throw Failure.invalid }
        guard header.schema == 1 else { throw Failure.incompatible }
        guard let payload = try? decoder.decode(Payload.self, from: data) else { throw Failure.invalid }
        let (observed, jobs) = (payload.observed, payload.jobs)
        guard (0...253402300799).contains(observed), jobs.count <= 64,
              Set(jobs.map(\.id)).count == jobs.count, jobs.allSatisfy({ $0.valid(at: observed) }) else {
            throw Failure.invalid
        }
        let age = now.timeIntervalSince1970 - Double(observed)
        let ttl = jobs.contains { $0.latest?.runner != nil } ? 15.0 : 60.0
        guard (0...ttl).contains(age) else { throw Failure.stale }
        return Self(observed: observed, jobs: jobs)
    }
}
