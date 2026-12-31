import FreehandCore
import SwiftUI

extension PreviewModel {
    /// Keep ordinary History's display index separate from the strict import index.
    /// The former can corroborate a record but cannot supply prompt content.
    func sampleConversation(for display: UUID,
                            afterRead: @escaping @Sendable () async -> Void = {}) async throws -> ScheduleConversation {
        guard let sampleLoader, !findBusy, display == displayedPage, case .ready = phase, pageError == nil,
              let sample = Conversation.examples.first(where: {
                  $0.project == session.project && $0.title == session.title
              }) else { throw WorkspaceError.journalChanged }
        let loaded = try await sampleLoader.open(session, number: page, afterRead: afterRead)
        guard !findBusy, display == displayedPage, loaded.snapshot == index.snapshot, loaded.range == range,
              loaded.content.messages.allSatisfy({ row in
                  messages.contains { visible in
                      visible.id == row.id && !visible.truncated && visible.turn == row.turn &&
                      visible.role == row.role && visible.queued == row.queued && visible.text.utf8.elementsEqual(row.text.utf8)
                  }
              }) else {
            if sampleLoader.page?.origin === loaded.origin { sampleLoader.revokePage() }
            throw WorkspaceError.journalChanged
        }
        let records = loaded.content.messages.map { row in
            (row.turn, ScheduleSampleEvent(kind: row.role.rawValue, text: row.text, queued: row.queued))
        }
        return ScheduleConversation(sample, records: records, origin: loaded.origin,
                                    alreadyExcluded: loaded.content.excluded)
    }
}

/// Injected by the synthetic home harness only. No live setting or home lookup.
struct ScheduleHistoryPicker: View {
    @ObservedObject var model: PreviewModel
    let book: ScheduleDraftBook
    @State private var request: UUID?
    @State private var route: ScheduleDraftView.Route?
    @State private var notice: String?

    var body: some View {
        HStack {
            if let notice { Text(notice).foregroundStyle(.orange) }
            if request != nil { ProgressView().controlSize(.small) }
            Button("Create schedule…", systemImage: "calendar.badge.plus") {
                notice = nil
                request = model.displayedPage
            }
            .disabled(model.findBusy || model.displayedPage == nil || request != nil || route != nil)
            .fixedSize()
        }
        .task(id: request) {
            guard let display = request else { return }
            defer { if !Task.isCancelled, request == display { request = nil } }
            do {
                let source = try await model.sampleConversation(for: display)
                guard !Task.isCancelled, display == model.displayedPage, request == display else { return }
                if source.messages.isEmpty {
                    notice = "No eligible messages on this page."
                    return
                }
                route = .init(editor: nil, conversation: source)
            } catch {
                if !Task.isCancelled, display == model.displayedPage, request == display {
                    notice = "Page unavailable. Reopen History."
                }
            }
        }
        .onChange(of: model.displayedPage) { _, _ in
            request = nil
            notice = nil
        }
        .sheet(item: $route, onDismiss: { model.sampleLoader?.revokePage() }) { item in
            ScheduleDraftView(book: book, project: item.conversation?.project, now: ScheduleDraft.demoDate, route: item)
        }
        .onDisappear {
            request = nil
            route = nil
            model.sampleLoader?.close()
        }
    }
}
