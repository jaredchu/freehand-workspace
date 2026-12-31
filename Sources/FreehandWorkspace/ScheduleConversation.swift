import SwiftUI

/// Generated samples or strictly filtered synthetic History. Never take a raw transcript.
struct ScheduleConversation {
    struct Message: Identifiable {
        enum Role: String { case request = "You", reply = "Freehand" }
        struct ID: Hashable {
            let page: UUID
            let turn: Int
            let position: Int
        }
        let id: ID
        let role: Role
        let text: String
    }

    /// Held only while composing. A page that ever fails a check must be reopened,
    /// even if the original path or selection subsequently comes back.
    final class Origin: @unchecked Sendable {
        static let warning = "Conversation changed or unavailable. Reopen the page and select messages again."
        private let lock = NSLock()
        private var probe: (@Sendable () -> Bool)?

        init(_ probe: @escaping @Sendable () -> Bool) { self.probe = probe }

        /// Rendering and cancellation consult only the revocation bit, never the filesystem.
        var revoked: Bool { lock.withLock { probe == nil } }

        var current: Bool {
            guard let check = lock.withLock({ probe }) else { return false }
            let valid = check()
            return lock.withLock {
                if !valid { probe = nil }
                return probe != nil
            }
        }

        func recheck() async -> Bool {
            let valid = await Task.detached(priority: .userInitiated) { self.current }.value
            return valid && !Task.isCancelled && !revoked
        }

        func invalidate() { lock.withLock { probe = nil } }
    }

    private let origin: Origin
    var current: Bool { origin.current }
    func revoke() { origin.invalidate() }
    let project, model, effort: String
    let messages: [Message]
    let excluded: Int
    var selected: Set<Message.ID> = []
    var reads: Set<String> = []

    init(_ sample: Conversation, turns: ClosedRange<Int>) {
        let valid = turns.lowerBound >= 1 && turns.upperBound <= sample.turns &&
            turns.upperBound - turns.lowerBound < Conversation.pageSize
        self.init(sample, records: valid ? turns.flatMap { turn in
            sample.sampleEvents(at: turn).map { (turn, $0) }
        } : [], origin: Origin { true })
    }

    init(_ sample: Conversation, records: [(turn: Int, event: ScheduleSampleEvent)], origin: Origin,
         alreadyExcluded: Int = 0) {
        project = sample.project
        model = sample.model
        effort = sample.effort
        self.origin = origin
        let page = UUID()
        messages = records.enumerated().compactMap { position, record in
            record.event.message(page: page, turn: record.turn, position: position)
        }
        excluded = alreadyExcluded + records.count - messages.count
    }

    @MainActor func checkedEditor() async -> ScheduleDraftBook.Editor? {
        guard let candidate, await origin.recheck(), !origin.revoked else { return nil }
        return .init(previous: nil, saved: false, initial: candidate, origin: origin)
    }

    var editor: ScheduleDraftBook.Editor? {
        guard let proposal else { return nil }
        return .init(previous: nil, saved: false, initial: proposal, origin: origin)
    }

    // Selection order never changes prompt order. Use the same literal text for preview and import.
    var prompt: String? {
        let included = messages.filter { selected.contains($0.id) }
        guard !included.isEmpty, included.count == selected.count else { return nil }
        return included.map(\.text).joined(separator: "\n\n")
    }

    var proposal: ScheduleDraft? {
        guard current else { return nil }
        return candidate
    }

    fileprivate var candidate: ScheduleDraft? {
        guard let prompt else { return nil }
        let draft = ScheduleDraft(id: project.lowercased() + "-brief", name: project + " brief",
                                  project: project, prompt: prompt, model: model, effort: effort, reads: reads)
        return draft.errors.isEmpty ? draft : nil
    }
}

struct ScheduleConversationView: View {
    @State var source: ScheduleConversation
    let use: (ScheduleDraftBook.Editor) -> Void
    @State private var anchor = PickerWindow.Anchor()
    @State private var request: UUID?
    private var checking: Bool { request != nil }
    @State private var stale = false
    @Environment(\.dismiss) private var dismiss

    private var selection: some View {
        Group {
            Text("Select messages from this page · newest first").font(.headline)
            if stale {
                Text(ScheduleConversation.Origin.warning).foregroundStyle(.orange)
            } else if source.excluded > 0 {
                Text("\(source.excluded) messages excluded · Check for sensitive text. Replies may be incomplete or outdated.")
                    .foregroundStyle(.secondary)
            } else {
                Text("Only checked text becomes the prompt. Replies may be incomplete or outdated. Check for sensitive text.")
                    .foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(source.messages.reversed()) { message in
                        Toggle(isOn: membership(message.id, in: $source.selected)) {
                            HStack(alignment: .firstTextBaseline) {
                                Text("#\(message.id.turn) · \(message.role.rawValue)")
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                    .frame(width: 115, alignment: .leading)
                                Text(verbatim: message.text).fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }.toggleStyle(.checkbox)
                    }
                }.padding(8)
            }.background(.background, in: RoundedRectangle(cornerRadius: 6))
            HStack {
                Text("Prompt · chronological order").font(.headline)
                Spacer()
                Button("Clear") { source.selected.removeAll() }.disabled(source.selected.isEmpty)
            }
            ScrollView {
                Text(verbatim: source.prompt ?? "Choose a request or reply above.")
                    .font(.callout.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }.frame(height: 80).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            Text("Suggestions: \(source.project) · \(source.model) · \(source.effort)").foregroundStyle(.secondary)
            HStack {
                Text("Read at least one sample:")
                ForEach(ScheduleDraft.documents, id: \.self) { document in
                    Toggle(document, isOn: membership(document, in: $source.reads)).toggleStyle(.checkbox)
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            selection.disabled(checking)
            Divider()
            HStack {
                Button("Cancel") {
                    cancelCheck()
                    dismiss()
                }.keyboardShortcut(.cancelAction)
                Spacer()
                Text("\(source.selected.count) selected").foregroundStyle(.secondary)
                if checking { ProgressView().controlSize(.small) }
                Button("Use in draft") {
                    guard !checking, anchor.begin() else { return }
                    request = UUID()
                }
                    .buttonStyle(.borderedProminent).disabled(checking || stale || source.candidate == nil)
            }
        }.padding()
        .background(PickerWindow(anchor: anchor))
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
            guard let closing = event.object as? NSWindow, closing === anchor.sheet || closing === anchor.parent else { return }
            cancelCheck()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { event in
            if let parent = event.object as? NSWindow, parent === anchor.parent { cancelCheck() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willHideNotification)) { _ in
            // Keep the selection for a fresh, explicit click when the user returns.
            request = nil
        }
        .onDisappear { cancelCheck() }
        .task(id: request) { [token = request] in
            guard let token, request == token, !Task.isCancelled else { return }
            let editor = await source.checkedEditor()
            guard !Task.isCancelled, request == token else { return }
            guard anchor.presented else { cancelCheck(); return }
            request = nil
            if let editor { use(editor) } else { stale = true }
        }
    }

    // Revoke before starting dismissal, even if the filesystem probe cannot be
    // interrupted. Successful handoff clears request first: the editor owns it now.
    private func cancelCheck() {
        guard checking else { return }
        request = nil
        source.revoke()
    }
}

// A retained hosting view may not disappear when its parent window closes.
// Capture the exact sheet and parent on click, without retaining either.
struct PickerWindow: NSViewRepresentable {
    @MainActor final class Anchor {
        weak var view: NSView?
        weak var sheet: NSWindow?
        weak var parent: NSWindow?

        func begin(requireSheet: Bool = true) -> Bool {
            sheet = view?.window
            parent = sheet?.sheetParent
            return requireSheet ? presented : visible
        }

        var visible: Bool {
            guard let sheet else { return false }
            return !NSApp.isHidden && sheet.isVisible && view?.window === sheet
        }

        var presented: Bool {
            guard let sheet, let parent else { return false }
            return visible && parent.attachedSheet === sheet
        }
    }

    let anchor: Anchor
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}
