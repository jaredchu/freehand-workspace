import AppKit
import Carbon.HIToolbox
import XCTest
@testable import FreehandWorkspace

final class TerminalKeyboardTests: XCTestCase {
    @MainActor func testShiftReturnAndKeypadEnterInsertNewlines() throws {
        XCTAssertTrue(try isNewline(kVK_Return, .shift))
        XCTAssertTrue(try isNewline(kVK_Return, [.capsLock, .shift]))
        XCTAssertTrue(try isNewline(kVK_ANSI_KeypadEnter, [.numericPad, .shift]))
    }

    @MainActor func testVietnameseNewlineCommitsMarkedWordExactlyOnce() {
        _ = NSApplication.shared
        let prompt = FreehandTerminalView(frame: NSRect(x: 0, y: 0, width: 480, height: 240))
        for mode in ["VietnameseTelex", "VietnameseSimpleTelex", "VietnameseVNI", "VietnameseVIQR"] {
            let source = "com.apple.inputmethod.VietnameseIM.\(mode)"
            let word = "Việt".decomposedStringWithCanonicalMapping
            mark(word, in: prompt)
            XCTAssertEqual(prompt.takeNewlineInput(inputSource: source).map { Array($0.utf8) }, Array((word + "\n").utf8))
            XCTAssertFalse(prompt.hasMarkedText())
            XCTAssertEqual(prompt.takeNewlineInput(inputSource: source), "\n")
        }
    }

    @MainActor func testNewlineLeavesOtherCompositionsToTheInputMethod() {
        _ = NSApplication.shared
        let prompt = FreehandTerminalView(frame: NSRect(x: 0, y: 0, width: 480, height: 240))
        XCTAssertEqual(prompt.takeNewlineInput(inputSource: nil), "\n")
        mark("かな", in: prompt)
        XCTAssertNil(prompt.takeNewlineInput(inputSource: "com.apple.inputmethod.Kotoeri.Japanese"))
        XCTAssertNil(prompt.takeNewlineInput(inputSource: nil))
        XCTAssertTrue(prompt.hasMarkedText())
        mark("a\rb", in: prompt)
        XCTAssertNil(prompt.takeNewlineInput(inputSource: "com.apple.inputmethod.VietnameseIM.VietnameseTelex"))
        XCTAssertTrue(prompt.hasMarkedText())
    }

    @MainActor private func mark(_ word: String, in prompt: FreehandTerminalView) {
        prompt.setMarkedText(NSAttributedString(string: word),
                             selectedRange: NSRange(location: word.utf16.count, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(prompt.hasMarkedText())
    }

    @MainActor func testOtherKeysAndModifiedReturnStayWithSwiftTerm() throws {
        XCTAssertFalse(try isNewline(kVK_ANSI_A, .shift))
        for code in [kVK_Return, kVK_ANSI_KeypadEnter] {
            for flags: NSEvent.ModifierFlags in [[], .numericPad, .option, .command, .control,
                                                  [.shift, .option], [.shift, .command], [.shift, .control]] {
                XCTAssertFalse(try isNewline(code, flags))
            }
        }
    }

    @MainActor func testProjectTerminalShortcutAcceptsBacktickAndTildeOnlyWithControl() throws {
        func matches(_ text: String, _ flags: NSEvent.ModifierFlags) throws -> Bool {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                                      timestamp: 0, windowNumber: 0, context: nil, characters: text,
                                                      charactersIgnoringModifiers: text, isARepeat: false,
                                                      keyCode: UInt16(kVK_ANSI_Grave)))
            return TerminalContainer.isProjectTerminalKey(event)
        }
        XCTAssertTrue(try matches("`", .control))
        XCTAssertTrue(try matches("~", [.control, .shift]))
        XCTAssertTrue(try matches("~", .control))
        XCTAssertFalse(try matches("`", []))
        XCTAssertFalse(try matches("~", .shift))
        XCTAssertFalse(try matches("`", [.control, .option]))
        XCTAssertFalse(try matches("~", [.control, .command]))
        XCTAssertFalse(try matches("§", .control))
    }

    @MainActor private func isNewline(_ code: Int, _ flags: NSEvent.ModifierFlags) throws -> Bool {
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                                timestamp: 0, windowNumber: 0, context: nil, characters: "\r",
                                                charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: UInt16(code)))
        return TerminalContainer.isNewlineKey(key)
    }
}
