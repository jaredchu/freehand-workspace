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
