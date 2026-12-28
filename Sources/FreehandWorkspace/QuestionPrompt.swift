import SwiftTerm

/// Freehand 0.2.0 keeps requests in memory. Its session lock can't distinguish a blocking
/// question from work, and a nonblocking request can still be open *after* a turn ends.
enum QuestionPrompt: Equatable, Sendable {
    case waiting, question

    /// SwiftTerm copies cells under its lock. Inspect only a bounded region above the live
    /// cursor, never the scrolled viewport. Only the kind leaves this off-main-thread check.
    static func sample(_ view: FreehandTerminalView) -> Self? {
        guard let grid = view.terminalContentSnapshot(region: .rows(0..<0)),
              grid.dimensions.cols <= 512, grid.cursorRow > grid.liveTopRow else { return nil }
        let start = max(grid.liveTopRow, grid.cursorRow - 32)
        guard let screen = view.terminalContentSnapshot(region: .rows(start..<grid.cursorRow)),
              screen.bufferKind == grid.bufferKind, screen.liveTopRow == grid.liveTopRow,
              screen.cursorRow == grid.cursorRow, screen.dimensions == grid.dimensions else { return nil }

        // The input editor is 1–12 lines high. Only consider a banner immediately above
        // its top rule, not examples in the log, text in the editor, or an old prompt.
        let rows = screen.rows
        guard let rule = rows.indices.suffix(12).last(where: { index in
            let cells = rows[index].cells
            return cells.count >= 12 && cells.allSatisfy { $0.text == "─" }
        }), rule > 0 else { return nil }
        let banner = rows[..<rule]
        // F2 opens the answer editor. The heading stays, but the hint changes and
        // options can occupy several rows. Either hint can wrap across a line break.
        let tail = banner.suffix(2).map(\.text).joined()
        guard tail.hasSuffix("F2 to answer") || tail.hasSuffix("F3 skip request · Esc back") else { return nil }
        for row in banner.reversed() {
            guard row.cells.count > 1, row.cells[1].text == "◆", row.cells[1].attribute.style.contains(.bold) else { continue }
            if row.text.hasPrefix(" ◆ Waiting for your answer ") { return .waiting }
            if row.text.hasPrefix(" ◆ Question for you ") { return .question }
        }
        return nil
    }
}
