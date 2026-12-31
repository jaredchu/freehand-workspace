import Foundation

/// Fictional observations for --demo. No scheduler client, storage or real actions.
struct ScheduleDemo {
    enum Source: String, CaseIterable {
        case sample = "Sample data", stale = "Stale snapshot"
        case unavailable = "CLI unavailable", incompatible = "Incompatible CLI"
    }

    enum Filter: String, CaseIterable {
        case all = "All", attention = "Needs attention", running = "Running", paused = "Paused"

        func includes(_ job: Job) -> Bool {
            switch self {
            case .all: return true
            case .attention: return job.drift || job.timer.partial || job.timer == .unknown || job.status.needsAttention
            case .running: return job.status == .running
            case .paused: return job.timer == .paused
            }
        }
    }

    enum Status: String {
        case running = "Running", failed = "Failed", succeeded = "Succeeded"
        case missed = "Missed", noAttempt = "No attempt", interrupted = "Interrupted", uncertain = "Uncertain"

        var needsAttention: Bool {
            switch self {
            case .running, .noAttempt, .succeeded: return false
            case .failed, .missed, .interrupted, .uncertain: return true
            }
        }
    }

    enum TimerState: String, Sendable {
        case active = "Enabled · loaded", paused = "Disabled · unloaded"
        case stillLoaded = "Disabled · loaded", notLoaded = "Enabled · unloaded"

        case pending = "Checking…", unknown = "Unverified"

        var partial: Bool { self == .stillLoaded || self == .notLoaded }
    }

    enum Action: String, Sendable {
        case pause = "Pause", resume = "Resume"
        var target: TimerState { self == .pause ? .paused : .active }
    }

    struct Review: Sendable {
        let id = UUID()
        let jobID: Job.ID
        let action: Action
        let deadline: ContinuousClock.Instant
    }

    enum Scenario: String, CaseIterable, Sendable {
        case normal = "Normal", partial = "Incomplete change", lost = "Lost reply"
    }

    enum Reply: Sendable {
        case verified(TimerState), partial(TimerState), refused, unverified
    }

    // One disposable session per review. Only the test target has a Python adapter.
    protocol Session: Sendable {
        var id: UUID { get }
        func apply(_ scenario: Scenario) async -> Reply
        func read() async -> TimerState?
    }
    typealias Prepare = @MainActor (Review) async throws -> any Session

    actor SampleSession: Session {
        let id: UUID
        private let action: Action
        private var observed: TimerState?

        init(_ review: Review) {
            id = review.id
            action = review.action
        }

        func apply(_ scenario: Scenario) async -> Reply {
            guard observed == nil else { return .refused }
            let mixed: TimerState = action == .pause ? .stillLoaded : .notLoaded
            observed = scenario == .partial ? mixed : action.target
            try? await Task.sleep(for: .milliseconds(500))
            switch scenario {
            case .normal: return .verified(action.target)
            case .partial: return .partial(mixed)
            case .lost: return .unverified
            }
        }

        func read() -> TimerState? { observed }
    }

    struct Event {
        let time: String
        let title: String
        let detail: String

        init(_ time: String, _ title: String, _ detail: String) {
            self.time = time
            self.title = title
            self.detail = detail
        }
    }

    struct Job: Identifiable {
        let id: String
        let name: String
        let project: String?
        let kind: String
        let slot: String
        let status: Status
        var timer = TimerState.active
        var catchUpMinutes = 10
        var drift = false
        var previous: String?
        var events: [Event] = []
        let explanation: String

        var projectName: String { project ?? "Unassigned" }
        var hasAttempt: Bool { status != .missed && status != .noAttempt }
        var cadence: String { "Daily \(slot) ICT" }
        var timerLabel: String {
            switch timer {
            case .active: return "Enabled"
            case .paused: return "Paused"
            case .stillLoaded, .notLoaded: return "Partial"
            case .pending, .unknown: return timer.rawValue
            }
        }
        var nextSlot: String { "13 May · \(slot) ICT" }
        var next: String {
            if timer != .active && timer != .paused { return "Unknown" }
            return timer == .paused ? "Suppressed" : nextSlot
        }
        var action: Action { timer == .paused ? .resume : .pause }
        var summary: String {
            "\(name), \(projectName), \(kind), \(cadence), \(status.rawValue), \(timerLabel)" + (drift ? ", configuration drift" : "")
        }
    }

    let project: String?
    private(set) var second = 3
    private(set) var source = Source.sample
    private(set) var filter = Filter.all
    private var timers: [Job.ID: TimerState] = [:]
    private(set) var review: Review?
    private var requests: [Job.ID: UUID] = [:]
    private var uncertain: [Job.ID: any Session] = [:]
    private var notices: [Job.ID: String] = [:]
    var feedback: String? { selection.flatMap { notices[$0] } }
    var changing: Bool { !requests.isEmpty }
    var canCheck: Bool { selection.map { uncertain[$0] != nil && requests[$0] == nil } ?? false }
    var selection: Job.ID? {
        didSet {
            if selection != oldValue { cancelReview() }
        }
    }
    var playing = false
    var background = false

    mutating func overview() {
        choose(.all)
        selection = nil
    }

    mutating func leaveSchedules() {
        if !background { playing = false }
        cancelReview()
    }

    init(project: String?) {
        self.project = project
        selection = jobs.first?.id
    }

    var clock: String { String(format: "09:00:%02d", second) }
    var finished: Bool { second == 11 }
    var jobs: [Job] {
        guard source == .sample else { return [] }
        return samples.filter { project == nil || $0.project == project }.map { sample in
            var job = sample
            job.timer = timers[job.id] ?? sample.timer
            return job
        }
    }
    var selected: Job? { jobs.first { $0.id == selection } }
    var matches: [Job] { jobs.filter(filter.includes) }
    // Keep the selected row visible without changing the filter counts.
    var rows: [Job] {
        jobs.filter { $0.id == selection || filter.includes($0) }
    }

    mutating func choose(_ newFilter: Filter) {
        cancelReview()
        filter = newFilter
        selection = matches.first?.id
    }

    mutating func simulate(_ newSource: Source) {
        playing = false
        cancelReview()
        source = newSource
    }

    mutating func advance() {
        guard source == .sample, !finished else { return }
        second += 1
        if finished { playing = false }
    }

    mutating func reset() {
        playing = false
        second = 3
        timers.removeAll()
        notices.removeAll()
        uncertain.removeAll()
        requests.removeAll()
        cancelReview()
    }

    // Fixed daily ICT fixtures. Match the inclusive buffer in local_script.in_window,
    // not a general-purpose calendar or a substitute for the engine's own checks.
    static func protectedWindow(now: Int, slot: Int, grace: Int) -> Bool {
        let buffer = 120
        let day = 86_400
        let elapsed = (now - slot + day) % day
        return elapsed <= grace + buffer || elapsed >= day - buffer
    }

    func blocker(for job: Job) -> String? {
        guard source == .sample else { return "A fresh sample is required." }
        if job.drift { return "Configuration drift. Resolve the mismatch first." }
        if job.timer == .pending { return "Waiting for the timer. No repeat requests." }
        if job.timer == .unknown { return "Check the current timer state before making another change." }
        if job.timer.partial { return "Incomplete change. No retry. Reset the demo to restore the original sample." }
        if job.status == .running { return "Busy. Wait for this run to finish. Pause does not stop a run." }
        if job.status == .uncertain { return "Cannot verify that the runner is idle." }
        let time = job.slot.split(separator: ":", omittingEmptySubsequences: false)
        guard time.count == 2, let hour = Int(time[0]), (0...23).contains(hour),
              let minute = Int(time[1]), (0...59).contains(minute) else { return "Schedule time unavailable." }
        if Self.protectedWindow(now: 9 * 3600 + second, slot: hour * 3600 + minute * 60,
                                grace: job.catchUpMinutes * 60) {
            return "Too close to the \(job.slot) slot. Changes are blocked from 2 minutes before it through "
                + "2 minutes after the \(job.catchUpMinutes)-minute catch-up window. Resuming could run it immediately."
        }
        return nil
    }

    mutating func beginReview(for id: Job.ID, now: ContinuousClock.Instant = .now) {
        guard review == nil, let job = selected, job.id == id, blocker(for: job) == nil else { return }
        notices[id] = nil
        review = Review(jobID: id, action: job.action, deadline: now.advanced(by: .seconds(60)))
    }

    mutating func cancelReview() {
        review = nil
    }

    mutating func expireReview(_ id: UUID, now: ContinuousClock.Instant = .now) {
        guard let review, review.id == id, now >= review.deadline else { return }
        cancelReview()
        notices[review.jobID] = "Review expired. Check the timer again."
    }

    private mutating func takeReview(_ id: UUID, now: ContinuousClock.Instant = .now) -> Review? {
        expireReview(id, now: now)
        guard let review, review.id == id else { return nil }
        cancelReview()
        guard let job = selected, job.id == review.jobID, review.action == job.action,
              blocker(for: job) == nil else {
            notices[review.jobID] = "Timer changed or unavailable. Nothing applied."
            return nil
        }
        return review
    }

    mutating func start(_ session: any Session, now: ContinuousClock.Instant = .now) -> Review? {
        guard let request = takeReview(session.id, now: now) else { return nil }
        requests[request.jobID] = request.id
        timers[request.jobID] = .pending
        notices[request.jobID] = request.action == .pause ? "Pausing timer…" : "Resuming timer…"
        return request
    }

    // Apply only to the original row. A source/filter switch must not lose an
    // in-flight result, and a reset or late reply must not replace newer state.
    mutating func finish(_ request: Review, session: any Session, reply: Reply) {
        let job = request.jobID
        guard requests[job] == request.id, session.id == request.id else { return }
        requests[job] = nil
        switch reply {
        case .verified(let state) where state == request.action.target:
            timers[job] = state
            notices[job] = "Verified: \(state.rawValue)."
        case .partial(let state) where state == (request.action == .pause ? .stillLoaded : .notLoaded):
            timers[job] = state
            notices[job] = "Partial: \(state.rawValue)."
        default:
            timers[job] = .unknown
            uncertain[job] = session
            notices[job] = "Unverified. The timer may have changed. No retry."
        }
    }

    struct Check {
        let id = UUID()
        let job: Job.ID
        let session: any Session
    }

    mutating func startCheck(for job: Job.ID) -> Check? {
        guard selected?.id == job, canCheck, let session = uncertain[job] else { return nil }
        let check = Check(job: job, session: session)
        requests[job] = check.id
        timers[job] = .pending
        notices[job] = "Checking current state…"
        return check
    }

    mutating func finishCheck(_ check: Check, state: TimerState?) {
        let job = check.job
        guard requests[job] == check.id else { return }
        requests[job] = nil
        guard let state, state != .pending, state != .unknown else {
            timers[job] = .unknown
            notices[job] = "Still unverified. Check again or reset the demo."
            return
        }
        timers[job] = state
        uncertain[job] = nil
        notices[job] = "Current state: \(state.rawValue). Previous outcome unknown."
    }

    private var samples: [Job] {
        var copy = [Event("09:00:00", "Script started", "Checked a manifest of 12 objects."),
                    Event("09:00:03", "Copying objects", "4 of 12 copied.")]
        if second >= 6 { copy.append(Event("09:00:06", "Copying objects", "8 of 12 copied.")) }
        if second >= 9 { copy.append(Event("09:00:09", "Exit 23", "Partial transfer. The destination rejected an object.")) }

        var brief = [Event("09:00:00", "Slot claimed", "Prepared two document snapshots."),
                     Event("09:00:01", "Session started", "One matching Freehand session.")]
        if second >= 5 { brief.append(Event("09:00:05", "Reader completed", "Two excerpts returned.")) }
        if second >= 8 { brief.append(Event("09:00:08", "Freehand", "Only one of the notes mentions a rollout date.")) }
        if finished { brief.append(Event("09:00:11", "Session completed", "Response saved. Delivery unverified.")) }

        return [
            Job(id: "mirror", name: "Mirror assets", project: "Harbor", kind: "Script", slot: "09:00",
                status: second >= 9 ? .failed : .running, previous: "11 May · Succeeded · 12 objects verified", events: copy,
                explanation: second >= 9 ? "Only eight copies are confirmed. Check the destination before retrying."
                    : "The last count is confirmed progress, not a final result."),
            Job(id: "brief", name: "Morning brief", project: "Orchard", kind: "AI agent", slot: "09:00",
                status: finished ? .succeeded : .running, previous: "11 May · Succeeded · delivery unverified", events: brief,
                explanation: finished ? "A saved response does not prove delivery." : "The session is still working."),
            Job(id: "index", name: "Rebuild index", project: "Harbor", kind: "AI agent", slot: "08:30", status: .failed,
                events: [Event("08:30:00", "Slot claimed", "Checking required documents."),
                         Event("08:30:01", "Input missing", "Validation failed before session creation.")],
                explanation: "No session was created. Review the required document list."),
            Job(id: "ping", name: "Endpoint check", project: "Harbor", kind: "Script", slot: "08:00", status: .missed,
                previous: "11 May · 08:00 · Succeeded",
                events: [Event("08:00:00", "Expected slot", "Enabled throughout the grace period."),
                         Event("08:10:00", "Window closed", "Complete history shows no scheduled attempt.")],
                explanation: "No attempt today. The last success belongs to yesterday."),
            Job(id: "archive", name: "Gallery archive", project: "Orchard", kind: "Local timer", slot: "07:00",
                status: .noAttempt, timer: .paused, drift: true,
                explanation: "The timer differs from its registration. No verified attempt history is available."),
            Job(id: "scan", name: "Scan references", project: "Orchard", kind: "Script", slot: "08:15", status: .uncertain,
                events: [Event("08:15:00", "Script started", "Last recorded as running. No fresh activity or final result.")],
                explanation: "There is not enough evidence to say the script is still running."),
            Job(id: "catalog", name: "Catalog export", project: "Orchard", kind: "Script", slot: "07:30", status: .succeeded,
                events: [Event("07:30:00", "Script started", "Scheduled export."),
                         Event("07:30:09", "Exit 0", "The script completed without an error.")],
                explanation: "Delivery unverified. Exit 0 does not confirm receipt."),
            Job(id: "snapshot", name: "Snapshot report", project: nil, kind: "Local timer", slot: "06:00",
                status: .noAttempt, timer: .paused, explanation: "No execution ledger. No attempt recorded in this sample."),
            Job(id: "digest", name: "Draft digest", project: nil, kind: "AI agent", slot: "08:55",
                status: .noAttempt, timer: .paused,
                explanation: "Paused at the scheduled time. No slot claimed in this sample."),
            Job(id: "sync", name: "Sync previews", project: "Harbor", kind: "Script", slot: "06:30", status: .interrupted,
                events: [Event("06:30:00", "Script started", "Prepared preview files."),
                         Event("06:31:12", "Interrupted", "Stopped during upload.")],
                explanation: "Final destination state unknown. No automatic retry.")
        ]
    }
}
