import CryptoKit
import Foundation
import Observation
import ScheduleBridge

/// Proposals only. There is no enabled state, launch label, file handle or command input.
struct ScheduleDraft: Identifiable, Equatable, Codable {
    enum Kind: String, CaseIterable, Codable { case agent = "AI agent", script = "Script" }
    enum Assistance: String, CaseIterable, Codable { case requested = "On demand", failure = "On failure" }
    enum Script: String, CaseIterable, Codable {
        case catalog, ping, mirror, scan, sync
        var file: String { "Samples/\(rawValue).sh" }
        var source: String { "echo \"Demo: \(rawValue)\"\n" }
        var digest: String { SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined() }
    }
    static let projects = ["Harbor", "Orchard"]
    static let days = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
    static let zones = ["Asia/Ho_Chi_Minh", "Etc/UTC", "Asia/Tokyo", "Asia/Kolkata", "Europe/London",
                        "Europe/Berlin", "America/New_York", "America/Los_Angeles", "Australia/Sydney"]
    static let efforts = ["none", "low", "medium", "high", "xhigh", "max"]
    static let documents = ["README.md", "context.md"]
    static let demoDate = Date(timeIntervalSince1970: 1_778_551_200) // 12 May 2026, 09:00 ICT

    var id = ""
    var name = ""
    var project = "Harbor"
    var kind = Kind.agent
    var weekdays = Set(days)
    var at = "08:00"
    var zone = zones[0]
    var grace = "10"
    var timeout = "120"
    var assistance = Assistance.requested
    var prompt = ""
    var model = "gpt-6-astra"
    var effort = "low"
    var reads: Set<String> = ["README.md"]
    var script = Script.catalog

    var cadence: String {
        let days = weekdays == Set(Self.days) ? "Daily" : Self.days.filter(weekdays.contains).joined(separator: ", ")
        return "\(days) · \(at) · \(zone)"
    }
    var maxGrace: Int { kind == .script ? 60 : 1440 }
    var maxTimeout: Int { kind == .script ? 43_200 : 3600 }

    static func sample(_ job: ScheduleDemo.Job) -> Self? {
        guard let kind = Kind(rawValue: job.kind), !job.drift else { return nil }
        var draft = Self(id: job.id, name: job.name, project: job.projectName, kind: kind,
                         at: job.slot, grace: String(job.catchUpMinutes))
        if kind == .script {
            guard let script = Script(rawValue: job.id) else { return nil }
            draft.script = script
        } else {
            draft.prompt = "Review the sample documents for \(job.name) and summarize the findings."
        }
        return draft
    }

    private var validTime: Bool { at.range(of: #"\A(?:[01][0-9]|2[0-3]):[0-5][0-9]\z"#, options: .regularExpression) != nil }

    var effectivePrompt: String { Self.normalizedPrompt(prompt) }

    static func normalizedPrompt(_ prompt: String) -> String {
        prompt.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{1c}"..."\u{1f}")))
    }

    var errors: [String] {
        var result: [String] = []
        func number(_ text: String, max: Int) -> Bool {
            guard let value = Int(text) else { return false }
            return String(value) == text && (1...max).contains(value)
        }
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.count > 80 ||
            name.rangeOfCharacter(from: .controlCharacters) != nil { result.append("Enter a name of 1–80 characters.") }
        if id.range(of: #"\A[a-z0-9][a-z0-9-]{0,63}\z"#, options: .regularExpression) == nil {
            result.append("Use 1–64 lowercase letters, digits or hyphens for the ID. Start with a letter or digit.")
        }
        if !Self.projects.contains(project) { result.append("Choose a sample project.") }
        if weekdays.isEmpty || !weekdays.isSubset(of: Self.days) { result.append("Select at least one weekday.") }
        if !validTime { result.append("Use 24-hour time (HH:mm).") }
        if !Self.zones.contains(zone) || TimeZone(identifier: zone) == nil { result.append("Choose a supported time zone.") }
        if !number(grace, max: maxGrace) { result.append("Catch-up must be 1–\(maxGrace) minutes.") }
        if !number(timeout, max: maxTimeout) { result.append("Timeout must be 1–\(maxTimeout) seconds.") }
        if kind == .agent {
            if effectivePrompt.isEmpty || prompt.contains("\0") {
                result.append("Enter a prompt without null characters.")
            }
            if prompt.utf8.count > 65536 { result.append("Prompt exceeds 64 KiB.") }
            if model.range(of: #"\A[a-zA-Z0-9][a-zA-Z0-9._:/-]{0,127}\z"#, options: .regularExpression) == nil {
                result.append("Enter a valid model ID (up to 128 characters).")
            }
            if !Self.efforts.contains(effort) { result.append("Choose a reasoning effort.") }
            if reads.isEmpty || !reads.isSubset(of: Self.documents) { result.append("Select at least one sample document.") }
        }
        return result
    }

    /// Match the engine's nominal calendar: skip missing wall times and use the first fold only.
    func upcoming(after now: Date) -> [Date] {
        guard validTime, let hour = Int(at.prefix(2)), let minute = Int(at.suffix(2)),
              Self.zones.contains(zone), let zone = TimeZone(identifier: zone) else { return [] }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        var result: [Date] = []
        for offset in 0...35 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: now),
                  weekdays.contains(Self.days[(calendar.component(.weekday, from: day) + 5) % 7]) else { continue }
            var match = calendar.dateComponents([.year, .month, .day], from: day)
            match.hour = hour
            match.minute = minute
            match.second = 0
            let start = calendar.startOfDay(for: day).addingTimeInterval(-1)
            if let date = calendar.nextDate(after: start, matching: match, matchingPolicy: .strict,
                                            repeatedTimePolicy: .first), date > now {
                result.append(date)
                if result.count == 3 { break }
            }
        }
        return result
    }

    struct Field: Identifiable {
        let id: String
        let value: String
        init(_ title: String, _ value: String) { self.id = title; self.value = value }
    }

    var fields: [Field] {
        var rows = [Field("Name", name), Field("Job ID", id), Field("Project", project), Field("Type", kind.rawValue),
                    Field("Schedule", cadence), Field("Catch-up", "\(grace) min"), Field("Timeout", "\(timeout) sec"),
                    Field("AI assistance", assistance.rawValue + " · preference only")]
        switch kind {
        case .agent:
            rows += [Field("Model", model), Field("Effort", effort), Field("Prompt", effectivePrompt),
                     Field("Read only", Self.documents.filter(reads.contains).joined(separator: ", ")),
                     Field("Access", "No writes, shell, skills or memory")]
        case .script:
            rows += [Field("Sample script", script.file), Field("Sample text", script.source),
                     Field("Sample SHA-256", script.digest), Field("Access", "Execution not authorized. No local file verified or pinned.")]
        }
        return rows
    }
}

/// Owned by the sample window. Drafts never enter the timer inventory.
@Observable final class ScheduleDraftBook {
    struct Editor: Identifiable {
        let id = UUID()
        let previous: ScheduleDraft?
        let saved: Bool
        let initial: ScheduleDraft
        let origin: ScheduleConversation.Origin?

        init(previous: ScheduleDraft?, saved: Bool, initial: ScheduleDraft, origin: ScheduleConversation.Origin? = nil) {
            self.previous = previous
            self.saved = saved
            self.initial = initial
            self.origin = origin
        }

        var current: Bool { origin?.current ?? true }
        var revoked: Bool { origin?.revoked ?? false }
        func recheck() async -> Bool { await origin?.recheck() ?? !Task.isCancelled }
        func requiresDiscardConfirmation(_ value: ScheduleDraft) -> Bool { origin != nil || value != initial }
    }
    struct Review {
        let id = UUID()
        let clock: Date
        let editor: Editor
        let proposed: ScheduleDraft
        let slots: [Date]
        fileprivate init(editor: Editor, proposed: ScheduleDraft, slots: [Date], clock: Date) {
            self.clock = clock
            self.editor = editor
            self.proposed = proposed
            self.slots = slots
        }
        func oldValue(for field: ScheduleDraft.Field) -> String? {
            guard let old = editor.previous?.fields.first(where: { $0.id == field.id }) else { return nil }
            return old.value == field.value ? nil : old.value
        }
    }

    private(set) var drafts: [ScheduleDraft] = []
    let folder: String?
    private var store: ScheduleDraftStore?
    private var lockGeneration = UUID()
    var locked: Bool { folder != nil && store == nil }
    var persistent: Bool { store != nil }

    init(folder: String? = ScheduleDraftCheck.required ? ProcessInfo.processInfo.environment["WORKSPACE_PREVIEW_DRAFT_DIR"] : nil) {
        self.folder = folder
    }

    @MainActor func unlock(password: String, create: Bool) async throws {
        guard let folder, locked else { throw ScheduleDraftStore.Failure.unavailable }
        let generation = lockGeneration
        let library = try await Task.detached(priority: .userInitiated) {
            try ScheduleDraftStore.openLibrary(path: folder, password: password, create: create)
        }.value
        try Task.checkCancellation()
        guard generation == lockGeneration, locked else { throw ScheduleDraftStore.Failure.conflict }
        store = library
        drafts = library.drafts
    }

    func lock() {
        lockGeneration = UUID()
        store = nil
        drafts = []
    }

    func restore(_ draft: ScheduleDraft) -> Editor? {
        guard let prior = store?.previous(draft.id) else { return nil }
        return Editor(previous: draft, saved: true, initial: prior)
    }

    @MainActor func persist(_ review: Review, checked: ScheduleDraftCheck?,
                            engine: (Data) async throws -> Data = { try await ScheduleCapture.checkDraft($0) }) async throws {
        guard let store, errors(review.proposed, in: review.editor).isEmpty else {
            throw ScheduleDraftStore.Failure.conflict
        }
        let generation = lockGeneration
        let updated = try await store.saving(review, checked: checked, engine: engine)
        // Locking cannot roll back an approved write. Never repopulate a locked or reopened library.
        guard generation == lockGeneration else { throw ScheduleDraftStore.Failure.uncertain }
        self.store = updated
        drafts = updated.drafts
    }

    private let reserved = Set(ScheduleDemo(project: nil).jobs.map(\.id))

    func new(project: String?) -> Editor {
        Editor(previous: nil, saved: false, initial: ScheduleDraft(project: project ?? "Harbor"))
    }

    func edit(_ initial: ScheduleDraft) -> Editor {
        let saved = drafts.first { $0.id == initial.id }
        return Editor(previous: saved ?? initial, saved: saved != nil, initial: saved ?? initial)
    }

    func errors(_ draft: ScheduleDraft, in editor: Editor) -> [String] {
        guard !editor.revoked else { return [ScheduleConversation.Origin.warning] }
        var errors = draft.errors
        if let previous = editor.previous {
            if draft.id != previous.id || draft.kind != previous.kind { errors.append("Keep the original job ID and type.") }
            if previous.fields.map(\.value) == draft.fields.map(\.value) { errors.append("Make a change to review.") }
        } else if reserved.contains(draft.id) { errors.append("That ID belongs to a sample timer.") }
        if drafts.first(where: { $0.id == draft.id }) != (editor.saved ? editor.previous : nil) {
            errors.append(editor.previous == nil ? "Draft ID already used. Choose a different Job ID."
                          : "Draft changed. Reopen the current draft.")
        }
        return errors
    }

    func review(_ draft: ScheduleDraft, in editor: Editor, now: Date) -> Review? {
        guard editor.current else { return nil }
        return makeReview(draft, in: editor, now: now)
    }

    @MainActor func checkedReview(_ draft: ScheduleDraft, in editor: Editor, now: Date) async -> Review? {
        guard await editor.recheck() else { return nil }
        return makeReview(draft, in: editor, now: now)
    }

    private func makeReview(_ draft: ScheduleDraft, in editor: Editor, now: Date) -> Review? {
        guard errors(draft, in: editor).isEmpty else { return nil }
        let slots = draft.upcoming(after: now)
        guard slots.count == 3 else { return nil }
        // Discard hidden inputs (e.g. a prompt entered before switching to Script).
        var proposed = draft
        if draft.kind == .script {
            proposed.prompt = ""
            proposed.reads = []
            proposed.model = ""
            proposed.effort = ""
        } else {
            proposed.prompt = draft.effectivePrompt
            proposed.script = .catalog
        }
        return Review(editor: editor, proposed: proposed, slots: slots, clock: now)
    }

    func save(_ review: Review) -> Bool {
        guard review.editor.current else { return false }
        return saveInMemory(review)
    }

    @MainActor func checkedSave(_ review: Review) async -> Bool {
        guard await review.editor.recheck() else { return false }
        return saveInMemory(review)
    }

    private func saveInMemory(_ review: Review) -> Bool {
        let proposal = review.proposed
        guard folder == nil, errors(proposal, in: review.editor).isEmpty else { return false }
        if let index = drafts.firstIndex(where: { $0.id == proposal.id }) { drafts[index] = proposal }
        else { drafts.append(proposal) }
        return true
    }
}
