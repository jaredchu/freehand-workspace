import AppKit
import FreehandCore

/// One paste per Finder item: Freehand 0.2.0 recognizes a single quoted image
/// path on paste. Everything else stays editable text. Never read file contents.
enum ChatFileDrop {
    static let maxItems = 32

    /// Validate the entire selection before inserting anything. Ignore preview
    /// data and alternate text representations, even when supplied alongside a URL.
    @MainActor static func pastes(from board: NSPasteboard) -> [String]? {
        let generation = board.changeCount
        guard let items = board.pasteboardItems, (1...maxItems).contains(items.count) else { return nil }
        var pastes: [String] = []
        for item in items {
            guard let raw = item.string(forType: .fileURL), let text = paste(for: raw) else { return nil }
            pastes.append(text)
        }
        return generation == board.changeCount ? pastes : nil
    }

    static func paste(for raw: String) -> String? {
        guard raw.utf8.count <= 4096, raw.hasPrefix("file:///") || raw.hasPrefix("file://localhost/"),
              !raw.unicodeScalars.contains("?"), !raw.unicodeScalars.contains("#") else { return nil }
        let url: URL
        if raw.hasPrefix("file:///.file/id=") {
            // Finder can supply a persistent file ID. Resolve only its metadata,
            // then apply the same safety checks to the actual name, not the ID.
            guard let ref = NSURL(string: raw), ref.isFileReferenceURL(), let resolved = ref.filePathURL else { return nil }
            url = resolved
        } else {
            guard let parsed = URL(string: raw, encodingInvalidCharacters: false) else { return nil }
            url = parsed
        }
        let encoded = url.path(percentEncoded: true)
        guard !encoded.lowercased().contains("%2f"), let path = encoded.removingPercentEncoding,
              path.hasPrefix("/"), !path.hasPrefix("//"), !path.hasPrefix("/.file/"),
              !TextSafety.containsControlCharacters(path), !path.contains("[Image #"),
              !path.contains("[Pasted text #") else { return nil }

        // Freehand scans unquoted fragments even inside quoted document names.
        // A dropped "photo.png.txt" must not silently attach a neighboring "photo.png".
        guard path.range(of: #"\.(png|jpe?g|gif|webp)(?=[\s,.;:)!?'"])"#,
                         options: [.regularExpression, .caseInsensitive]) == nil else { return nil }

        // Keep the literal path inside one matching pair, including for apostrophes.
        // Avoid shell expansion in a double-quoted path if used in a ! command.
        // Quotes are scalars to Freehand and the shell, even beside a combining mark.
        if !path.unicodeScalars.contains("'") { return "'\(path)' " }
        let unsafe = CharacterSet(charactersIn: "\"\\$`!")
        guard !path.unicodeScalars.contains(where: unsafe.contains) else { return nil }
        return "\"\(path)\" "
    }
}
