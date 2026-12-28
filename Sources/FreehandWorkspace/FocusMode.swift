import SwiftUI

/// Focus Mode (FW-011): the sidebar lists work in progress and results awaiting review. Presentation only: the catalog, the
/// search, the tabs and the selection are never changed by it. Pure.
enum FocusMode {
    /// The app's own preference (`UserDefaults.standard`), never Freehand's `config.json`. Off by default.
    static let preference = "FreehandWorkspace.FocusMode"
    static let shortcut = KeyboardShortcut("f", modifiers: [.command, .shift])
    static let shortcutHint = "⇧⌘F"

    /// LIVE, RUNNING, WAITING, QUESTION or UNREAD. STOPPING, ended and a row with no terminal here (saved History only) are left out.
    static func keeps(_ status: TerminalStatus?) -> Bool {
        switch status {
        case .live?, .running?, .waiting?, .question?, .unread?: return true
        case .stopping?, .ended?, nil: return false
        }
    }

    /// A project's rows as `NewSessionRows.split` returned them (search already applied), keeping live matches and saved
    /// scheduled work without a matching terminal, in their order. Nil when nothing is left, so the project is not listed at all.
    static func rows<Top, Rest>(top: [Top], rest: [Rest], topStatus: (Top) -> TerminalStatus?,
                                restStatus: (Rest) -> TerminalStatus?,
                                scheduled: (Rest) -> Bool = { _ in false }) -> (top: [Top], rest: [Rest])? {
        let top = top.filter { keeps(topStatus($0)) }
        let rest = rest.filter { row in
            if let status = restStatus(row) { return keeps(status) }
            return scheduled(row)
        }
        return top.isEmpty && rest.isEmpty ? nil : (top, rest)
    }
}

/// How many rows a project section shows: pages of five, or every row when it is not paged (Focus Mode). Pure.
enum SectionPaging {
    static let pageSize = 5

    static func limit(page: Int, paged: Bool) -> Int { paged ? page * pageSize : .max }

    /// Show more / Show less appear only for a paged section with more than one page.
    static func showsControls(count: Int, paged: Bool) -> Bool { paged && count > pageSize }
}
