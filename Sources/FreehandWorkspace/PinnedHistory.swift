import FreehandCore
import SwiftUI

/// An in-memory reference, never a second terminal or a second selection. Keep the
/// already displayed page; never look up replacement text by title, tab ID or turn.
struct PinnedHistory: Identifiable, Sendable {
    let id = UUID()
    let session: LocalSession
    private let snapshot: FileSnapshot
    let messages: [JournalMessage]
    let range: Range<Int>
    let position: ReadingPosition

    @MainActor init?(model: PreviewModel, position: ReadingPosition?) {
        guard model.canPin else { return nil }
        session = model.session
        snapshot = model.index.snapshot
        messages = model.messages
        range = model.range
        if let position, messages.contains(where: { $0.id == position.messageID }) {
            self.position = position
        } else {
            self.position = ReadingPosition(messageID: messages[0].id, fraction: 0)
        }
    }

    /// Use the latest catalog title after a rename. A replacement or a hidden row
    /// invalidates the reference, independently of search and of the active tab.
    @MainActor func current(in store: SessionStore) -> LocalSession? {
        guard store.configured, store.configWarning == nil else { return nil }
        var matches = store.sessions.lazy.filter { $0.id == session.id }.makeIterator()
        guard let match = matches.next(), matches.next() == nil,
              match.withTitle(nil) == session.withTitle(nil), !store.isHidden(match) else { return nil }
        return match
    }

    func unchanged() -> Bool {
        JournalReader.isCurrent(snapshot, sessionDirectory: session.directory)
    }

    /// Reserve space for the terminal controls. Collapse rather than overlaying the PTY.
    static func width(available: CGFloat) -> CGFloat? {
        guard available >= 700 else { return nil }
        return min(560, max(280, (available * 0.40).rounded()))
    }
}

extension PreviewModel {
    var canPin: Bool {
        guard case .ready = phase, pageError == nil, !messages.isEmpty, range.count == messages.count else { return false }
        return zip(index.entries[range], messages).allSatisfy { $0.offset == $1.id }
    }
}

/// The two columns wrap lines differently. Start at the first visible message and
/// approximate its fractional offset, then let the reference scroll independently.
struct ReadingPosition: Equatable, Sendable {
    let messageID: UInt64
    let fraction: CGFloat

    static func first(in frames: [UInt64: CGRect]) -> Self? {
        guard let first = frames.filter({ $0.value.maxY > 0 && $0.value.height > 0 })
            .min(by: { $0.value.minY < $1.value.minY }) else { return nil }
        return Self(messageID: first.key, fraction: max(0, -first.value.minY / first.value.height))
    }
}

struct HistoryFrames: PreferenceKey {
    static let defaultValue: [UInt64: CGRect] = [:]
    static func reduce(value: inout [UInt64: CGRect], nextValue: () -> [UInt64: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct PinnedHistoryPane: View {
    let pin: PinnedHistory
    let title: String
    let close: () -> Void
    private enum Anchor { case start }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label(title, systemImage: "pin.fill").font(WorkspaceType.title).lineLimit(1).help(title)
                Spacer()
                Button(action: close) { Label("Unpin history", systemImage: "xmark.circle.fill") }
                    .buttonStyle(.plain).labelStyle(.iconOnly).help("Unpin history")
            }.padding([.horizontal, .top])
            Text("Pinned · messages \(pin.range.lowerBound + 1)–\(pin.range.upperBound)")
                .font(WorkspaceType.count).foregroundStyle(.secondary).padding(.horizontal).padding(.bottom, 8)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(pin.messages) { message in
                            HistoryMessageRow(message: message, highlight: nil, targeted: false, cwd: pin.session.cwd).equatable()
                                .overlay(alignment: .topLeading) {
                                    if pin.position.messageID == message.id {
                                        GeometryReader { geometry in
                                            VStack(spacing: 0) {
                                                Color.clear.frame(height: geometry.size.height * pin.position.fraction)
                                                Color.clear.frame(height: 1).id(Anchor.start)
                                            }
                                        }.allowsHitTesting(false).accessibilityHidden(true)
                                    }
                                }
                        }
                    }
                    .font(ConversationTypography.historyFont)
                    .textSelection(.enabled)
                    .padding(14)
                }
                .background(Color(white: 0.08))
                .environment(\.colorScheme, .dark)
                .task(id: pin.id) {
                    await Task.yield()
                    if !Task.isCancelled { proxy.scrollTo(Anchor.start, anchor: .top) }
                }
            }
        }
    }
}
