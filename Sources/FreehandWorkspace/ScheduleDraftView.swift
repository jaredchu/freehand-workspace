import SwiftUI

struct ScheduleDraftView: View {
    struct Route: Identifiable {
        let id = UUID()
        let editor: ScheduleDraftBook.Editor?
    }

    let book: ScheduleDraftBook
    let project: String?
    let now: Date
    @Environment(\.dismiss) private var dismiss
    @State private var editor: ScheduleDraftBook.Editor?
    @State private var value: ScheduleDraft
    @State private var review: ScheduleDraftBook.Review?
    @State private var verified: ScheduleDraftCheck?
    @State private var discard = false
    @State private var message: String?

    init(book: ScheduleDraftBook, project: String?, now: Date, route: Route) {
        self.book = book
        self.project = project
        self.now = now
        _editor = State(initialValue: route.editor)
        _value = State(initialValue: route.editor?.initial ?? ScheduleDraft())
    }

    private var title: String {
        if review != nil { return "Review schedule" }
        guard let editor else { return "Schedule drafts" }
        if editor.saved { return "Edit draft" }
        return editor.previous == nil ? "New schedule" : "Edit sample as draft"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(title).font(.title2.bold())
                Spacer()
                Label("Draft · Disabled", systemImage: "lock.fill").foregroundStyle(.secondary)
            }.padding()
            Divider()
            if let review {
                comparison(review).task(id: review.id) { await check(review) }
            }
            else if let editor { form(editor).id(editor.id) }
            else { library }
            Divider()
            if let message { Text(message).font(.callout).padding([.horizontal, .top], 12) }
            footer.padding(12)
        }
        .frame(width: 580, height: 570)
        .interactiveDismissDisabled(editor != nil)
        .alert("Discard unsaved changes?", isPresented: $discard) {
            Button("Keep editing", role: .cancel) {}
            Button("Discard", role: .destructive) { dismiss() }
        }
    }

    @MainActor private func check(_ current: ScheduleDraftBook.Review) async {
        guard ScheduleDraftCheck.required else { return }
        do {
            let result = try await ScheduleDraftCheck.validate(current)
            guard !Task.isCancelled, current.id == review?.id else { return }
            verified = result
        } catch {
            guard !Task.isCancelled, current.id == review?.id else { return }
            switch error {
            case ScheduleDraftCheck.Failure.tooLarge:
                message = "Preview request exceeds 16 KiB. Go back and shorten the prompt."
            case ScheduleDraftCheck.Failure.mismatch:
                message = "Engine values differ from this review. Cannot save."
            default:
                message = "Engine unavailable or draft rejected. Check your inputs and Preview runtime."
            }
        }
    }

    private func canSave(_ current: ScheduleDraftBook.Review) -> Bool {
        !ScheduleDraftCheck.required || verified?.reviewID == current.id
    }

    private func open(_ next: ScheduleDraftBook.Editor) {
        value = next.initial
        message = nil
        editor = next
    }

    private var library: some View {
        List {
            Text("All projects · In memory for this demo window only. Drafts never run.")
                .foregroundStyle(.secondary)
            if book.drafts.isEmpty { Text("No drafts yet. Choose New schedule to start.") }
            ForEach(book.drafts) { draft in
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(draft.name).font(.headline)
                        Text("\(draft.project) · \(draft.kind.rawValue) · \(draft.id)")
                        Text(draft.cadence).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Edit draft") { open(book.edit(draft)) }.buttonStyle(.bordered)
                }.padding(.vertical, 5)
            }
        }
    }

    private var footer: some View {
        HStack {
            if let review {
                Button("Back") { self.review = nil; verified = nil; message = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save disabled draft") {
                    guard canSave(review) else { return }
                    guard book.save(review) else { message = "Draft changed. Cancel and reopen it."; return }
                    message = "Saved \(review.proposed.id) · Disabled. No timer changed."
                    self.review = nil
                    verified = nil
                    editor = nil
                }.disabled(!canSave(review)).buttonStyle(.borderedProminent)
            } else if let editor {
                Button("Cancel") {
                    if value != editor.initial { discard = true } else { dismiss() }
                }.keyboardShortcut(.cancelAction)
                Spacer()
                let errors = book.errors(value, in: editor)
                if let first = errors.first {
                    Text(first).foregroundStyle(.secondary).font(.callout).lineLimit(2).help(errors.joined(separator: "\n"))
                }
                Button("Review draft") {
                    review = book.review(value, in: editor, now: now)
                    message = review == nil ? "Could not preview this schedule. Check the form." : nil
                }.disabled(!errors.isEmpty).buttonStyle(.borderedProminent)
            } else {
                Button("New schedule") { open(book.new(project: project)) }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
    }

    private func form(_ editor: ScheduleDraftBook.Editor) -> some View {
        Form {
            Section {
                TextField("Name", text: $value.name, prompt: Text("Morning summary"))
                TextField("Job ID", text: $value.id, prompt: Text("morning-summary"))
                    .disabled(editor.previous != nil)
                Picker("Project", selection: $value.project) {
                    if editor.initial.project == "Unassigned" { Text("Choose a project…").tag("Unassigned") }
                    ForEach(ScheduleDraft.projects, id: \.self) { Text($0) }
                }
                Picker("Run as", selection: $value.kind) {
                    ForEach(ScheduleDraft.Kind.allCases, id: \.self) { Text($0.rawValue) }
                }.pickerStyle(.segmented).disabled(editor.previous != nil)
            } header: {
                Text("Fictional data only · Do not enter secrets")
            }
            Section("When") {
                HStack {
                    ForEach(ScheduleDraft.days, id: \.self) { day in
                        Toggle(day, isOn: membership(day, in: $value.weekdays)).toggleStyle(.button)
                    }
                }
                TextField("Time (HH:mm)", text: $value.at)
                Picker("Time zone", selection: $value.zone) {
                    ForEach(ScheduleDraft.zones, id: \.self) { Text(verbatim: $0) }
                }
                TextField("Catch-up (minutes)", text: $value.grace)
                TextField("Timeout (seconds)", text: $value.timeout)
            }
            if value.kind == .agent {
                Section("Document agent · no writes or shell") {
                    TextField("Prompt", text: $value.prompt, prompt: Text("Summarize the sample notes"), axis: .vertical)
                        .lineLimit(3...6)
                    TextField("Model ID", text: $value.model)
                    Picker("Reasoning effort", selection: $value.effort) {
                        ForEach(ScheduleDraft.efforts, id: \.self) { Text($0) }
                    }
                    ForEach(ScheduleDraft.documents, id: \.self) { doc in
                        Toggle("Read \(doc)", isOn: membership(doc, in: $value.reads))
                    }
                }
            } else {
                Section("Fictional scripts · no file access or execution") {
                    Picker("Script", selection: $value.script) {
                        ForEach(ScheduleDraft.Script.allCases, id: \.self) { Text(verbatim: $0.file) }
                    }
                    Text(verbatim: value.script.source).monospaced()
                    Text("SHA-256 of sample text only · \(value.script.digest)").font(.caption.monospaced())
                }
            }
            Section {
                Picker("AI assistance", selection: $value.assistance) {
                    ForEach(ScheduleDraft.Assistance.allCases, id: \.self) { Text($0.rawValue) }
                }
                Text("Preference only. No AI request, automatic repair or retry.").foregroundStyle(.secondary)
            }
            let errors = book.errors(value, in: editor)
            if !errors.isEmpty {
                Section("Before review") {
                    ForEach(errors, id: \.self) { Label($0, systemImage: "exclamationmark.circle") }
                }
            }
        }.formStyle(.grouped)
    }

    private func membership(_ key: String, in set: Binding<Set<String>>) -> Binding<Bool> {
        Binding(get: { set.wrappedValue.contains(key) }, set: { selected in
            if selected { set.wrappedValue.insert(key) } else { set.wrappedValue.remove(key) }
        })
    }

    private func comparison(_ review: ScheduleDraftBook.Review) -> some View {
        let draft = review.proposed
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: draft.zone)
        formatter.dateFormat = "EEE, dd MMM yyyy · HH:mm ZZZZZ"
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let verified, verified.reviewID == review.id {
                    Label("Engine matched · disabled", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                    DisclosureGroup("Standalone sample TOML") {
                        Text(verbatim: verified.toml).font(.caption.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else if !ScheduleDraftCheck.required {
                    Text("Form only · no engine check in this build.").font(.headline)
                } else if message == nil {
                    HStack { ProgressView().controlSize(.small); Text("Checking with the local Preview engine…") }
                }
                Text("In memory only. No file or provider check. Name and AI assistance stay in the demo.")
                if draft.kind == .agent {
                    Text("Prompt shown with normalized line endings and outer whitespace removed.").font(.callout)
                }
                Text("Next three nominal times · \(draft.zone)").font(.headline)
                ForEach(review.slots, id: \.self) { slot in Text(formatter.string(from: slot)).monospacedDigit() }
                Text("After \(formatter.string(from: now)) on the demo clock. Missing local times are skipped; repeated times use the first occurrence. A real timer could catch up immediately when enabled.")
                    .font(.callout).foregroundStyle(.secondary)
                Divider()
                if review.editor.previous != nil {
                    Text(review.editor.saved ? "Compared with saved draft" : "Compared with sample · original unchanged")
                        .font(.headline)
                }
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 9) {
                    ForEach(draft.fields) { field in
                        GridRow(alignment: .top) {
                            Text(field.id).foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 3) {
                                if let old = review.oldValue(for: field) {
                                    Text(verbatim: "Before: \(old)").foregroundStyle(.secondary)
                                    Text(verbatim: "Proposed: \(field.value)").bold()
                                } else { Text(verbatim: field.value) }
                            }.fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }.textSelection(.enabled)
            }.padding().frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
