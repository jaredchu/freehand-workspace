import FreehandCore
import SwiftUI

extension PreviewModel {
    /// The disposable home owns exactly two fictional roots. No basename, title,
    /// working-directory fallback, project discovery or filesystem normalization.
    private var sampleProject: String? {
        guard session.interactive == true, let path = session.project,
              path.utf8.elementsEqual(session.cwd.utf8) else { return nil }
        return ScheduleDraft.projects.first { path.utf8.elementsEqual((home.path + "/" + $0).utf8) }
    }

    /// Keep ordinary History's display index separate from the strict import index.
    /// The former can corroborate a record but cannot supply prompt content.
    func sampleConversation(for display: UUID,
                            afterRead: @escaping @Sendable () async -> Void = {}) async throws -> ScheduleConversation {
        guard let sampleLoader, !findBusy, display == displayedPage, case .ready = phase, pageError == nil,
              let project = sampleProject else { throw WorkspaceError.journalChanged }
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
        // Use only sample defaults for model and effort. Never copy a session title,
        // path, config, trust decision or permissions into the proposal.
        let preset = Conversation(project: project, title: "", turns: 0)
        return ScheduleConversation(preset, records: records, origin: loaded.origin,
                                    alreadyExcluded: loaded.content.excluded)
    }
}

/// Injected by the synthetic home harness only. No live setting or home lookup.
struct ScheduleHistoryPicker: View {
    @ObservedObject var model: PreviewModel
    let book: ScheduleDraftBook
    var afterRead: @Sendable () async -> Void = {}
    private struct Request: Equatable {
        let id = UUID() // Reopening the same display is still a different attempt.
        let display: UUID
    }
    @State private var anchor = PickerWindow.Anchor()
    @State private var request: Request?
    @State private var route: ScheduleDraftView.Route?
    @State private var notice: String?

    var body: some View {
        HStack {
            if let notice { Text(notice).foregroundStyle(.orange) }
            if request != nil {
                ProgressView().controlSize(.small)
                Button("Cancel") { cancelLoad() }.keyboardShortcut(.cancelAction)
            } else {
                Button("Create schedule…", systemImage: "calendar.badge.plus") {
                    guard let display = model.displayedPage, request == nil,
                          anchor.begin(requireSheet: false) else { return }
                    notice = nil
                    request = Request(display: display)
                }
                .disabled(model.findBusy || model.displayedPage == nil || route != nil)
                .fixedSize()
            }
        }
        .background(PickerWindow(anchor: anchor))
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
            if let window = event.object as? NSWindow, window === anchor.sheet { close() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willHideNotification)) { _ in
            cancelLoad()
        }
        .task(id: request) { [token = request] in
            guard let token, token == request, !Task.isCancelled else { return }
            defer { if request == token { request = nil } }
            do {
                let source = try await model.sampleConversation(for: token.display, afterRead: afterRead)
                guard !Task.isCancelled, token.display == model.displayedPage, request == token,
                      anchor.visible else { source.revoke(); return }
                if source.messages.isEmpty {
                    notice = "No eligible messages on this page."
                    return
                }
                route = .init(editor: nil, conversation: source)
            } catch {
                if !Task.isCancelled, token.display == model.displayedPage, request == token, anchor.visible {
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
        .onDisappear { close() }
    }

    private func cancelLoad() {
        guard request != nil else { return }
        request = nil
        model.sampleLoader?.revokePage()
    }

    private func close() {
        request = nil
        route = nil
        model.sampleLoader?.close()
    }
}
