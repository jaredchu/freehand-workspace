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

extension TerminalPasteTests {
    @MainActor func testDropUsesOnlyLocalFileURLsInOrderWithoutReadingFiles() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let paths = ["/Example/one two.pdf", "/Example/it's 50% #1.png", "/Example/Thư mục/"]
        XCTAssertTrue(board.writeObjects(paths.map { NSURL(fileURLWithPath: $0, isDirectory: $0.hasSuffix("/")) }))
        let generation = board.changeCount
        XCTAssertEqual(ChatFileDrop.pastes(from: board),
                       ["'/Example/one two.pdf' ", "\"/Example/it's 50% #1.png\" ", "'/Example/Thư mục/' "])
        XCTAssertEqual(board.changeCount, generation)
        XCTAssertEqual(ChatFileDrop.paste(for: "file://localhost/tmp/%24%28example%29"), "'/tmp/$(example)' ")
    }

    @MainActor func testMixedDropsFailAsAUnitAndNeverUseFallbackTextOrPreviews() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func item(_ path: String? = nil) -> NSPasteboardItem {
            let item = NSPasteboardItem()
            if let path { item.setString(path, forType: .fileURL) }
            item.setString("not a file", forType: .string)
            item.setData(Data([1]), forType: .png)
            return item
        }
        XCTAssertNil(ChatFileDrop.pastes(from: board))
        for invalid in [nil, "file:///bad%0Aname", "https://example.org/"] as [String?] {
            board.clearContents()
            XCTAssertTrue(board.writeObjects([item("file:///first.txt"), item(invalid)]))
            XCTAssertNil(ChatFileDrop.pastes(from: board))
        }
        board.clearContents()
        XCTAssertTrue(board.writeObjects([item("file:///image.png")]))
        XCTAssertEqual(ChatFileDrop.pastes(from: board), ["'/image.png' "])
        board.clearContents()
        XCTAssertTrue(board.writeObjects((0...ChatFileDrop.maxItems).map { item("file:///item\($0)") }))
        XCTAssertNil(ChatFileDrop.pastes(from: board))
    }

    @MainActor func testFinderFileReferencesResolveBeforePathValidation() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for name in ["file with spaces.txt", "picture.png", "unsafe\nname"] {
            let file = folder.appendingPathComponent(name)
            try Data().write(to: file)
            // Swift URL bridging can resolve the reference prematurely. Keep the raw Finder form.
            let ref = try XCTUnwrap(CFURLCreateFileReferenceURL(nil, file as CFURL, nil)?.takeRetainedValue())
            let raw = CFURLGetString(ref)! as String
            XCTAssertTrue(raw.hasPrefix("file:///.file/id="))
            board.clearContents()
            XCTAssertTrue(board.setString(raw, forType: .fileURL))
            let physical = try XCTUnwrap(realpath(file.path, nil))
            defer { free(physical) }
            let expected = name.contains("\n") ? nil : ["'\(String(cString: physical))' "]
            XCTAssertEqual(ChatFileDrop.pastes(from: board), expected)
        }
    }

    func testQuoteAndImageDelimitersAreCheckedAsScalars() {
        XCTAssertEqual(ChatFileDrop.paste(for: "file:///a%27%CC%81b.txt"), "\"/a'\u{301}b.txt\" ")
        XCTAssertNil(ChatFileDrop.paste(for: "file:///a%27%CC%81%24value"))
        XCTAssertNil(ChatFileDrop.paste(for: "file:///a%27%CC%81%22%CC%81"))
        XCTAssertNil(ChatFileDrop.paste(for: "file:///notes%20%22photo.png%22%20old.txt"))
        XCTAssertNil(ChatFileDrop.paste(for: "file:///notes%20%27photo.jpg%27%20old.txt"))
    }

    func testRejectsRemoteAmbiguousAndTerminalControlPaths() {
        for raw in ["file:relative", "file://server/tmp/test", "file:////server/test", "file:///a?b", "file:///a#b",
                    "file:///a%2Fb", "file:///bad%ZZ", "file:///bad%ff", "file:///bad%00", "file:///bad%0D",
                    "file:///bad%1B%5B201~", "file:///bad%E2%80%A8", "file:///bad%E2%80%AE",
                    "file:///.file/id=123", "file:///name%27%22", "file:///name%27%24(foo)",
                    "file:///%5BImage%20%231%5D", "file:///%5BPasted%20text%20%231%20+2%20lines%5D",
                    "file:///example.PNG.txt", "file:///example.jpeg%20notes"] {
            XCTAssertNil(ChatFileDrop.paste(for: raw), raw)
        }
    }
}
