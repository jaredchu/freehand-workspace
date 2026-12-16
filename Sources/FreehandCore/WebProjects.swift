import Foundation

/// Freehand's project list settings from `<FREEHAND_HOME>/config.json`: `web_projects.added` and
/// `web_projects.hidden`, both absolute folder paths. Only these are read; every other setting (including the
/// `projects` trust map, which is not a project list) is ignored. `ProjectSettings` changes the two lists when the user
/// hides or adds a project.
public struct WebProjects: Equatable, Sendable {
    /// Normalized entries in file order. The last occurrence wins, as in Freehand Web.
    public let added: [String]
    public let hidden: [String]

    public init(added: [String] = [], hidden: [String] = []) {
        self.added = added
        self.hidden = hidden
    }

    public static let empty = WebProjects()
}

/// Read-only access to `config.json`. Nothing here creates or changes files (only `ProjectSettings.apply` writes, on an
/// explicit hide or add), and the file's contents are never logged or kept beyond the parsed path lists.
public enum WebProjectsConfig {
    public enum Loaded: Equatable, Sendable {
        /// No `config.json` (or no `FREEHAND_HOME` yet): nothing is added or hidden.
        case absent
        case loaded(WebProjects)
        /// Unreadable, not a small regular file, not JSON, or `web_projects` (or one of its lists) of the wrong type.
        case invalid

        /// The lists to use, or nil when the read failed and the last good lists should be kept.
        public var projects: WebProjects? {
            switch self {
            case .absent: return .empty
            case .loaded(let projects): return projects
            case .invalid: return nil
            }
        }
    }

    public static let fileName = "config.json"
    static let sizeLimit = 1 << 20

    /// Reads `config.json` with `SafeFS` (no symbolic link, regular file, at most 1 MB). Call it off the main thread.
    public static func load(home: FreehandHome) -> Loaded {
        let data: Data
        do {
            data = try SafeFS.readSmallFile(home.path, [fileName], limit: sizeLimit)
        } catch WorkspaceError.missingFile(_) {
            return .absent
        } catch {
            return .invalid
        }
        return parse(data).map(Loaded.loaded) ?? .invalid
    }

    /// Missing or null `web_projects`, `added` or `hidden` count as empty. Entries that are not absolute paths free of
    /// control characters are skipped. Nil when the file is not a JSON object or a field has the wrong type.
    static func parse(_ data: Data) -> WebProjects? {
        guard let object = try? JSONSerialization.jsonObject(with: data), let fields = object as? [String: Any] else {
            return nil
        }
        guard let raw = fields["web_projects"], !(raw is NSNull) else { return .empty }
        guard let section = raw as? [String: Any],
              let added = paths(section["added"]), let hidden = paths(section["hidden"]) else { return nil }
        return WebProjects(added: added, hidden: hidden)
    }

    static func paths(_ value: Any?) -> [String]? {
        guard let value, !(value is NSNull) else { return [] }
        guard let items = value as? [Any] else { return nil }
        var seen = Set<String>()
        var result: [String] = []
        for item in items.reversed() {
            guard let text = item as? String, let path = FolderPath.normalized(text), seen.insert(path).inserted else { continue }
            result.append(path)
        }
        return result.reversed()
    }
}
