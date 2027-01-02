import Foundation
import FreehandCore

/// CLI requests are *not* authorization. Never pass a password on argv, stdin or the environment.
enum NativeScheduleCLI {
    enum Issue: String, Error { case usage, invalidProposal, invalidProject, staleOrMissing, unavailable, keyUnavailable, libraryFull, cancelled, uncertain }
    enum Request {
        case preview(NativePlan)
        case create(NativePlan)
        case update(UUID, Int, NativePlan)
        case list
        case inspect(UUID)

        var writes: Bool {
            switch self { case .create, .update: return true; default: return false }
        }
    }

    static let limit = 128 * 1024
    static let usage = """
    schedules preview --stdin | create --stdin | update UUID REVISION --stdin | list | inspect UUID
    One JSON object of strings. Required: name, project (absolute), time (HH:mm), zone.
    Optional: kind (agent or script), weekdays (Mon,Tue,...; default daily), access (none or read), timeout (seconds).
    Agent: model, prompt, optional effort. Script: executable, optional arguments (one per line).
    Script only: graceMinutes (0–60, default 10; 0 means under a minute), jobID (sets SCHEDULED_JOB and SCHEDULED_SLOT).
    Preview is offline. Other commands require approval in a local window. Disabled drafts only.
    """

    static func parse(_ args: [String], input: () throws -> Data) throws -> Request {
        if args == ["list"] { return .list }
        if args.count == 2, args[0] == "inspect", let id = UUID(uuidString: args[1]) { return .inspect(id) }
        if args == ["preview", "--stdin"] { return .preview(try proposal(input())) }
        if args == ["create", "--stdin"] { return .create(try proposal(input())) }
        if args.count == 4, args[0] == "update", args[3] == "--stdin", let id = UUID(uuidString: args[1]),
           let revision = Int(args[2]), revision > 0, revision < Int.max, String(revision) == args[2] {
            return .update(id, revision, try proposal(input()))
        }
        throw Issue.usage
    }

    private static func proposal(_ data: Data) throws -> NativePlan {
        guard data.count <= limit, String(data: data, encoding: .utf8) != nil,
              var values = try? JSONDecoder().decode([String: String].self, from: data) else { throw Issue.invalidProposal }
        func take(_ key: String, _ fallback: String = "") -> String { values.removeValue(forKey: key) ?? fallback }
        let days = take("weekdays", NativeSchedule.days.joined(separator: ",")).components(separatedBy: ",")
        var plan = NativePlan(name: take("name"), project: take("project"), weekdays: Set(days), time: take("time"),
                              zone: take("zone"), timeout: take("timeout", "120"))
        switch take("access", "none") {
        case "none": break
        case "read": plan.access = .read
        default: throw Issue.invalidProposal
        }
        switch take("kind", "agent") {
        case "agent":
            plan.model = take("model"); plan.prompt = take("prompt"); plan.effort = take("effort", "medium")
        case "script":
            plan.kind = .script; plan.executable = take("executable"); plan.arguments = take("arguments")
            plan.graceMinutes = values.removeValue(forKey: "graceMinutes")
            plan.jobID = values.removeValue(forKey: "jobID")
        default: throw Issue.invalidProposal
        }
        guard values.isEmpty, plan.weekdays.count == days.count, plan.problem == nil else { throw Issue.invalidProposal }
        return plan.effective
    }

    /// Deliberate allowlist for the caller. Never encode a plan or a store into the response.
    struct Metadata: Encodable {
        let id: UUID
        let revision: Int
        let kind: String
        let name: String
        let cadence: String
        let disabled = true

        init(_ item: NativeDraft) {
            id = item.id; revision = item.revision; kind = item.plan.kind.rawValue
            name = item.plan.name; cadence = item.plan.cadence
        }
    }

    enum Decision {
        case save(NativeReview, previous: NativeDraft?)
        case share([Metadata])

        func approve(in library: NativeDraftStore) throws -> Data {
            switch self {
            case .save(let review, _):
                let receipt = try JSONEncoder().encode([Metadata(review.draft)])
                _ = try library.saving(review)
                return receipt
            case .share(let items): return try JSONEncoder().encode(items)
            }
        }
    }

    static func prepare(_ request: Request, in library: NativeDraftStore, projects: [String], now: Date) throws -> Decision {
        let items = library.drafts
        func review(_ plan: NativePlan, previous: NativeDraft?) throws -> Decision {
            guard previous?.plan != plan else { throw Issue.staleOrMissing }
            guard let review = NativeReview(plan, editing: previous, projects: projects, now: now) else { throw Issue.invalidProject }
            return .save(review, previous: previous)
        }
        switch request {
        case .preview: throw Issue.usage
        case .create(let plan): return try review(plan, previous: nil)
        case .update(let id, let revision, let plan):
            guard let old = items.first(where: { $0.id == id }), old.revision == revision else { throw Issue.staleOrMissing }
            return try review(plan, previous: old)
        case .list: return .share(items.map(Metadata.init))
        case .inspect(let id):
            guard let item = items.first(where: { $0.id == id }) else { throw Issue.staleOrMissing }
            return .share([Metadata(item)])
        }
    }

    static func preview(_ plan: NativePlan, now: Date) throws -> Data {
        guard let calendar = NativeSchedule(weekdays: plan.weekdays, at: plan.time, zone: plan.zone) else { throw Issue.invalidProposal }
        let dates = calendar.nextThree(after: now).map { $0.ISO8601Format() }
        guard dates.count == 3 else { throw Issue.invalidProposal }
        return try JSONSerialization.data(withJSONObject: ["previewUTC": dates, "saved": false, "projectChecked": false])
    }

    private static func stdinData() throws -> Data {
        guard isatty(STDIN_FILENO) == 0 else { throw Issue.usage }
        var data = Data()
        while data.count <= limit {
            guard let chunk = try FileHandle.standardInput.read(upToCount: min(8192, limit + 1 - data.count)), !chunk.isEmpty else { return data }
            data.append(chunk)
        }
        throw Issue.invalidProposal
    }

    static func issue(for error: Error) -> Issue {
        switch error {
        case let issue as Issue: return issue
        case NativeDraftAccess.keyUnavailable: return .keyUnavailable
        case NativeDraftStore.Failure.conflict: return .staleOrMissing
        case NativeDraftStore.Failure.size: return .libraryFull
        case NativeDraftStore.Failure.uncertain: return .uncertain
        default: return .unavailable
        }
    }

    static func finish(_ result: Result<Data, Issue>) -> Never {
        switch result {
        case .success(let data): FileHandle.standardOutput.write(data + Data([10])); exit(0)
        case .failure(let issue):
            FileHandle.standardError.write(Data("{\"error\":\"\(issue.rawValue)\"}\n".utf8))
            exit(issue == .cancelled ? 2 : 1)
        }
    }

    @MainActor static func run(_ args: [String]) {
        if args == ["--help"] { print(usage); return }
        do {
            let request = try parse(args, input: stdinData)
            if case .preview(let plan) = request { finish(.success(try preview(plan, now: Date()))) }
            ScheduleApprovalApp.run(request)
        } catch let issue as Issue { finish(.failure(issue)) }
        catch { finish(.failure(.unavailable)) }
    }
}
