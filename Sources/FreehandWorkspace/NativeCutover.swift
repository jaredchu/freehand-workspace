import CryptoKit
import Darwin
import Foundation
import FreehandCore
import SwiftUI
import UniformTypeIdentifiers

/// A file of disabled plans that describe the old scheduler's jobs. Reading it grants nothing.
/// Keys it doesn't know are ignored, so the file can never name a command, an executable or an environment.
struct NativeCutoverCatalog: Decodable, Equatable, Sendable {
    struct Row: Decodable, Equatable, Sendable {
        struct Cadence: Decodable, Equatable, Sendable {
            let weekdays: [String]
            let at, timezone: String
        }
        struct Source: Decodable, Equatable, Sendable {
            let state: String
            let detail: String?
        }
        /// The kinds that have a fixed command. Any other kind is listed but can't be enabled.
        enum Workload: String { case scheduler, script, localTimer = "local-timer" }

        let id: String
        let migrationId: UUID
        let label, kind, mode: String
        let disabled: Bool
        let cadence: Cadence
        let graceMinutes, timeoutSeconds: Int?
        let config: String?
        let pins: [String: String]
        let source: Source
        let timer, ownerApproval: String
        let ownerHold: String?
        let blockers: [String]
    }

    let schema: Int
    let purpose: String
    let holdsSupplied: Bool
    let count: Int
    let rows: [Row]

    static let limit = 262_144

    init(_ data: Data) throws {
        struct Header: Decodable { let schema: Int }
        guard let header = try? JSONDecoder().decode(Header.self, from: data) else {
            throw NativeScriptPilotError("This is not a migration plans file.")
        }
        guard header.schema == 1 else { throw NativeScriptPilotError("This migration plans file has an unsupported version.") }
        guard let found = try? JSONDecoder().decode(Self.self, from: data) else {
            throw NativeScriptPilotError("The migration plans file has missing values or values of the wrong type.")
        }
        guard (1...64).contains(found.rows.count), found.count == found.rows.count, found.purpose.utf8.count <= 2000 else {
            throw NativeScriptPilotError("The migration plans file is incomplete, or has more than 64 plans.")
        }
        for (index, row) in found.rows.enumerated() {
            if let problem = row.invalid { throw NativeScriptPilotError("Plan \(index + 1) in the migration file has \(problem).") }
        }
        for count in [Set(found.rows.map(\.id)).count, Set(found.rows.map(\.migrationId)).count, Set(found.rows.map(\.label)).count] {
            guard count == found.rows.count else {
                throw NativeScriptPilotError("The migration plans file lists the same ID or label twice.")
            }
        }
        self = found
    }
}

extension UUID {
    /// The same as Python's `uuid.uuid5(uuid.NAMESPACE_URL, name)`. Version 5 UUIDs are defined with SHA-1; it protects nothing here.
    init(version5URL name: String) {
        // 6ba7b811-9dad-11d1-80b4-00c04fd430c8, the URL namespace of RFC 9562.
        let namespace: [UInt8] = [0x6b, 0xa7, 0xb8, 0x11, 0x9d, 0xad, 0x11, 0xd1, 0x80, 0xb4, 0x00, 0xc0, 0x4f, 0xd4, 0x30, 0xc8]
        var bytes = Array(Insecure.SHA1.hash(data: Data(namespace) + Data(name.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        self = NSUUID(uuidBytes: bytes) as UUID
    }
}

extension NativeCutoverCatalog.Row {
    /// The exporter's ID for this job. Every file must agree on it, because it decides which schedule the job has.
    static func migrationID(for id: String) -> UUID { UUID(version5URL: "io.freehand-scheduler/registry/" + id) }

    private static let labelPrefix = "io.freehand-scheduler."
    /// "disabled" is the old scheduler's word for an unloaded and disabled timer, "paused" is Workspace's.
    private static let pausedTimers: Set = ["disabled", "paused"]
    private static let checkedSources: Set = ["matched", "verified"]
    private static let pinNames = ["plist", "config", "script", "prompt"]

    private static func matches(_ value: String, _ pattern: String) -> Bool {
        value.range(of: #"\A(?:"# + pattern + #")\z"#, options: .regularExpression) != nil
    }

    /// Why the file as a whole is refused. Anything less is a problem of this row only, and it stays listed.
    fileprivate var invalid: String? {
        let slug = "[a-z0-9][a-z0-9-]{0,63}", days = cadence.weekdays
        if !Self.matches(id, slug) { return "an invalid ID" }
        // With any other ID, a second file could enable the same job again. Saved drafts have random (version 4) UUIDs.
        if migrationId != Self.migrationID(for: id) { return "a migration ID that doesn't match its job ID" }
        if !label.hasPrefix(Self.labelPrefix) || !Self.matches(String(label.dropFirst(Self.labelPrefix.count)), slug) {
            return "an invalid label"
        }
        for value in [kind, mode, timer, source.state] {
            if value.isEmpty || value.utf8.count > 160 || TextSafety.containsControlCharacters(value) {
                return "an invalid kind, mode, timer or source state"
            }
        }
        if days.isEmpty || Set(days).count != days.count
            || !Set(days).isSubset(of: NativeSchedule.days.map { $0.lowercased() }) { return "invalid weekdays" }
        if !NativeSchedule.validTime(cadence.at) { return "an invalid time" }
        if !Self.matches(cadence.timezone, "[A-Za-z][A-Za-z0-9_+-]{0,63}(?:/[A-Za-z0-9_+-]{1,64}){0,3}") { return "an invalid time zone" }
        if let config {
            let parts = config.split(separator: "/", omittingEmptySubsequences: false)
            guard config.hasPrefix("/"), config.utf8.count < Int(PATH_MAX), !TextSafety.containsControlCharacters(config),
                  parts.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return "an invalid configuration path" }
        }
        if !Set(pins.keys).isSubset(of: Self.pinNames) || !pins.values.allSatisfy({ Self.matches($0, "[a-f0-9]{64}") }) {
            return "an invalid source pin"
        }
        let texts = [source.detail ?? "", ownerHold ?? "", ownerApproval] + blockers
        return blockers.count > 32 || texts.contains { $0.utf8.count > 2000 } ? "too much text" : nil
    }

    /// Every reason this plan can't be enabled, for display. Empty only when the file itself leaves nothing open.
    func problems(holdsSupplied: Bool) -> [String] {
        var list: [String] = []
        if let ownerHold { list.append("Owner hold: " + TextSafety.singleLine(ownerHold)) }
        list += blockers.map { "Blocked: " + TextSafety.singleLine($0) }
        if !holdsSupplied { list.append("This file was exported without the list of holds.") }
        if !Self.checkedSources.contains(source.state) {
            list.append("The old job's source is not verified: " + TextSafety.singleLine([source.state, source.detail].compactMap { $0 }.joined(separator: " · ")))
        }
        if !disabled || !Self.pausedTimers.contains(timer) { list.append("The old timer isn't recorded as paused.") }
        guard let workload = Workload(rawValue: kind) else {
            return list + ["Plans of type \(kind) can't be enabled."]
        }
        let needed: [String]
        switch workload {
        case .scheduler: needed = ["plist", "config"]
        case .script: needed = ["plist", "config", "script"]
        case .localTimer: needed = ["plist"]
        }
        let missing = needed.filter { pins[$0] == nil }
        if !missing.isEmpty { list.append("Missing source pin: \(missing.joined(separator: ", ")).") }
        if workload != .localTimer && config == nil { list.append("Missing configuration path.") }
        // The same limits as the runner. Never replaced by its defaults, which could differ from the old job.
        if !(1...43_200).contains(timeoutSeconds ?? 0) { list.append("The timeout is missing or not supported.") }
        if !(0...60).contains(graceMinutes ?? -1) { list.append("The late window is missing or longer than 60 minutes.") }
        if !NativeSchedule.zones.contains(cadence.timezone) { list.append("The time zone isn't supported.") }
        return list
    }

    var weekdays: [String] { NativeSchedule.days.filter { cadence.weekdays.contains($0.lowercased()) } }
    var summary: String { kind + " · " + mode }
    var schedule: String {
        [weekdays.count == 7 ? "Daily" : weekdays.joined(separator: ", "), cadence.at, cadence.timezone,
         graceMinutes.map { "up to \($0) min late" } ?? "late window unknown",
         timeoutSeconds.map { "timeout \($0) sec" } ?? "timeout unknown"].joined(separator: " · ")
    }
    var pinLines: [String] { Self.pinNames.compactMap { name in pins[name].map { name + "  " + $0 } } }
}

extension NativeScriptApproval {
    /// Saved drafts start at revision 1.
    static let migrationRevision = 0

    /// One of two fixed commands. The file supplies only checked values for them, never the command itself.
    init(_ row: NativeCutoverCatalog.Row, runtime: NativeCutover.Runtime) throws {
        guard let workload = NativeCutoverCatalog.Row.Workload(rawValue: row.kind), let timeout = row.timeoutSeconds,
              let grace = row.graceMinutes else { throw NativeScriptPilotError("This plan is incomplete.") }
        let call: [String]
        switch workload {
        case .scheduler, .script:
            guard let config = row.config, let pin = row.pins["config"] else {
                throw NativeScriptPilotError("This plan is incomplete.")
            }
            call = [NativeCutover.Runtime.workload, row.kind, row.label, config, pin]
        case .localTimer:
            guard let pin = row.pins["plist"] else { throw NativeScriptPilotError("This plan is incomplete.") }
            call = [NativeCutover.Runtime.report, row.id, pin]
        }
        guard runtime.commands.contains(call[0]) else {
            throw NativeScriptPilotError("This app's scheduler engine doesn't support \(call[0]) yet.")
        }
        draft = row.migrationId
        revision = Self.migrationRevision
        name = row.id
        access = row.mode
        command = Command(time: row.cadence.at, zone: row.cadence.timezone, executable: NativeCutover.Runtime.python,
                          arguments: ["-ISB", runtime.engine] + call, workingDirectory: "/", timeoutSeconds: timeout,
                          weekdays: row.weekdays.count == 7 ? nil : row.weekdays, graceMinutes: grace, jobID: row.id)
    }
}

/// Reads migration plans and rebuilds one plan's approval. Registration itself is `NativeScriptPilot.enable`.
/// All calls block for file access: never call them on the main actor.
struct NativeCutover: Sendable {
    /// The engine packaged in this app, and which of the fixed commands it has.
    struct Runtime: Equatable, Sendable {
        static let python = "/opt/homebrew/opt/python@3.14/bin/python3.14"
        static let workload = "claimed-workload", report = "claimed-report"
        let engine: String
        let commands: Set<String>

        static func bundled(_ bundle: URL, identifier: String?) throws -> Self {
            // Contents/Helpers/runner, already checked for its signature and a permanent location.
            let runner = URL(fileURLWithPath: try NativeScriptPilot.bundledRunner(bundle, identifier: identifier))
            let contents = runner.deletingLastPathComponent().deletingLastPathComponent()
            guard NativeScriptPilot.signed(contents.deletingLastPathComponent().path, as: NativeHelper.previewID) else {
                throw NativeScriptPilotError("This app was changed after it was signed. Its scheduler engine can't be used.")
            }
            guard access(python, X_OK) == 0 else { throw NativeScriptPilotError("Python 3.14 is missing at \(python).") }
            return try Self(engineAt: contents.path + "/Resources/Scheduler")
        }

        /// Looks for the command names in the engine's source. This tells an older engine apart; it proves nothing else.
        init(engineAt path: String) throws {
            let files = FileManager.default, modules = path + "/freehand_scheduler"
            guard files.fileExists(atPath: path + "/__main__.py"), let names = try? files.contentsOfDirectory(atPath: modules) else {
                throw NativeScriptPilotError("This build has no bundled scheduler engine.")
            }
            let sources = names.filter { $0.hasSuffix(".py") }.compactMap { files.contents(atPath: modules + "/" + $0) }
            self.init(engine: path, commands: Set([Self.workload, Self.report].filter { name in
                sources.contains { $0.range(of: Data("\"\(name)\"".utf8)) != nil || $0.range(of: Data("'\(name)'".utf8)) != nil }
            }))
        }

        init(engine: String, commands: Set<String>) {
            self.engine = engine
            self.commands = commands
        }
    }

    struct Item: Identifiable, Equatable, Sendable {
        let row: NativeCutoverCatalog.Row
        let problems: [String]
        /// Nil exactly when there are problems.
        let approval: NativeScriptApproval?
        var id: UUID { row.migrationId }
    }

    /// One reading of the file. `digest` covers all of its bytes.
    struct Review: Equatable, Sendable {
        let path, digest, purpose: String
        let items: [Item]
    }

    /// The exact row under review, and the file it came from.
    struct Selection: Sendable {
        let cutover: NativeCutover
        let path, digest: String
        let row: NativeCutoverCatalog.Row

        /// Reads everything again: the file, the old job's plist and configuration, and the old timer.
        func approval(for pilot: NativeScriptPilot) throws -> NativeScriptApproval {
            let review = try cutover.open(path)
            guard review.digest == digest, let item = review.items.first(where: { $0.row == row }) else {
                throw NativeScriptPilotError("The migration plans file changed since you opened it. Nothing was enabled. Reload it and review again.")
            }
            guard let approval = item.approval else {
                throw NativeScriptPilotError("Nothing was enabled. " + item.problems.joined(separator: " "))
            }
            try check("plist", at: pilot.agents + "/" + row.label + ".plist")
            if let config = row.config { try check("config", at: config) }
            try checkPaused(pilot.launch)
            return approval
        }

        private func check(_ pin: String, at path: String) throws {
            guard let expected = row.pins[pin] else { return }
            let data = try NativeCutover.contents(of: path, limit: 1_048_576, forbidden: 0o022)
            guard NativeCutover.digest(data) == expected else {
                throw NativeScriptPilotError("\(path) no longer matches its pin. Nothing was enabled.")
            }
        }

        /// Read-only. The file is a snapshot, and two active timers would run the job twice.
        private func checkPaused(_ launch: (String, [String]) throws -> NativeScriptPilot.Output) throws {
            let domain = NativeScriptPilot.domain
            guard try launch(NativeScriptPilot.launchctl, ["print", domain + "/" + row.label]).code == NativeScriptPilot.serviceNotFound else {
                throw NativeScriptPilotError("The old timer \(row.label) is still loaded, or macOS didn't report it. Nothing was enabled.")
            }
            let list = try launch(NativeScriptPilot.launchctl, ["print-disabled", domain])
            guard list.code == 0, NativeCutover.isDisabled(row.label, in: list.out) else {
                throw NativeScriptPilotError("The old timer \(row.label) isn't confirmed as disabled, so it could return at the next login. Nothing was enabled.")
            }
        }
    }

    // Tests replace this. The app always uses `system`.
    let runtime: @Sendable () throws -> Runtime

    static let system = Self(runtime: { try .bundled(Bundle.main.bundleURL, identifier: Bundle.main.bundleIdentifier) })

    /// Never changes the file, a timer or a schedule.
    func open(_ path: String) throws -> Review {
        let data = try Self.contents(of: path, limit: NativeCutoverCatalog.limit, forbidden: 0o077)
        let catalog = try NativeCutoverCatalog(data)
        let runtime = Result { try self.runtime() }
        let items = catalog.rows.map { row in
            let problems = row.problems(holdsSupplied: catalog.holdsSupplied)
            guard problems.isEmpty else { return Item(row: row, problems: problems, approval: nil) }
            do { return Item(row: row, problems: [], approval: try NativeScriptApproval(row, runtime: runtime.get())) }
            catch { return Item(row: row, problems: [NativeScriptPilotError.text(error)], approval: nil) }
        }
        return Review(path: path, digest: Self.digest(data), purpose: catalog.purpose, items: items)
    }

    /// Every entry for this label must say disabled, and there must be one.
    static func isDisabled(_ label: String, in text: String) -> Bool {
        let prefix = "\"\(label)\" => "
        let values = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix(prefix) }.map { $0.dropFirst(prefix.count) }
        return !values.isEmpty && values.allSatisfy { $0 == "disabled" || $0 == "true" }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func contents(of path: String, limit: Int, forbidden: mode_t) throws -> Data {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw NativeScriptPilotError.posix("Cannot open \(path)") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_mode & forbidden == 0 else {
            throw NativeScriptPilotError("\(path) must be a regular file that belongs to you and that others can't "
                                         + (forbidden == 0o077 ? "read or change (chmod 600)." : "change."))
        }
        let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw NativeScriptPilotError("\(path) is too large.") }
        return data
    }
}

// MARK: - Model

/// The opened file, shared by all windows and forgotten on quit. Enabled jobs never depend on it.
@MainActor @Observable final class NativeCutoverModel {
    static let shared = NativeCutoverModel()

    private let cutover: NativeCutover
    private var token = UUID()
    private(set) var review: NativeCutover.Review?
    private(set) var problem: String?
    private(set) var loading = false

    init(cutover: NativeCutover = .system) { self.cutover = cutover }

    var title: String {
        guard let items = review?.items else { return "Migration plans" }
        return "Migration plans · \(items.count) listed · \(items.filter { $0.approval != nil }.count) clear"
    }

    func close(problem: String? = nil) {
        token = UUID()
        review = nil
        loading = false
        self.problem = problem
    }

    @discardableResult func open(_ path: String) -> Task<Void, Never> {
        close()
        loading = true
        let current = token
        return Task { [cutover] in
            let result = await Task.detached(priority: .userInitiated) { Result { try cutover.open(path) } }.value
            guard current == self.token else { return }
            self.loading = false
            switch result {
            case .success(let review): self.review = review
            case .failure(let error): self.problem = NativeScriptPilotError.text(error)
            }
        }
    }

    func selection(_ item: NativeCutover.Item) -> NativeCutover.Selection? {
        guard let review, item.approval != nil, review.items.contains(item) else { return nil }
        return .init(cutover: cutover, path: review.path, digest: review.digest, row: item.row)
    }
}

// MARK: - Views

struct NativeCutoverBar: View {
    let cutover: NativeCutoverModel
    @State private var choosing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Label(cutover.title, systemImage: "arrow.right.doc.on.clipboard").font(.headline)
                Spacer()
                if cutover.loading { ProgressView().controlSize(.small) }
                if let path = cutover.review?.path {
                    Button("Reload") { cutover.open(path) }.accessibilityLabel("Reload migration plans")
                    Button("Close") { cutover.close() }.accessibilityLabel("Close migration plans")
                }
                Button("Open migration plans…") { choosing = true }
                    .help("Opens a local file for review. Opening it never enables anything.")
            }.disabled(cutover.loading)
            if let problem = cutover.problem { Text(verbatim: problem).foregroundStyle(.orange).textSelection(.enabled) }
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 8)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.json]) { result in
            switch result {
            case .success(let url): cutover.open(url.path)
            case .failure: cutover.close(problem: "The migration plans file could not be opened.")
            }
        }
    }
}

struct NativeCutoverList: View {
    let review: NativeCutover.Review
    let pilot: NativeScriptPilotModel
    let enable: (NativeCutover.Item) -> Void

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                Text("All plans are disabled until you enable them one at a time. The old timers are not changed.").foregroundStyle(.secondary)
                if !review.purpose.isEmpty { Text(verbatim: TextSafety.singleLine(review.purpose)).foregroundStyle(.secondary) }
                ForEach(review.items) { item in
                    Divider()
                    row(item)
                }
            }.font(.callout).textSelection(.enabled).padding(18).frame(maxWidth: .infinity, alignment: .leading)
        }.accessibilityElement(children: .contain).accessibilityLabel("Migration plans")
    }

    private func row(_ item: NativeCutover.Item) -> some View {
        let row = item.row
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label {
                    Text(verbatim: row.id + " · " + pilot.label(for: item))
                } icon: { Image(systemName: item.approval == nil ? "lock" : "calendar") }.font(.headline)
                Spacer()
                if item.approval != nil {
                    Button("Review and enable…") { enable(item) }
                        .disabled(pilot.activity != nil || !pilot.canEnable(item.id))
                        .accessibilityLabel(Text(verbatim: "Review and enable \(row.id)"))
                }
            }
            Text(verbatim: row.summary + " · " + row.schedule)
            Text(verbatim: row.label).font(.callout.monospaced())
            if let config = row.config { Text(verbatim: config).font(.caption.monospaced()).foregroundStyle(.secondary) }
            ForEach(row.pinLines, id: \.self) { Text(verbatim: $0).font(.caption.monospaced()).foregroundStyle(.secondary) }
            Text(verbatim: "Old timer: \(row.timer) · Source: \(row.source.state) · Recorded authority: \(TextSafety.singleLine(row.ownerApproval))")
                .foregroundStyle(.secondary)
            ForEach(Array(item.problems.enumerated()), id: \.offset) { Text(verbatim: $0.element).foregroundStyle(.orange) }
        }.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .contain)
    }
}
