import FreehandCore
import SwiftUI

/// History pages count backwards from the newest message; the journal index counts forwards.
enum HistoryPages {
    static let size = 30

    static func page(containing position: Int, count: Int) -> Int {
        (count - 1 - position) / size
    }

    static func range(page: Int, count: Int) -> Range<Int> {
        let upper = max(0, count - page * size)
        return max(0, upper - size)..<upper
    }
    /// Search and the outline both re-read the target page under the index's snapshot.
    static func read(containing position: Int, index: JournalIndex, directory: String) throws
        -> (page: Int, messages: [JournalMessage], target: JournalMessage) {
        guard index.entries.indices.contains(position) else { throw WorkspaceError.journalChanged }
        let page = page(containing: position, count: index.entries.count)
        let range = range(page: page, count: index.entries.count)
        let messages = try JournalReader.messages(index, range: range, sessionDirectory: directory)
        return (page, messages, messages[position - range.lowerBound])
    }
}

struct HistoryFindResult: Sendable {
    struct Selection: Equatable, Sendable {
        let messageID: UInt64
        let range: NSRange
        let ordinal: Int
    }

    let requestID = UUID()  // A repeated jump to a single hit should scroll back to it too.
    let search: JournalSearch
    let selection: Selection?
    let page: Int
    let messages: [JournalMessage]

    /// Recheck the journal even when moving between two occurrences on the same page.
    static func read(query: String, index: JournalIndex, directory: String,
                     previous: JournalSearch?, ordinal: Int) throws -> Self {
        let search = try previous ?? JournalSearch.find(query, in: index, sessionDirectory: directory)
        guard let hit = search.hit(at: ordinal) else {
            return Self(search: search, selection: nil, page: 0, messages: [])
        }
        let (page, messages, message) = try HistoryPages.read(containing: hit.position, index: index, directory: directory)
        let highlight = try search.highlight(hit, in: message)
        return Self(search: search, selection: Selection(messageID: message.id, range: highlight, ordinal: ordinal),
                    page: page, messages: messages)
    }
}

struct HistoryFindBar: View {
    @ObservedObject var model: PreviewModel
    @FocusState.Binding var focused: Bool
    let close: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            TextField("Find in conversation", text: $model.findQuery)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onAppear { focused = true }
                .onSubmit { model.find() }
                .onExitCommand(perform: close)
            if model.findBusy {
                ProgressView().controlSize(.small).accessibilityLabel("Searching")
            } else if let result = model.findResult {
                if let selection = result.selection {
                    Text("\(selection.ordinal + 1) of \(result.search.count)").font(WorkspaceType.count)
                } else {
                    Text("No matches").font(WorkspaceType.detail).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 6) {
                Button { model.find(step: -1) } label: { Label("Previous match", systemImage: "chevron.up") }
                    .help("Previous match")
                Button { model.find(step: 1) } label: { Label("Next match", systemImage: "chevron.down") }
                    .help("Next match")
            }
            .disabled(model.findBusy || (model.findResult?.search.count ?? 0) < 2)
            Button(action: close) { Label("Close Find", systemImage: "xmark.circle.fill") }
                .help("Close Find (Esc)")
        }
        .labelStyle(.iconOnly)
        .padding(.horizontal).padding(.vertical, 6)
        if let error = model.findError {
            HStack {
                Text(error).font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Reload and Retry") { model.load(retryFind: true) }
            }.padding(.horizontal).padding(.bottom, 6)
        }
        Divider()
    }
}

/// Apply color without replacing characters or discarding any existing link attributes.
enum HistoryHighlight {
    static func applied(to value: AttributedString, range: NSRange?) -> AttributedString {
        guard let range, let bounds = Range(range, in: value) else { return value }
        var result = value
        result[bounds].backgroundColor = .yellow
        result[bounds].foregroundColor = .black
        return result
    }
}

struct HistoryMessageRow: View, Equatable {
    enum Anchor { case match, prompt }
    let message: JournalMessage
    let highlight: NSRange?
    let targeted: Bool
    let cwd: String

    private var prefix: String { "#\(message.turn)  ›  \(message.queued ? "(queued) " : "")" }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if message.role == .user {
                let body = message.text.isEmpty ? "[context hidden]" : message.text
                let text = HistoryHighlight.applied(to: AttributedString(body), range: highlight)
                Text(AttributedString(prefix) + text).foregroundStyle(.mint)
            } else {
                AssistantResult(text: message.text, truncated: message.truncated, highlight: highlight, cwd: cwd).equatable()
            }
            if message.truncated {
                Text("… shortened for preview").foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if targeted { RoundedRectangle(cornerRadius: 5).fill(.mint.opacity(0.15)).padding(-4) }
        }
        .overlay(alignment: .topLeading) {
            if targeted { Color.clear.frame(height: 1).id(Anchor.prompt).allowsHitTesting(false) }
            if let highlight {
                // Mirror the prefix's wrapping to target the matching line, not the middle of a
                // potentially many-screen message. The visible selectable text stays intact.
                let before = (message.text as NSString).substring(to: highlight.location)
                VStack(spacing: 0) {
                    Text(verbatim: (message.role == .user ? prefix : "") + before + " ")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Color.clear.frame(height: 1).id(Anchor.match)
                }
                .textSelection(.disabled).opacity(0).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}
