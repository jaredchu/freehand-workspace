import AppKit
import SwiftUI

/// One adjustable size for conversation text (FW-010): the live Freehand terminal, every Project Terminal shell and all
/// History (saved, pinned and demo), whether already open or opened later. Navigation, pane headers, session IDs and
/// paths keep their fixed sizes. Whole points only, kept in the app's own defaults, never in Freehand's `config.json`.
@MainActor
final class ConversationTextSize: ObservableObject {
    nonisolated static let preference = "FreehandWorkspace.ConversationTextSize"
    nonisolated static let standard = 14
    nonisolated static let range = 10...28
    static let shared = ConversationTextSize(defaults: .standard)

    @Published private(set) var points: Int
    private let defaults: UserDefaults

    /// A missing, non-integer or out-of-range stored value never fails: it falls back to, or is held within, the range.
    init(defaults: UserDefaults) {
        self.defaults = defaults
        points = Self.clamped(defaults.object(forKey: Self.preference) as? Int ?? Self.standard)
    }

    var font: NSFont { ConversationTypography.font(size: CGFloat(points)) }

    func increase() { set(points + 1) }
    func decrease() { set(points - 1) }
    func reset() { set(Self.standard) }

    private static func clamped(_ points: Int) -> Int { min(max(points, range.lowerBound), range.upperBound) }

    private func set(_ requested: Int) {
        let value = Self.clamped(requested)
        if value != points { points = value }
        // The default is not stored, so resetting leaves no preference behind.
        if value == Self.standard {
            defaults.removeObject(forKey: Self.preference)
        } else {
            defaults.set(value, forKey: Self.preference)
        }
    }
}

enum TextSizeShortcut {
    // SwiftUI also accepts unshifted ⌘= on layouts with + on the = key.
    static let bigger = KeyboardShortcut("+", modifiers: .command)
    static let smaller = KeyboardShortcut("-", modifiers: .command)
    static let standard = KeyboardShortcut("0", modifiers: .command)
}

/// View menu items, whichever pane has the keyboard. AppKit offers menu key equivalents before the focused SwiftTerm
/// view, which leaves Command keys to the menu, so these keys never reach a PTY as typed text. The items stay enabled
/// at the limits (a press there changes nothing), so the key is never passed on to the terminal or text view instead.
struct TextSizeCommands: Commands {
    let size: ConversationTextSize

    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Divider()
            Button("Make Text Bigger") { size.increase() }
                .keyboardShortcut(TextSizeShortcut.bigger)
            Button("Make Text Smaller") { size.decrease() }
                .keyboardShortcut(TextSizeShortcut.smaller)
            Button("Make Text Normal Size") { size.reset() }
                .keyboardShortcut(TextSizeShortcut.standard)
        }
    }
}

/// History rows inherit the conversation font through the environment and follow the shared size while open.
private struct ConversationFont: ViewModifier {
    @ObservedObject var size: ConversationTextSize

    func body(content: Content) -> some View {
        content.font(Font(size.font))
    }
}

extension View {
    /// Pass a size only in tests; the app shares one.
    func conversationFont(_ size: ConversationTextSize? = nil) -> some View {
        modifier(ConversationFont(size: size ?? .shared))
    }
}
