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

    let project, model, effort: String
    let messages: [Message]
    let excluded: Int
    var selected: Set<Message.ID> = []
    var reads: Set<String> = []

    init(_ sample: Conversation, turns: ClosedRange<Int>) {
        project = sample.project
        model = sample.model
        effort = sample.effort
        guard turns.lowerBound >= 1, turns.upperBound <= sample.turns,
              turns.upperBound - turns.lowerBound < Conversation.pageSize else {
            messages = []
            excluded = 0
            return
        }
        let page = UUID()
        var visible: [Message] = []
        var skipped = 0
        for turn in turns {
            for (position, event) in sample.sampleEvents(at: turn).enumerated() {
                if let message = event.message(page: page, turn: turn, position: position) {
                    visible.append(message)
                } else {
                    skipped += 1
                }
            }
        }
        messages = visible
        excluded = skipped
    }

    // Selection order never changes prompt order. Use the same literal text for preview and import.
    var prompt: String? {
        let included = messages.filter { selected.contains($0.id) }
        guard !included.isEmpty, included.count == selected.count else { return nil }
        return included.map(\.text).joined(separator: "\n\n")
    }

    var proposal: ScheduleDraft? {
        guard let prompt else { return nil }
        let draft = ScheduleDraft(id: project.lowercased() + "-brief", name: project + " brief",
                                  project: project, prompt: prompt, model: model, effort: effort, reads: reads)
        return draft.errors.isEmpty ? draft : nil
    }
}

struct ScheduleConversationView: View {
    @State var source: ScheduleConversation
    let use: (ScheduleDraft) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Select messages from this page · newest first").font(.headline)
            if source.excluded > 0 {
                Text("\(source.excluded) events excluded · No tool output, attachments or internal data. Check selected text for sensitive details.")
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
                Button("Use in draft") { if let draft = source.proposal { use(draft) } }
                    .buttonStyle(.borderedProminent).disabled(source.proposal == nil)
            }
        }.padding()
    }
}
