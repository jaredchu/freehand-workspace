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

    @MainActor private func isNewline(_ code: Int, _ flags: NSEvent.ModifierFlags) throws -> Bool {
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                                timestamp: 0, windowNumber: 0, context: nil, characters: "\r",
                                                charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: UInt16(code)))
        return TerminalContainer.isNewlineKey(key)
    }
}
