import SwiftUI

struct ScheduleDraftView: View {
    struct Route: Identifiable {
        let id = UUID()
        let editor: ScheduleDraftBook.Editor?
        var conversation: ScheduleConversation? = nil
    }

    let book: ScheduleDraftBook
    let project: String?
    let now: Date
    @Environment(\.dismiss) private var dismiss
    @State private var conversation: ScheduleConversation?
    @State private var editor: ScheduleDraftBook.Editor?
    @State private var value: ScheduleDraft
    @State private var review: ScheduleDraftBook.Review?
    @State private var verified: ScheduleDraftCheck?
    @State private var anchor = PickerWindow.Anchor()
    @State private var reviewing: UUID?
    @State private var busy = false // Only unlock or an explicitly approved save.
    @State private var creating = false
    @State private var passphrase = ""
    @State private var repeated = ""
    @State private var discard = false
    @State private var message: String?

    init(book: ScheduleDraftBook, project: String?, now: Date, route: Route) {
        self.book = book
        self.project = project
        self.now = now
        _conversation = State(initialValue: route.conversation)
        _editor = State(initialValue: route.editor)
        _value = State(initialValue: route.editor?.initial ?? ScheduleDraft())
    }

    private var title: String {
        if conversation != nil && !book.locked { return "Create schedule from sample" }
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
            if book.locked { unlockForm }
            else if let conversation {
                ScheduleConversationView(source: conversation) { imported in
                    guard !book.locked else { return }
                    self.conversation = nil
                    open(imported)
                }
            }
            else if let review {
                comparison(review).task(id: review.id) { await check(review) }
            }
            else if let editor { form(editor).id(editor.id).disabled(reviewing != nil) }
            else { library }
            if conversation == nil || book.locked {
                Divider()
                if let message { Text(message).font(.callout).padding([.horizontal, .top], 12) }
                footer.padding(12)
            }
        }
        .frame(width: 580, height: 570)
        .background(PickerWindow(anchor: anchor))
        .task(id: reviewing) { [token = reviewing, draft = value] in
            guard let token, token == reviewing, let editor, !Task.isCancelled else { return }
            let result = await book.checkedReview(draft, in: editor, now: now)
            guard token == reviewing else { return }
            reviewing = nil
            guard !Task.isCancelled, anchor.presented, self.editor?.id == editor.id, !book.locked else { return }
            review = result
            if result == nil {
                message = editor.revoked ? ScheduleConversation.Origin.warning : "Could not preview this schedule. Check the form."
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willHideNotification)) { _ in
            cancelReview()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
            guard let closing = event.object as? NSWindow, closing === anchor.sheet || closing === anchor.parent else { return }
            cancelReview()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { event in
            if let parent = event.object as? NSWindow, parent === anchor.parent { cancelReview() }
        }
        .onDisappear { cancelReview() }
        .disabled(busy)
        .interactiveDismissDisabled(editor != nil || busy)
        .alert("Discard unsaved changes?", isPresented: $discard) {
            Button("Keep editing", role: .cancel) {}
            Button("Discard", role: .destructive) { dismiss() }
        }
    }

    // Never cancel or imply rollback of an already approved disk write.
    private func cancelReview() {
        guard !busy, reviewing != nil || review != nil else { return }
        reviewing = nil
        review = nil
        verified = nil
        message = nil
    }

    @MainActor private func check(_ current: ScheduleDraftBook.Review) async {
        guard book.requiresLegacyCheck else { return }
        do {
            let result = try await ScheduleDraftCheck.validate(current)
            guard !Task.isCancelled, current.id == review?.id else { return }
            verified = result
        } catch {
            guard !Task.isCancelled, current.id == review?.id else { return }
            guard !current.editor.revoked else { message = ScheduleConversation.Origin.warning; return }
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
        !book.requiresLegacyCheck || verified?.reviewID == current.id
    }

    private func open(_ next: ScheduleDraftBook.Editor) {
        value = next.initial
        message = nil
        editor = next
    }

    private var unlockForm: some View {
        Form {
            Section("Encrypted sample library") {
                Picker("Library", selection: $creating) {
                    Text("Open existing").tag(false)
                    Text("Create new").tag(true)
                }.pickerStyle(.segmented)
                SecureField("Passphrase", text: $passphrase)
                if creating { SecureField("Repeat passphrase", text: $repeated) }
                Text("Use a unique passphrase of at least 12 characters. There is no reset. Lock after use. Only save fictional samples.")
            }
            Section("Preview folder") {
                Text(verbatim: book.folder ?? "").textSelection(.enabled)
                Text("Create starts an empty library in memory. Nothing is written until your first verified save. No timer changes.")
            }
        }.formStyle(.grouped)
    }

    @MainActor private func unlock() async {
        defer { busy = false; passphrase = ""; repeated = "" }
        do {
            try await book.unlock(password: passphrase, create: creating)
            message = creating ? "Ready for the first encrypted save." : nil
        } catch {
            message = "Could not open library. Check the private folder, mode and passphrase. No files changed."
        }
    }

    @MainActor private func save(_ current: ScheduleDraftBook.Review) async {
        defer { busy = false }
        do {
            if book.persistent { try await book.persist(current, checked: verified) }
            else if !(await book.checkedSave(current)) { throw ScheduleDraftStore.Failure.conflict }
            message = "Saved \(current.proposed.id) · Disabled. No timer changed."
            review = nil
            verified = nil
            editor = nil
        } catch ScheduleDraftStore.Failure.uncertain {
            message = "Save could not be confirmed. Lock and reopen to check before another edit."
        } catch where current.editor.revoked {
            message = ScheduleConversation.Origin.warning
            verified = nil
        } catch ScheduleDraftStore.Failure.conflict {
            message = "Library changed or busy. Copy any edits, cancel, then lock and reopen before reviewing again."
        } catch ScheduleDraftStore.Failure.size {
            message = "The encrypted library exceeds 4 MiB. No changes saved."
        } catch {
            message = "Could not recheck or save. Check the Preview engine and private folder."
        }
    }

    private var library: some View {
        List {
            Text(book.persistent ? "Encrypted · All sample projects. Review a previous version before saving it again." : "All projects · In memory for this demo window only. Drafts never run.")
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
                    if let prior = book.restore(draft) {
                        Button("Previous…") {
                            open(prior)
                            review = book.review(prior.initial, in: prior, now: now)
                        }.buttonStyle(.bordered)
                    }
                    Button("Edit draft") { open(book.edit(draft)) }.buttonStyle(.bordered)
                }.padding(.vertical, 5)
            }
        }
    }

    private var footer: some View {
        HStack {
            if busy {
                ProgressView().controlSize(.small)
                Text(book.locked ? "Opening library…" : "Rechecking and saving…")
                Spacer()
            } else if reviewing != nil {
                Button("Cancel review") { cancelReview() }.keyboardShortcut(.cancelAction)
                Spacer()
                ProgressView().controlSize(.small)
                Text("Checking draft…")
            } else if book.locked {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(creating ? "Create library" : "Unlock") {
                    guard !busy else { return }
                    busy = true
                    message = nil
                    Task { await unlock() }
                }.disabled(passphrase.count < 12 || (creating && !passphrase.utf8.elementsEqual(repeated.utf8)))
                    .buttonStyle(.borderedProminent)
            } else if let review {
                Button("Back") { cancelReview() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save disabled draft") {
                    guard !busy, self.review?.id == review.id, canSave(review) else { return }
                    busy = true
                    message = nil
                    Task { await save(review) }
                }.disabled(!canSave(review)).buttonStyle(.borderedProminent)
            } else if let editor {
                Button("Cancel") {
                    if editor.requiresDiscardConfirmation(value) { discard = true } else { dismiss() }
                }.keyboardShortcut(.cancelAction)
                Spacer()
                let errors = book.errors(value, in: editor)
                if let first = errors.first {
                    Text(first).foregroundStyle(.secondary).font(.callout).lineLimit(2).help(errors.joined(separator: "\n"))
                }
                Button("Review draft") {
                    guard !busy, reviewing == nil, anchor.begin() else { return }
                    message = nil
                    reviewing = UUID()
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
                TextField("Grace (minutes)", text: $value.grace)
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
                } else if !book.requiresLegacyCheck {
                    Label("Native Swift preview · disabled", systemImage: "calendar.badge.clock").font(.headline)
                    Text(draft.kind == .agent ? "AI agent · Would start a new Freehand session with the reviewed inputs."
                                              : "Script · Would run directly without an AI session.")
                } else if message == nil {
                    HStack { ProgressView().controlSize(.small); Text("Checking with the local Preview engine…") }
                }
                Text(book.persistent ? "Encrypted on save · keeps one previous version per draft. No file or provider check. No registration." : "In memory only. No file or provider check. Name and AI assistance stay in the demo.")
                if draft.kind == .agent {
                    Text("Prompt shown with normalized line endings and outer whitespace removed.").font(.callout)
                }
                Text("Next three nominal times · \(draft.zone)").font(.headline)
                ForEach(review.slots, id: \.self) { slot in Text(formatter.string(from: slot)).monospacedDigit() }
                Text("After \(formatter.string(from: review.clock)) on the demo clock. Missing times are skipped; repeated times use the first occurrence.")
                    .font(.callout).foregroundStyle(.secondary)
                Text(book.requiresLegacyCheck ? "A legacy timer could catch up immediately when enabled."
                                              : "Future slots only. No catch-up on activation. Saving this draft never schedules a run.")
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

extension View {
    func membership<Key: Hashable>(_ key: Key, in set: Binding<Set<Key>>) -> Binding<Bool> {
        Binding(get: { set.wrappedValue.contains(key) }, set: { selected in
            if selected { set.wrappedValue.insert(key) } else { set.wrappedValue.remove(key) }
        })
    }
}
