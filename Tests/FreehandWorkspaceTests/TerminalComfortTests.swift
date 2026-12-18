import AppKit
import SwiftTerm
import SwiftUI
import XCTest
@testable import FreehandWorkspace

/// FW-010: the shared conversation text size, its shortcuts and the terminal defaults. Every size model uses a
/// throwaway `UserDefaults` suite, never the app's or the user's preferences; no processes are started here.
final class TerminalComfortTests: XCTestCase {
    private func disposableDefaults() throws -> UserDefaults {
        let name = "FreehandWorkspaceTests.TextSize.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    private var key: String { ConversationTextSize.preference }

    // MARK: Size preference

    @MainActor func testDefaultsToFourteenAndPersistsWholeBoundedPoints() throws {
        let defaults = try disposableDefaults()
        let size = ConversationTextSize(defaults: defaults)
        XCTAssertEqual(size.points, 14)
        XCTAssertNil(defaults.object(forKey: key), "nothing is stored until the size changes")

        size.increase()
        XCTAssertEqual(size.points, 15)
        XCTAssertEqual(defaults.object(forKey: key) as? Int, 15)
        XCTAssertEqual(ConversationTextSize(defaults: defaults).points, 15, "kept across launches")

        size.decrease()
        size.decrease()
        XCTAssertEqual(size.points, 13)
        XCTAssertEqual(ConversationTextSize(defaults: defaults).points, 13)

        size.reset()
        XCTAssertEqual(size.points, 14)
        XCTAssertNil(defaults.object(forKey: key), "the default is not stored")

        for _ in 0..<40 { size.increase() }
        XCTAssertEqual(size.points, 28)
        XCTAssertEqual(defaults.object(forKey: key) as? Int, 28)
        for _ in 0..<40 { size.decrease() }
        XCTAssertEqual(size.points, 10)
        XCTAssertEqual(defaults.object(forKey: key) as? Int, 10)
    }

    @MainActor func testStoredValuesAreValidatedOnLoad() throws {
        let defaults = try disposableDefaults()
        let cases: [(Any, Int)] = [(99, 28), (3, 10), (-5, 10), (20, 20), (16.0, 16), (15.5, 14), ("18", 14), ([18], 14)]
        for (stored, expected) in cases {
            defaults.set(stored, forKey: key)
            XCTAssertEqual(ConversationTextSize(defaults: defaults).points, expected, "stored \(stored)")
        }
    }

    @MainActor func testPublishesOnlyActualChanges() throws {
        let size = ConversationTextSize(defaults: try disposableDefaults())
        var seen: [Int] = []
        let watch = size.$points.dropFirst().sink { seen.append($0) }
        size.reset()                       // already 14
        size.increase()
        for _ in 0..<20 { size.increase() } // stops at 28
        size.decrease()
        withExtendedLifetime(watch) {}
        XCTAssertEqual(seen, Array(15...28) + [27])
    }

    func testFontKeepsTheConversationFaceAtEverySize() {
        for points in [10, 14, 28] {
            let font = ConversationTypography.font(size: CGFloat(points))
            XCTAssertEqual(font.pointSize, CGFloat(points))
            XCTAssertTrue(font.isFixedPitch, font.fontName)
            if let preferred = NSFont(name: "FiraCode Nerd Font Mono", size: 14) {
                XCTAssertEqual(font.fontName, preferred.fontName)
            } else if NSFont(name: "Menlo-Regular", size: 14) != nil {
                XCTAssertEqual(font.fontName, "Menlo-Regular")
            }
        }
        XCTAssertEqual(ConversationTypography.font(size: 14).fontName, ConversationTypography.font(size: 22).fontName)
    }

    // MARK: Shortcuts

    func testShortcutsUseCommandOnly() {
        XCTAssertEqual(TextSizeShortcut.bigger, KeyboardShortcut("+", modifiers: .command))
        XCTAssertEqual(TextSizeShortcut.smaller, KeyboardShortcut("-", modifiers: .command))
        XCTAssertEqual(TextSizeShortcut.standard, KeyboardShortcut("0", modifiers: .command))
    }

    @MainActor func testExistingHistoryTextReflowsWithTerminalSize() async throws {
        _ = NSApplication.shared
        let size = ConversationTextSize(defaults: try disposableDefaults())
        let history = NSHostingView(rootView: Text(String(repeating: "Sample message ", count: 20))
            .conversationFont(size).frame(width: 300).fixedSize(horizontal: false, vertical: true))
        let original = history.fittingSize.height
        for _ in 0..<4 { size.increase() }
        await Task.yield()
        XCTAssertGreaterThan(history.fittingSize.height, original)
        size.reset()
        await Task.yield()
        XCTAssertEqual(history.fittingSize.height, original)
    }

    // MARK: Terminal views

    @MainActor func testBothTerminalKindsStartWithSteadyBeamSilentBellAndCurrentSize() throws {
        _ = NSApplication.shared
        let size = ConversationTextSize(defaults: try disposableDefaults())
        size.increase()
        size.increase()
        let frame = CGRect(x: 0, y: 0, width: 640, height: 400)
        let views: [WorkspaceTerminalView] = [
            FreehandTerminalView(workspaceFrame: frame, textSize: size),
            WorkspaceTerminalView(workspaceFrame: frame, scrollback: WorkspaceTerminalView.shellScrollback, textSize: size)
        ]
        for view in views {
            XCTAssertEqual(view.terminalStateSnapshot().cursorStyle, .steadyBar)
            XCTAssertEqual(view.bellStyle, BellStyle.none)
            XCTAssertEqual(view.font.pointSize, 16, "a newly opened terminal uses the current size")
            XCTAssertEqual(view.font.fontName, size.font.fontName)
        }
    }

    @MainActor func testProgramCursorChoiceIsKeptAcrossSizeChanges() throws {
        _ = NSApplication.shared
        let size = ConversationTextSize(defaults: try disposableDefaults())
        let view = FreehandTerminalView(workspaceFrame: CGRect(x: 0, y: 0, width: 640, height: 400), textSize: size)
        view.feed(text: "\u{1b}[2 q")  // DECSCUSR: steady block
        XCTAssertEqual(view.terminalStateSnapshot().cursorStyle, .steadyBlock)
        size.increase()
        XCTAssertEqual(view.font.pointSize, 15)
        XCTAssertEqual(view.terminalStateSnapshot().cursorStyle, .steadyBlock, "resizing never resets the program's cursor")
        view.feed(text: "\u{1b}[0 q")  // the program's reset returns to the app default
        XCTAssertEqual(view.terminalStateSnapshot().cursorStyle, .steadyBar)
    }

    @MainActor func testSizeChangesResizeTheSameViewAndNeverRetainIt() throws {
        _ = NSApplication.shared
        let size = ConversationTextSize(defaults: try disposableDefaults())
        weak var released: WorkspaceTerminalView?
        let kept = WorkspaceTerminalView(workspaceFrame: CGRect(x: 0, y: 0, width: 640, height: 400),
                                         scrollback: WorkspaceTerminalView.shellScrollback, textSize: size)
        let columns = kept.terminalStateSnapshot().dimensions.cols
        autoreleasepool {
            let view = FreehandTerminalView(workspaceFrame: CGRect(x: 0, y: 0, width: 640, height: 400), textSize: size)
            released = view
        }
        XCTAssertNil(released, "following the size keeps no ended view alive")
        for _ in 0..<6 { size.increase() }
        XCTAssertEqual(kept.font.pointSize, 20)
        XCTAssertLessThan(kept.terminalStateSnapshot().dimensions.cols, columns, "the grid follows the font")
        size.reset()
        XCTAssertEqual(kept.font.pointSize, 14)
        XCTAssertEqual(kept.terminalStateSnapshot().dimensions.cols, columns)
    }
}
