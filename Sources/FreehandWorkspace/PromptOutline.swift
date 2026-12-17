import FreehandCore
import SwiftUI

/// The outline holds only the existing index. Each visible row requests one short preview;
/// serial reads bound simultaneous decoding during fast scrolling, even for very long lines.
actor PromptReader {
    func preview(turn: Int, index: JournalIndex, directory: String) throws -> String {
        try Task.checkCancellation()
        guard let position = index.promptPosition(turn: turn) else { throw WorkspaceError.journalChanged }
        let messages = try JournalReader.messages(index, range: position..<(position + 1),
                                                  sessionDirectory: directory, maxCharacters: 140)
        guard let message = messages.first else { throw WorkspaceError.journalChanged }
        let first = message.text.prefix { !$0.isNewline }
        let text = TextSafety.singleLine(String(first))
        return text.isEmpty ? "[No visible first line]" : text
    }
}

struct PromptOutline: View {
    @ObservedObject var model: PreviewModel
    @Binding var presented: Bool
    @State private var reader = PromptReader()
    @State private var number = ""
    @State private var requested: Int?
    @State private var invalid = false
    @State private var problem: String?
    @FocusState private var focused: Bool

    static func parse(_ input: String, count: Int) -> Int? {
        let value = input.trimmingCharacters(in: .whitespaces)
        guard value.allSatisfy({ $0.isASCII && $0.isNumber }), let turn = Int(value),
              turn > 0, turn <= count else { return nil }
        return turn
    }

    private func submit() {
        guard problem == nil, requested == nil else { return }
        requested = Self.parse(number, count: model.index.turnCount)
        invalid = requested == nil
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Prompt outline").font(WorkspaceType.title)
                Spacer()
                Button { presented = false } label: { Label("Close outline", systemImage: "xmark.circle.fill") }
                    .buttonStyle(.plain).labelStyle(.iconOnly).help("Close outline (Esc)")
            }
            HStack {
                TextField("Turn number (1–\(model.index.turnCount))", text: $number)
                    .textFieldStyle(.roundedBorder).focused($focused).onSubmit(submit)
                    .onChange(of: number) { invalid = false }
                Button("Go", action: submit)
                if requested != nil { ProgressView().controlSize(.small) }
            }
            .disabled(requested != nil || problem != nil)
            if invalid {
                Text("Enter a turn from 1 to \(model.index.turnCount).")
                    .foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading)
            }
            if let problem {
                Text(problem).foregroundStyle(.secondary)
                Button("Reload History") { presented = false; model.load() }
                Spacer()
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(1..<(model.index.turnCount + 1), id: \.self) { turn in
                                PromptRow(turn: turn, index: model.index, directory: model.session.directory, reader: reader,
                                          choose: { requested = turn }, failed: { problem = $0 })
                            }
                        }
                    }
                    .disabled(requested != nil)
                    .onAppear {
                        if let current = model.promptTarget?.turn ?? model.visibleTurns?.lowerBound {
                            proxy.scrollTo(current, anchor: .center)
                        }
                    }
                }
            }
        }
        .padding(14).frame(width: 410, height: 390)
        .onAppear { focused = true }
        .onExitCommand { presented = false }
        .task(id: requested) {
            guard let requested else { return }
            do {
                try await model.jump(to: requested, whilePresented: { presented && problem == nil })
                presented = false
            } catch is CancellationError {
                // The user dismissed the outline or navigated away.
            } catch {
                problem = describe(error)
                self.requested = nil
            }
        }
    }
}

private struct PromptRow: View {
    let turn: Int
    let index: JournalIndex
    let directory: String
    let reader: PromptReader
    let choose: () -> Void
    let failed: (String) -> Void
    @State private var preview: String?
    @State private var hovered = false

    var body: some View {
        Button(action: choose) {
            HStack {
                Text("#\(turn)").font(WorkspaceType.count).foregroundStyle(.secondary).frame(width: 64, alignment: .trailing)
                Text(verbatim: preview ?? "…").lineLimit(1)
                Spacer(minLength: 0)
            }
            .frame(height: 26)
            .background(hovered ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .task(id: turn) {
            do {
                let text = try await reader.preview(turn: turn, index: index, directory: directory)
                if !Task.isCancelled { preview = text }
            } catch {
                if !Task.isCancelled { failed(describe(error)) }
            }
        }
    }
}
