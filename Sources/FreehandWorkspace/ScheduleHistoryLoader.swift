import Foundation
import FreehandCore

/// Offline lifecycle harness; opt-in for synthetic History only. No default home.
@MainActor
final class ScheduleHistoryLoader {
    struct Page {
        let content: ScheduleJournalPage
        let snapshot: FileSnapshot
        let range: Range<Int>
        let origin: ScheduleConversation.Origin
    }

    private let home: FreehandHome
    private(set) var cache: ScheduleSession?
    private var work: Task<(ScheduleSession, ScheduleJournalPage), Error>?
    private var request = UUID()
    private(set) var page: Page?

    init(home: FreehandHome) { self.home = home }

    deinit {
        work?.cancel()
        page?.origin.invalidate()
    }

    func close() {
        revokePage()
        cache = nil
    }

    func revokePage() {
        request = UUID()
        work?.cancel()
        work = nil
        page?.origin.invalidate()
        page = nil
    }

    /// Revoke the previous selection immediately, not when the next read finishes.
    /// A cancelled or late completion must not clear the new page or seed its cache.
    func open(_ session: LocalSession, number: Int,
              beforePublish: () -> Void = {},
              afterRead: @escaping @Sendable () async -> Void = {}) async throws -> Page {
        try Task.checkCancellation()
        revokePage()
        // Keep the last validated candidate during overlapping same-session requests.
        // ScheduleSession.open still rechecks the metadata and both file snapshots.
        if cache?.stamp.directory.utf8.elementsEqual(session.directory.utf8) != true { cache = nil }
        let previous = cache
        let token = request, home = home
        let reader = Task.detached(priority: .userInitiated) {
            let source = try ScheduleSession.open(home: home, session: session, cached: previous)
            let count = source.index.entries.count
            guard number >= 0, count > 0, number <= (count - 1) / HistoryPages.size else {
                throw ScheduleJournalPage.Failure.invalidRange
            }
            let content = try source.read(HistoryPages.range(page: number, count: count))
            await afterRead()
            try Task.checkCancellation()
            guard source.stamp.current else { throw WorkspaceError.journalChanged }
            return (source, content)
        }
        work = reader
        let result = await withTaskCancellationHandler(operation: { await reader.result }, onCancel: { reader.cancel() })
        if case .success = result { beforePublish() }
        guard token == request else { throw CancellationError() }
        work = nil
        cache = nil
        try Task.checkCancellation()
        let (source, content) = try result.get()
        let stamp = source.stamp
        let loaded = Page(content: content, snapshot: source.index.snapshot,
                          range: HistoryPages.range(page: number, count: source.index.entries.count),
                          origin: .init { stamp.current })
        cache = source
        page = loaded
        return loaded
    }
}
