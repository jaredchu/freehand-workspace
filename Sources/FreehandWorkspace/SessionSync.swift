import Foundation
import FreehandCore

/// Finds the session a new-session tab's Freehand created, for display only. Freehand 0.1.5 creates
/// `sessions/<id>/session.json` (absolute `cwd`, `interactive: true`) after its trust prompt, before the first message,
/// and writes the title later; it never tells the app the ID. So the controller snapshots the session names before
/// launch and, while the tab lives, looks only at names created since: one directory listing per round, and only those
/// new `session.json` files are read. Nothing is written, no journal is read and terminal output is never parsed.
///
/// A match is a new, readable, interactive session whose `cwd` is exactly the launch folder. Exactly one match (with
/// every new name readable) is shown as the tab's session; anything else (none yet, two after `/new`, another Freehand
/// started in the same folder) shows nothing. This is a correlation, not proof, and it never grants launch, stop or
/// reservation authority.
enum NewSessionSync {
    struct Request: Sendable {
        let home: FreehandHome
        /// The plan's canonical launch folder.
        let folder: String
        /// Session names that existed before launch. Never claimed.
        let known: Set<String>
        /// New names already found to belong elsewhere (another folder, or not interactive). Not read again.
        let unrelated: Set<String>
        /// When set, only these names can still be claimed (an ended tab fenced by a later launch).
        var limit: Set<String>? = nil
    }

    struct Result: Equatable, Sendable {
        /// Matching sessions by ID, without `lastActivity`, so journal writes do not count as changes.
        var matches: [LocalSession] = []
        /// New names found to belong elsewhere.
        var unrelated: Set<String> = []
        /// Every new name was read. False while one is still being written (retried next round) or over the limit.
        var complete = true

        /// The one session to show, when it is unambiguous.
        var unique: LocalSession? { complete && matches.count == 1 ? matches[0] : nil }
    }

    /// New names read per round at most.
    static let maxCandidates = 50

    /// Nil when the sessions folder could not be listed. Blocking: call it off the main thread.
    static func scan(_ request: Request, list: (FreehandHome) throws -> Set<String>,
                     load: (FreehandHome, String) throws -> LocalSession) -> Result? {
        guard let names = try? list(request.home) else { return nil }
        let fresh = names.subtracting(request.known).subtracting(request.unrelated)
            .filter { SessionID.isValid($0) && request.limit?.contains($0) != false }.sorted()
        var result = Result()
        result.complete = fresh.count <= maxCandidates
        for id in fresh.prefix(maxCandidates) {
            // Missing or half-written metadata: not known yet, so nothing can be called unique this round.
            guard let session = try? load(request.home, id) else {
                result.complete = false
                continue
            }
            if session.interactive == false || FolderPath.normalized(session.cwd) != request.folder {
                result.unrelated.insert(id)
            } else if session.interactive == true {
                result.matches.append(LocalSession(id: session.id, cwd: session.cwd, project: session.project,
                                                   title: session.title, interactive: session.interactive,
                                                   lastActivity: nil, directory: session.directory))
            } else {
                result.complete = false  // no `interactive` yet
            }
        }
        return result
    }
}

/// A project's rows for its new-session tabs, newest first, then its other sessions. A tab whose created session was
/// found and is among this project's (matching) sessions shows that session's row in its place, so the session is
/// listed once and first. Otherwise the tab keeps its placeholder row, unless the found session is listed elsewhere
/// (another project, or filtered out by the search), so a session never has both.
enum NewSessionRows {
    struct Top: Identifiable {
        let tab: EmbeddedTerminal
        /// The listed session shown for this tab, or nil for the placeholder.
        let session: LocalSession?
        var id: String { tab.id }
    }

    /// `tabs` in opening order; `sessions` as the catalog lists them; `listed`: session IDs listed anywhere.
    static func split(tabs: [EmbeddedTerminal], sessions: [LocalSession],
                      listed: Set<String>) -> (top: [Top], rest: [LocalSession]) {
        var used = Set<String>()
        var top: [Top] = []
        for tab in tabs.reversed() {
            if let id = tab.discovered?.id {
                if !used.contains(id), let session = sessions.first(where: { $0.id == id }) {
                    used.insert(id)
                    top.append(Top(tab: tab, session: session))
                    continue
                }
                if listed.contains(id) { continue }
            }
            top.append(Top(tab: tab, session: nil))
        }
        return (top, sessions.filter { !used.contains($0.id) })
    }

    /// New-session tabs a project lists (rows and header counts): launched in its folder (`isNewSession`), minus any whose
    /// found session `isHidden` says config.json hides, also before the catalog lists it. Their terminals stay in the tab
    /// strip and footer menu.
    static func tabs(_ terminals: [EmbeddedTerminal], in info: FolderInfo,
                     isHidden: (LocalSession) -> Bool) -> [EmbeddedTerminal] {
        terminals.filter { $0.isNewSession(in: info) && !($0.discovered.map(isHidden) ?? false) }
    }
}

/// Keeps the sidebar selection on the session found for the shown new-session tab, so closing that tab shows the
/// session's history rather than whatever was selected before the launch. Pure.
enum NewSessionSelection {
    struct Followed: Equatable {
        let tab: String
        let ref: LocalSession.Ref
    }

    struct State: Equatable {
        var selection: LocalSession.Ref?
        /// The selection taken from a shown new-session tab's found session, while it still is.
        var followed: Followed?
    }

    /// `shownFresh`: the shown tab's ID when it is a new-session tab (nil for History or a resumed tab: nothing changes).
    /// `found`: its found session's reference, only when the sidebar lists it. When a followed tab loses its match (it
    /// became ambiguous), a selection still taken from it is cleared rather than left naming an unrelated session.
    static func update(_ state: State, shownFresh tab: String?, found: LocalSession.Ref?) -> State {
        guard let tab else { return state }
        if let found { return State(selection: found, followed: Followed(tab: tab, ref: found)) }
        guard let followed = state.followed, followed.tab == tab else { return state }
        return State(selection: state.selection == followed.ref ? nil : state.selection, followed: nil)
    }
}
