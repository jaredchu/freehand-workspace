import SwiftUI

/// Only generated History has this type. Never take a local session, tool event or transcript.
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

        var current: Bool {
            lock.withLock {
                guard probe?() == true else { probe = nil; return false }
                return true
            }
        }

        func invalidate() { lock.withLock { probe = nil } }
    }

    private let origin: Origin
    var current: Bool { origin.current }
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
    @State private var stale = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Select messages from this page · newest first").font(.headline)
            if stale {
                Text(ScheduleConversation.Origin.warning).foregroundStyle(.orange)
            } else if source.excluded > 0 {
                Text("\(source.excluded) events excluded · No tools or attachments. Check for sensitive text and old results in replies.")
                    .foregroundStyle(.secondary)
            } else {
                Text("Only checked text becomes the prompt. Replies may contain old results. No transcript, tools or permissions are imported.")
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
            Divider()
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Text("\(source.selected.count) selected").foregroundStyle(.secondary)
                Button("Use in draft") {
                    if let editor = source.editor { use(editor) }
                    else { stale = !source.current }
                }.buttonStyle(.borderedProminent).disabled(stale || source.candidate == nil)
            }
        }.padding()
    }
}
