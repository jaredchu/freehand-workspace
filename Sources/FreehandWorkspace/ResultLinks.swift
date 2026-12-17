import AppKit
import FreehandCore
import SwiftUI

/// Shared web and Finder link policy for live tabs and assistant history.
enum ResultLinks {
    /// Maximum source length for clickable links and explicit copies.
    static let maxLinkLength = 2048
    /// At most this many links are made clickable per message.
    static let maxLinksPerMessage = 200
    /// At most this many distinct links are listed in a message’s Copy Link menu.
    static let maxMenuLinks = 50

    static let terminalHelp = "⌘-click a web link to open it or a file path to reveal it in Finder. ⌥-click to copy. Drag to select text."
    static let historyHelp = "⌘-click a web link to open it or a file path to reveal it in Finder. Use this menu to copy."

    struct Match: Equatable {
        let range: Range<String.Index>
        let text: String
        let url: URL
    }

    /// What a click on a link in the live terminal does.
    enum TerminalAction: Equatable {
        /// Hand the link to SwiftTerm's own handling (which applies its own checks before opening).
        case open
        case reveal(URL)
        /// Copy this exact destination; nothing is opened.
        case copy(String)
        /// Nothing.
        case ignore
    }

    // MARK: Policy

    /// The URL for a link that may be opened: `http` or `https` written as `scheme://`, a non-empty host, no user name
    /// or password, no whitespace, control or format characters, no backslash, and at most `maxLinkLength` bytes.
    static func webURL(_ text: String) -> URL? {
        guard !text.isEmpty, text.utf8.count <= maxLinkLength, !TextSafety.containsControlCharacters(text),
              !text.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) }),
              !text.contains("\\"),
              let url = URL(string: text, encodingInvalidCharacters: true),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              text.prefix(scheme.count + 3).lowercased() == scheme + "://",
              !text.dropFirst(scheme.count + 3).prefix(while: { !"/?#".contains($0) }).contains("@"),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else { return nil }
        return url
    }

    /// Structural checks on a parsed URL: `http` or `https`, a non-empty host, no user name or password. Lengths and
    /// characters are checked by `webURL` on the source text only: Foundation percent-encodes non-ASCII characters, so
    /// the encoded form of a valid link can be several times longer than what was written.
    static func allowsOpening(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else { return false }
        return true
    }

    /// History opens only a destination detected in this message (so it already passed `webURL` on its source text)
    /// that still passes the structural checks.
    static func allowsOpening(_ url: URL, in links: [Match]) -> Bool {
        allowsOpening(url) && links.contains { $0.url.absoluteString == url.absoluteString }
    }

    /// The exact text to put on the pasteboard, or nil when it is empty, too long or has control characters (such as a
    /// newline that could run a command when pasted into a shell).
    static func copyableText(_ text: String) -> String? {
        guard !text.isEmpty, text.utf8.count <= maxLinkLength, !TextSafety.containsControlCharacters(text) else { return nil }
        return text
    }

    static func commandOnly(_ modifiers: NSEvent.ModifierFlags) -> Bool {
        modifiers.intersection([.command, .option, .shift, .control]) == .command
    }

    static func terminalAction(link: String, modifiers: NSEvent.ModifierFlags, cwd: String? = nil) -> TerminalAction {
        if modifiers.contains(.option) { return copyableText(link).map(TerminalAction.copy) ?? .ignore }
        guard commandOnly(modifiers) else { return .ignore }
        if webURL(link) != nil { return .open }
        return FileLocations.url(link, cwd: cwd).map(TerminalAction.reveal) ?? .ignore
    }

    /// Writes exactly `text` to `pasteboard`. False, and the pasteboard untouched, when `copyableText` refuses it.
    @discardableResult
    static func copy(_ text: String, to pasteboard: NSPasteboard = .general) -> Bool {
        guard let text = copyableText(text) else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }

    // MARK: Finding links in text

    static func links(in text: String, truncated: Bool = false, cwd: String? = nil) -> [Match] {
        let web = webLinks(in: text, truncated: truncated)
        guard let cwd else { return web }
        let files = FileLocations.matches(in: text, cwd: cwd, truncated: truncated)
        guard !files.isEmpty else { return web }
        var webIndex = 0
        let uniqueFiles = files.filter { file in
            while webIndex < web.count, web[webIndex].range.upperBound <= file.range.lowerBound { webIndex += 1 }
            return webIndex == web.count || !web[webIndex].range.overlaps(file.range)
        }
        return Array((web + uniqueFiles).sorted { $0.range.lowerBound < $1.range.lowerBound }.prefix(maxLinksPerMessage))
    }

    /// Web links written in `text`: each starts at `http://` or `https://` (not preceded by an ASCII letter or digit) and
    /// runs to whitespace, an angle bracket, a double quote or a backtick. A run with a backslash, control or format character is refused whole,
    /// never cut short at it. Trailing punctuation (`. , ; : ! ? ' " *` and
    /// non-ASCII punctuation) and closing brackets without a matching opening one are left out, so `(see https://a.b/c).`
    /// and Markdown `[title](https://a.b/c)` give `https://a.b/c`, while `https://a.b/wiki/X_(y)` keeps its parentheses.
    /// A run that reaches `](` is a Markdown link label (`[https://label](https://dest)`): it is not linked, and only the
    /// destination after it is.
    private static func webLinks(in text: String, truncated: Bool) -> [Match] {
        var result: [Match] = []
        var position = text.startIndex
        while position < text.endIndex, result.count < maxLinksPerMessage,
              let found = text.range(of: "http", options: [.caseInsensitive], range: position..<text.endIndex) {
            let start = found.lowerBound
            position = found.upperBound
            guard startsLink(text, at: start, after: found.upperBound) else { continue }
            var end = start
            var label = false
            while end < text.endIndex, !isTerminator(text[end]) {
                let next = text.index(after: end)
                if text[end] == "]", next < text.endIndex, text[next] == "(" {
                    label = true
                    break
                }
                end = next
            }
            position = end
            // The label is not the destination; scanning resumes at `](`, so the destination is found next.
            if label { continue }
            // A URL at the cutoff may be incomplete. Do not open or copy a different address.
            if truncated && end == text.endIndex { break }
            guard text[start..<end].utf8.count <= maxLinkLength else { continue }
            let range = start..<trimmedEnd(text, start..<end)
            let candidate = String(text[range])
            if let url = webURL(candidate) { result.append(Match(range: range, text: candidate, url: url)) }
        }
        return result
    }

    /// The same characters as `text`, with each link run carrying its URL and an underline. Nothing else is interpreted.
    static func attributed(_ text: String, links: [Match]) -> AttributedString {
        var result = AttributedString()
        var cursor = text.startIndex
        for link in links where link.range.lowerBound >= cursor {
            result += AttributedString(String(text[cursor..<link.range.lowerBound]))
            var part = AttributedString(link.text)
            part.link = link.url
            part[AttributeScopes.SwiftUIAttributes.UnderlineStyleAttribute.self] = .single
            result += part
            cursor = link.range.upperBound
        }
        result += AttributedString(String(text[cursor...]))
        return result
    }

    /// Links in first-seen order, each destination once.
    static func distinct(_ links: [Match]) -> [Match] {
        var seen = Set<String>()
        return Array(links.filter { seen.insert($0.text).inserted }.prefix(maxMenuLinks))
    }

    /// A short label naming one link: its number and the middle-shortened destination.
    static func label(_ link: Match, number: Int) -> String {
        let limit = 60
        let text = link.text
        guard text.count > limit else { return "\(number). \(text)" }
        return "\(number). \(text.prefix(limit / 2 - 1))…\(text.suffix(limit / 2 - 1))"
    }

    private static func startsLink(_ text: String, at start: String.Index, after http: String.Index) -> Bool {
        if start > text.startIndex {
            let previous = text[text.index(before: start)]
            if previous.isASCII && (previous.isLetter || previous.isNumber) { return false }
        }
        let rest = text[http...]
        return rest.hasPrefix("://") || rest.prefix(4).lowercased() == "s://"
    }

    private static func isTerminator(_ character: Character) -> Bool {
        character.isWhitespace || "<>\"`".contains(character)
    }

    private static func trimmedEnd(_ text: String, _ range: Range<String.Index>) -> String.Index {
        // Count unmatched closers once, rather than rescanning the URL for each trailing bracket.
        var excess: [Character: Int] = [:]
        for ch in text[range] {
            switch ch {
            case "(": excess[")", default: 0] -= 1
            case "[": excess["]", default: 0] -= 1
            case "{": excess["}", default: 0] -= 1
            case ")", "]", "}": excess[ch, default: 0] += 1
            default: break
            }
        }
        var end = range.upperBound
        while end > range.lowerBound {
            let before = text.index(before: end)
            let last = text[before]
            if excess[last, default: 0] > 0 {
                excess[last, default: 0] -= 1
            } else if !".,;:!?'\"*".contains(last) && (last.isASCII || !last.isPunctuation) {
                break
            }
            end = before
        }
        return end
    }
}

/// Keep scanning off the update path for unrelated terminal activity and tab status changes.
struct AssistantResult: View, Equatable {
    let text: String
    let truncated: Bool
    var highlight: NSRange? = nil
    let cwd: String

    var body: some View {
        let links = ResultLinks.links(in: text, truncated: truncated, cwd: cwd)
        if links.isEmpty {
            if let highlight {
                Text(HistoryHighlight.applied(to: AttributedString(text), range: highlight))
            } else {
                Text(verbatim: text)
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(HistoryHighlight.applied(to: ResultLinks.attributed(text, links: links), range: highlight))
                ResultLinksMenu(links: links)
            }
            .environment(\.openURL, OpenURLAction { url in
                let event = NSApp.currentEvent
                // SwiftUI leaves a shared field editor over selectable Text after a click. End just
                // this read-only edit so the next link receives its click, but never steal focus.
                if let window = event?.window ?? NSApp.keyWindow,
                   let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
                   !editor.isEditable, editor.string == text {
                    DispatchQueue.main.async { [weak window, weak editor] in
                        guard let window, let editor, window.firstResponder === editor,
                              !editor.isEditable, editor.string == text, editor.selectedRange().length == 0 else { return }
                        window.makeFirstResponder(nil)
                    }
                }
                guard let event, event.type == .leftMouseUp || event.type == .leftMouseDown,
                      ResultLinks.commandOnly(event.modifierFlags) else { return .discarded }
                if url.isFileURL {
                    guard links.contains(where: { $0.url == url && FileLocations.url($0.text, cwd: cwd) == url }) else { return .discarded }
                    FileLocations.reveal(url)
                    return .handled
                }
                guard ResultLinks.allowsOpening(url, in: links) else { return .discarded }
                return .systemAction
            })
        }
    }
}

/// Copy only: opening a destination requires a Command-click on the text itself.
struct ResultLinksMenu: View {
    let links: [ResultLinks.Match]

    var body: some View {
        let shown = ResultLinks.distinct(links)
        Menu {
            if shown.count == 1, let link = shown.first {
                Button("Copy Link") { ResultLinks.copy(link.text) }
            } else {
                ForEach(Array(shown.enumerated()), id: \.offset) { index, link in
                    Button(ResultLinks.label(link, number: index + 1)) { ResultLinks.copy(link.text) }
                }
            }
        } label: {
            Label(shown.count == 1 ? "Copy Link" : "Copy Link (\(shown.count))", systemImage: "doc.on.doc")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .font(WorkspaceType.detail)
        .help(shown.count == 1 ? "\(shown[0].text)\n\(ResultLinks.historyHelp)" : ResultLinks.historyHelp)
        .accessibilityLabel(shown.count == 1 ? "Copy link in this message" : "Copy one of \(shown.count) links in this message")
    }
}
