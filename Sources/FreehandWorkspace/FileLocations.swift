import AppKit
import FreehandCore

/// Resolve a reference against the folder of the session that printed it, never the
/// app's working directory or another tab. Parsing and hovering perform no file I/O.
enum FileLocations {
    private static let sourceSuffix = #/(?::[0-9]+(?::[0-9]+)?|#L[0-9]+(?:C[0-9]+)?)$/#

    // A dot is not enough evidence in code or prose. Ambiguous names and unusual
    // extensions can always be made explicit with ./ or a directory prefix.
    private static let extensions: Set<String> = [
        "c", "cc", "cpp", "cs", "css", "csv", "dart", "env", "go", "h", "hpp", "html", "ini", "java",
        "jpeg", "jpg", "js", "json", "jsonl", "jsx", "kt", "lock", "log", "m", "md", "mm", "pdf", "php",
        "plist", "png", "py", "rb", "resolved", "rs", "sh", "sql", "svg", "swift", "toml", "ts", "tsx",
        "txt", "xml", "yaml", "yml", "zip", "zsh"
    ]

    private static func plausibleRelative(_ path: String) -> Bool {
        guard let head = path.split(separator: "/").first, !head.contains(where: \.isWhitespace),
              !path.contains(where: { "()[]{};|&=<>".contains($0) }) else { return false }
        if path.contains("/") { return true }
        return extensions.contains((path as NSString).pathExtension.lowercased())
    }

    static func url(_ reference: String, cwd: String?) -> URL? {
        guard ResultLinks.copyableText(reference) != nil, !reference.contains("\\") else { return nil }
        let raw = reference.replacing(sourceSuffix, with: "")
        guard !raw.isEmpty else { return nil }
        let path: String
        if raw.lowercased().hasPrefix("file://") {
            guard let parts = URLComponents(string: raw, encodingInvalidCharacters: false),
                  parts.user == nil, parts.password == nil,
                  parts.port == nil, parts.query == nil, parts.fragment == nil,
                  ["", "localhost"].contains(parts.host?.lowercased() ?? ""),
                  let decoded = parts.percentEncodedPath.removingPercentEncoding,
                  decoded.hasPrefix("/") else { return nil }
            path = decoded
        } else {
            guard !raw.contains(":"), !raw.contains("?"), !raw.contains("#"), !raw.contains("$"),
                  !raw.contains("//"), !raw.contains("*") else { return nil }
            if raw.hasPrefix("~/") {
                path = NSHomeDirectory() + raw.dropFirst()
            } else if raw.hasPrefix("/") {
                path = raw
            } else {
                guard let cwd, cwd.hasPrefix("/"), !raw.hasPrefix("~"),
                      plausibleRelative(raw) else { return nil }
                path = (cwd as NSString).appendingPathComponent(raw)
            }
        }
        guard !path.hasPrefix("//"), !path.contains("\\"), let clean = FolderPath.normalized(path), clean != "/" else { return nil }
        return URL(filePath: clean, directoryHint: .notDirectory)
    }

    /// Never open an application or document from terminal output. Only ask Finder
    /// to select an existing local item, and only after an explicit Command-click.
    @MainActor static func reveal(_ url: URL) {
        Task {
            let exists = await Task.detached(priority: .userInitiated) {
                FileManager.default.fileExists(atPath: url.path)
            }.value
            guard exists else { NSSound.beep(); return }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    /// Match path-shaped tokens only at boundaries, not fragments of web URLs or
    /// schemes. Quoting a path in backticks or double quotes preserves embedded spaces.
    private static let tokens = try! NSRegularExpression(pattern:
        #"(?<![^\s(<\["'`])(?:`([^`\r\n]+)`|"([^"\r\n]+)"|([^\s<>"'`()\[\]]+))"#)

    static func matches(in text: String, cwd: String, truncated: Bool) -> [ResultLinks.Match] {
        var matches: [ResultLinks.Match] = []
        guard text.contains("/") || text.contains(".") else { return [] }
        let bounds = NSRange(text.startIndex..., in: text)
        tokens.enumerateMatches(in: text, range: bounds) { match, _, stop in
            guard let match else { return }
            guard let group = (1...3).first(where: { match.range(at: $0).location != NSNotFound }),
                  var range = Range(match.range(at: group), in: text),
                  !truncated || range.upperBound < text.endIndex else { return }
            if group == 3 {
                while let last = text[range].last, ".,;:!*?，。；：！？".contains(last) {
                    range = range.lowerBound..<text.index(before: range.upperBound)
                }
            }
            // Avoid linking fractions, “and/or” and bare domains in prose. A rooted
            // path, path with an extension, quoted reference or source position is clearer.
            let candidate = String(text[range])
            guard group != 3 || candidate.hasPrefix("/") || candidate.hasPrefix("~/") ||
                    candidate.hasPrefix("./") || candidate.hasPrefix("../") ||
                    (candidate.contains("/") && candidate.contains(".")) ||
                    candidate.contains(":") || candidate.contains("#L"),
                  let end = Range(match.range, in: text)?.upperBound,
                  !text[end...].hasPrefix("]("),
                  !(group == 3 && (text[end...].hasPrefix("(") || text[end...].hasPrefix("["))),
                  let url = url(candidate, cwd: cwd) else { return }
            matches.append(.init(range: range, text: candidate, url: url))
            if matches.count >= ResultLinks.maxLinksPerMessage { stop.pointee = true }
        }
        return matches
    }
}
