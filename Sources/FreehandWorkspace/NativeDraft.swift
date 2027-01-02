import Darwin
import Foundation
import FreehandCore

/// Only requested settings. No enabled state, executable handle, digest, or authority.
struct NativePlan: Codable, Equatable {
    enum Kind: String, Codable, CaseIterable { case agent = "AI agent", script = "Script" }
    enum Access: String, Codable, CaseIterable { case none = "None", read = "Read project only" }
    var name = ""
    var project = ""
    var kind = Kind.agent
    var weekdays = Set(NativeSchedule.days)
    var time = "08:00"
    var zone = NativeSchedule.zones[0]
    var timeout = "120"
    var access = Access.none
    var model = ""
    var effort = "medium"
    var prompt = ""
    var executable = ""
    var arguments = ""
    var graceMinutes: String?
    var jobID: String?

    var usesScriptOptions: Bool { graceMinutes != nil || jobID != nil }

    static func lateWindow(_ minutes: Int?) -> String {
        switch minutes ?? 10 {
        case 0: "Less than one minute"
        case 1: "Up to one minute"
        case let n: "Up to \(n) minutes"
        }
    }

    var cadence: String {
        let days = weekdays.count == 7 ? "Daily" : NativeSchedule.days.filter(weekdays.contains).joined(separator: ", ")
        return "\(days) · \(time) · \(zone)"
    }

    private static func path(_ value: String) -> Bool {
        value.hasPrefix("/") && value.utf8.count <= 4096 && !TextSafety.containsControlCharacters(value) &&
            value.dropFirst().split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && $0 != "." && $0 != ".." && $0 == $0.trimmingCharacters(in: .whitespaces)
            }
    }

    private var normalizedPrompt: String {
        prompt.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    var problem: String? {
        if name.isEmpty || name.utf8.count > 160 || name != TextSafety.singleLine(name) || TextSafety.containsControlCharacters(name) {
            return "Enter a single-line name (up to 160 bytes), without outer spaces."
        }
        if !Self.path(project) { return "Select a project folder without control characters or outer spaces." }
        if NativeSchedule(weekdays: weekdays, at: time, zone: zone) == nil { return "Choose weekdays, a time (HH:mm) and a time zone." }
        guard let seconds = Int(timeout), String(seconds) == timeout, (1...43200).contains(seconds) else {
            return "Use a timeout of 1–43200 seconds."
        }
        switch kind {
        case .agent:
            if model.range(of: #"\A[a-zA-Z0-9][a-zA-Z0-9._:/-]{0,127}\z"#, options: .regularExpression) == nil {
                return "Enter a model ID (up to 128 characters)."
            }
            if !ScheduleDraft.efforts.contains(effort) { return "Select a reasoning effort." }
            let prompt = normalizedPrompt
            if prompt.utf8.count > 65536 || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                TextSafety.containsControlCharacters(prompt.filter { $0 != "\n" && $0 != "\t" }) {
                return "Enter a prompt up to 64 KiB. No format or control characters except tabs and line breaks."
            }
        case .script:
            if let value = graceMinutes, Int(value).map({ (0...60).contains($0) && String($0) == value }) != true {
                return "Use a whole late window from 0 to 60 minutes, or leave it blank."
            }
            if let jobID, !jobID.utf8.allSatisfy({ $0 < 128 }) || jobID.wholeMatch(of: #/[a-z0-9][a-z0-9-]{0,63}/#) == nil {
                return "Use 1–64 lowercase letters, digits or hyphens for the job ID. Don't start with a hyphen."
            }
            if !Self.path(executable) { return "Use an absolute executable path, without . or .. components." }
            if arguments.utf8.count > 16384 || (!arguments.isEmpty && arguments.components(separatedBy: "\n").contains {
                $0.isEmpty || $0 != TextSafety.singleLine($0) || TextSafety.containsControlCharacters($0)
            }) { return "Enter one argument per line (16 KiB total), no blank lines or outer spaces." }
        }
        return nil
    }

    var effective: Self {
        var plan = self
        if kind == .agent {
            plan.prompt = normalizedPrompt; plan.executable = ""; plan.arguments = ""
            plan.graceMinutes = nil; plan.jobID = nil
        } else { plan.model = ""; plan.effort = ""; plan.prompt = "" }
        return plan
    }
}

struct NativeDraft: Codable, Identifiable, Equatable {
    let id: UUID
    let revision: Int
    let plan: NativePlan
}

struct NativeReview {
    let draft: NativeDraft
    let dates: [Date]

    init?(_ plan: NativePlan, editing old: NativeDraft?, projects: [String], now: Date) {
        guard plan.problem == nil, old?.plan != plan.effective,
              projects.contains(where: { $0.utf8.elementsEqual(plan.project.utf8) }),
              let calendar = NativeSchedule(weekdays: plan.weekdays, at: plan.time, zone: plan.zone) else { return nil }
        dates = calendar.nextThree(after: now)
        guard dates.count == 3 else { return nil }
        draft = NativeDraft(id: old?.id ?? UUID(), revision: (old?.revision ?? 0) + 1, plan: plan.effective)
    }
}

struct NativeDraftStore {
    typealias Failure = EncryptedDraftFile.Failure
    private var file: EncryptedDraftFile
    private var revisions: [NativeDraft]
    var drafts: [NativeDraft] {
        var seen = Set<UUID>()
        return revisions.reversed().filter { seen.insert($0.id).inserted }
    }

    private static func location(home: String, create: Bool) throws -> String {
        guard home.hasPrefix("/"), !home.utf8.contains(0), let resolved = realpath(home, nil) else { throw Failure.unavailable }
        defer { free(resolved) }
        let root = String(cString: resolved)
        let dir = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard dir >= 0 else { throw Failure.unavailable }
        defer { close(dir) }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else { throw Failure.unavailable }
        let folder = EncryptedDraftFile.Domain.native.folder
        if create && mkdirat(dir, folder, 0o700) != 0 && errno != EEXIST { throw Failure.unavailable }
        return root + "/" + folder
    }

    static func automatic(home: String, allowNew: Bool, keys: any NativeDraftKeys = NativeDraftKeychain()) throws -> Self {
        let path = try location(home: home, create: allowNew)
        let (file, clear) = try EncryptedDraftFile.automatic(path: path, keys: keys)
        guard clear != nil || allowNew else { throw Failure.unavailable }
        return try decoded(file, clear)
    }

    /// Unlike the editor, browsing an empty home must not create even a directory.
    static func dashboard(home: String, password: String? = nil,
                          keys: any NativeDraftKeys = NativeDraftKeychain()) throws -> [NativeDashboardRow] {
        let path = try location(home: home, create: false)
        var info = stat()
        if lstat(path, &info) != 0 {
            guard errno == ENOENT else { throw Failure.unavailable }
            return []
        }
        let library: Self
        if let password {
            library = try openLibrary(home: home, password: password, create: false)
        } else {
            let (file, clear) = try EncryptedDraftFile.automatic(path: path, keys: keys)
            library = try decoded(file, clear)
        }
        return library.drafts.map(NativeDashboardRow.init)
    }

    /// Existing passphrase libraries keep the original format. New UI flows never request create here.
    static func openLibrary(home: String, password: String, create: Bool) throws -> Self {
        let path = try location(home: home, create: create)
        let (file, clear) = try EncryptedDraftFile.unlock(.native, path: path, password: password, create: create)
        let store = try decoded(file, clear)
        return create ? try store.published() : store
    }

    // Older readers ignore unknown plan keys. Use a distinct payload shape only when
    // necessary, so they cannot silently approve an extended plan with defaults.
    private struct ExtendedLibrary: Codable {
        let version: Int
        let revisions: [NativeDraft]
    }

    static func payload(_ revisions: [NativeDraft]) throws -> Data {
        if revisions.contains(where: { $0.plan.usesScriptOptions }) {
            return try JSONEncoder().encode(ExtendedLibrary(version: 2, revisions: revisions))
        }
        return try JSONEncoder().encode(revisions)
    }

    private static func decoded(_ file: EncryptedDraftFile, _ clear: Data?) throws -> Self {
        let revisions: [NativeDraft] = try clear.map { data in
            let decoder = JSONDecoder()
            if let legacy = try? decoder.decode([NativeDraft].self, from: data) {
                guard !legacy.contains(where: { $0.plan.usesScriptOptions }) else { throw Failure.validation }
                return legacy
            }
            let library = try decoder.decode(ExtendedLibrary.self, from: data)
            guard library.version == 2 else { throw Failure.validation }
            return library.revisions
        } ?? []
        var counts: [UUID: Int] = [:]
        for item in revisions {
            counts[item.id, default: 0] += 1
            guard item.revision == counts[item.id], item.plan.problem == nil, item.plan == item.plan.effective else {
                throw Failure.validation
            }
        }
        return Self(file: file, revisions: revisions)
    }

    func saving(_ review: NativeReview) throws -> Self {
        let item = review.draft
        let current = revisions.last { $0.id == item.id }
        guard current?.plan != item.plan, item.revision == (current?.revision ?? 0) + 1 else { throw Failure.conflict }
        var copy = self
        copy.revisions.append(item)
        return try copy.published()
    }

    func deleting(_ item: NativeDraft) throws -> Self {
        guard revisions.last(where: { $0.id == item.id }) == item else { throw Failure.conflict }
        var copy = self
        copy.revisions.removeAll { $0.id == item.id }
        return try copy.published()
    }

    private func published() throws -> Self {
        var copy = self
        copy.file = try file.saving(Self.payload(revisions))
        return copy
    }
}
