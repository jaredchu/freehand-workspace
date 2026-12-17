import AppKit
import XCTest
@testable import FreehandWorkspace

final class TerminalPasteTests: XCTestCase {
    @MainActor func testClipboardImageOnlyUsesFormatsFreehandReadsWithoutChangingClipboard() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            board.clearContents()
            // Detection needs only the advertised types. Freehand, not Workspace, validates the bytes.
            let bytes = Data([0, 1, 2])
            XCTAssertTrue(board.setData(bytes, forType: type))
            let generation = board.changeCount
            XCTAssertTrue(FreehandTerminalView.shouldPasteImage(from: board))
            XCTAssertEqual(board.changeCount, generation)
            XCTAssertEqual(board.data(forType: type), bytes)
        }
    }

    @MainActor func testEmptyTextMixedFileAndUnsupportedPastesStayWithSwiftTerm() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertFalse(FreehandTerminalView.shouldPasteImage(from: board))
        XCTAssertTrue(board.setString("first\nsecond", forType: .string))
        XCTAssertFalse(FreehandTerminalView.shouldPasteImage(from: board))
        XCTAssertTrue(board.setData(Data([1]), forType: .png))
        XCTAssertFalse(FreehandTerminalView.shouldPasteImage(from: board))
        board.clearContents()
        XCTAssertTrue(board.setData(Data([1]), forType: .tiff))
        XCTAssertTrue(board.setString("file:///example.png", forType: .fileURL))
        XCTAssertFalse(FreehandTerminalView.shouldPasteImage(from: board))
        board.clearContents()
        XCTAssertTrue(board.setData(Data([1]), forType: .pdf))
        XCTAssertFalse(FreehandTerminalView.shouldPasteImage(from: board))
    }
}
