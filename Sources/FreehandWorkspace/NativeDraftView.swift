import SwiftUI
import FreehandCore

struct NativeDraftActions: View {
    let store: SessionStore
    @Binding var route: Route?
    struct Route: Identifiable {
        let id = UUID()
        let home: String
        let projects: [String]
        let new: Bool
    }

    private func present(new: Bool) {
        guard let home = store.home else { return }
        let projects = store.projects(matching: "").filter { !$0.missing && store.info($0.folder).identity != nil }
        route = Route(home: home.path, projects: projects.map(\.folder), new: new)
    }

    var body: some View {
        HStack {
            Button("New schedule…", systemImage: "plus") { present(new: true) }
                .buttonStyle(.borderedProminent)
            Button("Drafts…", systemImage: "lock") { present(new: false) }
        }.disabled(store.home == nil)
    }
}

struct NativeDraftView: View {
    let home: String
    let projects: [String]
    let new: Bool
    var keys: any NativeDraftKeys = NativeDraftKeychain()
    @Environment(\.dismiss) private var dismiss
    @State private var library: NativeDraftStore?
    @State private var legacy = false
    @State private var password = ""
    @State private var editing = false
    @State private var original: NativeDraft?
    @State private var plan = NativePlan()
    @State private var review: NativeReview?
    @State private var deletion: NativeDraft?
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(title, systemImage: "calendar.badge.plus").font(.title3.bold())
                Spacer()
                Label("Disabled · No execution", systemImage: "lock").foregroundStyle(.secondary)
            }.padding()
            Divider()
            Group {
                if let library {
                    if let review { NativePlanSummary(review: review) }
                    else if editing { NativePlanForm(plan: $plan, projects: projects) }
                    else { rows(library) }
                } else { unlock }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            if let message { Text(message).foregroundStyle(.orange).padding(.top, 8).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                if let library {
                    if let review {
                        Button("Back") { self.review = nil; message = nil }
                        Button("Save disabled draft") { perform { try library.saving(review) } }.buttonStyle(.borderedProminent)
                    } else if editing {
                        Button("Cancel") { reset() }
                        Button("Review draft", action: prepare).buttonStyle(.borderedProminent)
                    } else {
                        Button("Close") { dismiss() }
                        Button("New schedule…") { edit(nil) }
                    }
                } else {
                    Button("Cancel") { dismiss() }
                    if legacy {
                        Button("Unlock", action: openLibrary)
                            .disabled(password.count < 12 || password.utf8.count > 1024)
                            .buttonStyle(.borderedProminent)
                    } else if message != nil {
                        Button("Retry", action: openLibrary)
                    }
                }
            }.padding()
        }
        .frame(width: 600, height: 540).disabled(busy).interactiveDismissDisabled()
        .onAppear { if library == nil && !legacy && message == nil { openLibrary() } }
        .alert("Delete disabled draft?", isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
               presenting: deletion) { item in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                if let library { perform { try library.deleting(item) } }
            }
        } message: { item in Text("Remove “\(item.plan.name)” (\(item.id.uuidString)) and all \(item.revision) revisions from this library? This cannot be undone.") }
    }

    private var title: String {
        if review != nil { return "Review disabled draft" }
        if editing { return original == nil ? "New schedule" : "Edit draft" }
        return "Native drafts"
    }

    private var unlock: some View {
        VStack(alignment: .leading, spacing: 14) {
            if legacy {
                Text("This library uses its original passphrase. Opening it won't change how it's protected.")
                SecureField("Library passphrase", text: $password)
            } else if busy {
                Text("Opening local drafts…")
            }
            Text(verbatim: TextSafety.singleLine(home) + "/workspace-native-drafts").font(.caption.monospaced())
        }.textFieldStyle(.roundedBorder).frame(width: 440)
    }

    private func rows(_ library: NativeDraftStore) -> some View {
        let drafts = library.drafts
        return List(drafts) { item in
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: item.plan.name).font(.headline)
                    Text("\(item.plan.kind.rawValue) · Revision \(item.revision) · \(item.plan.cadence)")
                    Text(verbatim: item.plan.project).font(.caption).foregroundStyle(.secondary)
                    Text(item.id.uuidString).font(.caption2.monospaced()).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Edit") { edit(item) }
                Button("Delete…", role: .destructive) { deletion = item }
            }.padding(.vertical, 5).buttonStyle(.bordered)
        }.overlay {
            if drafts.isEmpty { ContentUnavailableView("No disabled drafts", systemImage: "calendar") }
        }
    }

    private func edit(_ item: NativeDraft?) {
        original = item
        plan = item?.plan ?? NativePlan()
        if plan.kind == .script { plan.effort = NativePlan().effort }
        editing = true
        message = nil
    }

    private func reset() {
        editing = false; original = nil; review = nil; plan = NativePlan(); message = nil
    }

    private func prepare() {
        guard original?.plan != plan.effective else {
            message = "Make a change before saving another revision."
            return
        }
        review = NativeReview(plan, editing: original, projects: projects, now: Date())
        message = review == nil ? (plan.problem ?? "Select a listed project and check your calendar.") : nil
    }

    private func openLibrary() {
        let secret = password, manual = legacy, path = home, keys = keys
        password = ""
        perform {
            if manual { return try NativeDraftStore.openLibrary(home: path, password: secret, create: false) }
            return try NativeDraftStore.automatic(home: path, allowNew: true, keys: keys)
        }
    }

    private func perform(_ operation: @escaping @Sendable () throws -> NativeDraftStore) {
        guard !busy else { return }
        let opening = library == nil
        busy = true; message = nil
        Task { @MainActor in
            defer { busy = false }
            do {
                library = try await Task.detached(priority: .userInitiated, operation: operation).value
                reset()
                if opening && new { edit(nil) }
            } catch NativeDraftAccess.passphraseRequired {
                legacy = true
            } catch NativeDraftAccess.keyUnavailable {
                message = NativeDraftAccess.keyMessage
            } catch NativeDraftStore.Failure.uncertain {
                message = "Write not confirmed. Close and reopen the library to check before retrying."
            } catch NativeDraftStore.Failure.conflict {
                message = "Library changed or busy. Close and reopen it before editing again."
            } catch NativeDraftStore.Failure.size {
                message = "Library full (4 MiB including revisions). Reduce input or remove unused drafts."
            } catch {
                message = opening ? (legacy ? "Check the original passphrase and folder permissions." :
                    "Cannot open drafts. Check library integrity and folder permissions.") : "Could not update the library. Check folder access."
            }
        }
    }
}

struct NativePlanForm: View {
    @Binding var plan: NativePlan
    let projects: [String]

    var body: some View {
        Form {
            Section("Project and route") {
                TextField("Name", text: $plan.name)
                Picker("Project", selection: $plan.project) {
                    Text("Select a project").tag("")
                    if !plan.project.isEmpty && !projects.contains(plan.project) { Text("Unavailable — select another").tag(plan.project) }
                    ForEach(projects, id: \.self) { Text(verbatim: TextSafety.singleLine($0)).tag($0) }
                }
                if projects.isEmpty { Text("Add or refresh a project in Projects, then reopen this sheet.") }
                Picker("Type", selection: $plan.kind) {
                    ForEach(NativePlan.Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                Picker("Requested access", selection: $plan.access) {
                    ForEach(NativePlan.Access.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Text("Request only. No permissions granted. Never enter secrets.").foregroundStyle(.secondary)
            }
            if plan.kind == .agent {
                Section("AI agent") {
                    TextField("Model ID", text: $plan.model)
                    Picker("Reasoning", selection: $plan.effort) {
                        ForEach(ScheduleDraft.efforts, id: \.self) { Text($0).tag($0) }
                    }
                    Text("Prompt")
                    TextEditor(text: $plan.prompt).frame(height: 100).disableAutocorrection(true)
                }
            } else {
                Section("Direct script · No AI") {
                    TextField("Absolute executable path", text: $plan.executable)
                    TextField("Allowed delay (minutes)", text: Binding(get: { plan.graceMinutes ?? "" }, set: {
                        plan.graceMinutes = $0.isEmpty ? nil : $0
                    }), prompt: Text("10"))
                    Text("0–60 minutes. Zero means less than one minute late.").foregroundStyle(.secondary)
                    TextField("Job ID", text: Binding(get: { plan.jobID ?? "" }, set: {
                        plan.jobID = $0.isEmpty ? nil : $0
                    }), prompt: Text("Optional"))
                    Text("With an ID, the script receives SCHEDULED_JOB and SCHEDULED_SLOT (UTC).")
                        .foregroundStyle(.secondary)
                    Text("Optional arguments · One literal per line, no shell quoting")
                    TextEditor(text: $plan.arguments).frame(height: 70).font(.body.monospaced()).disableAutocorrection(true)
                }
            }
            Section("Calendar") {
                HStack {
                    ForEach(NativeSchedule.days, id: \.self) { day in
                        Toggle(day, isOn: Binding(get: { plan.weekdays.contains(day) }, set: { on in
                            if on { plan.weekdays.insert(day) } else { plan.weekdays.remove(day) }
                        })).toggleStyle(.button)
                    }
                }
                TextField("Time (HH:mm)", text: $plan.time)
                Picker("Time zone", selection: $plan.zone) {
                    ForEach(NativeSchedule.zones, id: \.self) { Text($0).tag($0) }
                }
                TextField("Timeout (seconds)", text: $plan.timeout)
            }
        }.formStyle(.grouped)
    }
}

struct NativePlanSummary: View {
    let review: NativeReview
    var body: some View {
        let item = review.draft, plan = item.plan
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: plan.name).font(.title2.bold())
                Text("\(plan.kind.rawValue) · Revision \(item.revision) · \(item.id.uuidString)").font(.caption.monospaced())
                Text(verbatim: plan.project)
                Text("Requested access: \(plan.access.rawValue) · Timeout: \(plan.timeout) sec")
                Text("No access granted. Inputs are unverified. No job will run.").foregroundStyle(.secondary)
                Divider()
                Text(plan.cadence).bold()
                Text("Next three calendar times at review · Preview only")
                ForEach(review.dates, id: \.self) { date in
                    Text(date.formatted(Date.ISO8601FormatStyle(timeZone: TimeZone(identifier: plan.zone)!))).monospacedDigit()
                }
                Divider()
                if plan.kind == .agent {
                    Text("Model: \(plan.model) · Reasoning: \(plan.effort)").bold()
                    Text(verbatim: plan.prompt)
                } else {
                    Text("Allowed delay: \(NativePlan.lateWindow(plan.graceMinutes.flatMap(Int.init)))")
                    if let id = plan.jobID { Text(verbatim: "SCHEDULED_JOB=\(id) · SCHEDULED_SLOT=scheduled time in UTC") }
                    if plan.usesScriptOptions {
                        Text("Saving these options makes this library unreadable by older versions of Workspace.").bold()
                    }
                    Text("Executable · Not approved").bold()
                    Text(verbatim: plan.executable).monospaced()
                    Text(plan.arguments.isEmpty ? "No arguments" : "Arguments · One per line").bold()
                    Text(verbatim: plan.arguments).monospaced()
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(20).textSelection(.enabled)
        }
    }
}
