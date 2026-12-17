import Foundation

/// `FREEHAND_HOME`, or `~/.freehand` when unset. The same path is passed to a resumed CLI.
public struct FreehandHome: Equatable, Sendable {
    public let path: String

    public init(path: String) { self.path = path }

    public static func resolve(environment: [String: String], userHome: String) throws -> FreehandHome {
        if let value = environment["FREEHAND_HOME"], !value.isEmpty {
            guard value.hasPrefix("/") else { throw WorkspaceError.homeNotAbsolute(value) }
            return FreehandHome(path: value)
        }
        return FreehandHome(path: (userHome as NSString).appendingPathComponent(".freehand"))
    }

    public var sessionsPath: String { (path as NSString).appendingPathComponent("sessions") }

    public func sessionDirectory(_ id: String) -> String { (sessionsPath as NSString).appendingPathComponent(id) }
}

/// Freehand session IDs: `YYYYMMDD-HHMMSS-` followed by 6 lowercase hex digits, ASCII only.
public enum SessionID {
    public static func isValid(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 22 else { return false }
        for (index, byte) in bytes.enumerated() {
            switch index {
            case 8, 15: guard byte == UInt8(ascii: "-") else { return false }
            case 0..<15: guard (0x30...0x39).contains(byte) else { return false }
            default: guard (0x30...0x39).contains(byte) || (0x61...0x66).contains(byte) else { return false }
            }
        }
        return true
    }

    /// "Session 2026-12-16 14:03 · a1b2c3", read from the ID's digits without time zone conversion.
    public static func fallbackTitle(_ id: String) -> String {
        guard isValid(id) else { return id }
        let c = Array(id)
        func part(_ range: Range<Int>) -> String { String(c[range]) }
        return "Session \(part(0..<4))-\(part(4..<6))-\(part(6..<8)) \(part(9..<11)):\(part(11..<13)) · \(part(16..<22))"
    }
}

public struct ProjectKey: Hashable, Sendable {
    public let name: String
    public let cwd: String
}

public struct LocalSession: Identifiable, Hashable, Sendable {
    /// Selection identity: the full session ID together with its working directory.
    public struct Ref: Hashable, Sendable {
        public let id: String
        public let cwd: String
    }

    public let id: String
    public let cwd: String
    public let project: String?
    public let title: String?
    public let interactive: Bool?
    public let lastActivity: Date?
    public let directory: String

    public init(id: String, cwd: String, project: String?, title: String?, interactive: Bool?,
                lastActivity: Date?, directory: String) {
        self.id = id
        self.cwd = cwd
        self.project = project
        self.title = title
        self.interactive = interactive
        self.lastActivity = lastActivity
        self.directory = directory
    }

    public var ref: Ref { Ref(id: id, cwd: cwd) }

    public func withTitle(_ title: String?) -> LocalSession {
        LocalSession(id: id, cwd: cwd, project: project, title: title, interactive: interactive,
                     lastActivity: lastActivity, directory: directory)
    }

    public var displayTitle: String {
        if let title, case let clean = TextSafety.singleLine(title), !clean.isEmpty { return clean }
        return SessionID.fallbackTitle(id)
    }

    public var projectName: String {
        if let project, case let clean = TextSafety.singleLine((project as NSString).lastPathComponent), !clean.isEmpty { return clean }
        let last = TextSafety.singleLine((cwd as NSString).lastPathComponent)
        return last.isEmpty ? cwd : last
    }

    /// Projects with the same name in different folders stay separate.
    public var projectKey: ProjectKey { ProjectKey(name: projectName, cwd: cwd) }

    public func matches(_ query: String) -> Bool {
        query.isEmpty || [projectName, project ?? "", displayTitle, id, cwd].contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

public struct ProjectGroup: Identifiable, Sendable {
    public let key: ProjectKey
    public let sessions: [LocalSession]
    public var id: ProjectKey { key }

    /// Groups already-sorted sessions, ordering groups by their most recent session.
    public static func groups(_ sessions: [LocalSession], matching query: String) -> [ProjectGroup] {
        var order: [ProjectKey] = []
        var members: [ProjectKey: [LocalSession]] = [:]
        for session in sessions where session.matches(query) {
            if members[session.projectKey] == nil { order.append(session.projectKey) }
            members[session.projectKey, default: []].append(session)
        }
        return order.map { ProjectGroup(key: $0, sessions: members[$0] ?? []) }
    }
}

struct SessionMetadata: Equatable {
    let cwd: String
    let project: String?
    let title: String?
    let interactive: Bool?

    static func parse(_ data: Data, expectedID: String) throws -> SessionMetadata {
        guard let object = try? JSONSerialization.jsonObject(with: data), let fields = object as? [String: Any] else {
            throw WorkspaceError.malformedMetadata("not a JSON object")
        }
        guard let id = fields["id"] as? String else { throw WorkspaceError.malformedMetadata("missing id") }
        guard Array(id.utf8) == Array(expectedID.utf8) else { throw WorkspaceError.idMismatch(expected: expectedID, found: id) }
        guard let cwd = fields["cwd"] as? String, cwd.hasPrefix("/") else {
            throw WorkspaceError.malformedMetadata("cwd is missing or not an absolute path")
        }
        return SessionMetadata(cwd: cwd, project: fields["project"] as? String, title: fields["title"] as? String,
                               interactive: JSONValue.bool(fields["interactive"]))
    }
}

public struct DiscoveryResult: Sendable {
    public var sessions: [LocalSession] = []
    /// One line per session folder that was refused or malformed.
    public var skipped: [String] = []
    public var sessionsFolderMissing = false
}

/// Lists sessions from metadata only: one small `session.json` read and one journal `fstat` per
/// session folder. Journals are never read here.
public enum SessionDiscovery {
    static let metadataLimit = 256 * 1024

    public static func discover(home: FreehandHome, isCancelled: () -> Bool = { false }) throws -> DiscoveryResult {
        var result = DiscoveryResult()
        do {
            close(try SafeFS.openPath(home.path, ["sessions"], directory: true).fd)
        } catch WorkspaceError.missingFile(_) {
            result.sessionsFolderMissing = true
            return result
        }
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: home.sessionsPath)
        } catch {
            throw WorkspaceError.unreadable(home.sessionsPath, error.localizedDescription)
        }
        for name in names.sorted() where SessionID.isValid(name) {
            if isCancelled() { throw CancellationError() }
            do {
                result.sessions.append(try load(home: home, id: name))
            } catch {
                result.skipped.append("\(name): \(error.localizedDescription)")
            }
        }
        result.sessions.sort {
            let (left, right) = ($0.lastActivity ?? .distantPast, $1.lastActivity ?? .distantPast)
            return left != right ? left > right : $0.id > $1.id
        }
        return result
    }

    /// Valid session folder names only: one directory listing, nothing opened inside. Empty when the sessions folder (or
    /// FREEHAND_HOME) does not exist yet; a symlinked sessions folder is refused, as for `discover`.
    public static func sessionIDs(home: FreehandHome) throws -> Set<String> {
        do {
            close(try SafeFS.openPath(home.path, ["sessions"], directory: true).fd)
        } catch WorkspaceError.missingFile(_) {
            return []
        }
        do {
            return Set(try FileManager.default.contentsOfDirectory(atPath: home.sessionsPath).filter(SessionID.isValid))
        } catch {
            throw WorkspaceError.unreadable(home.sessionsPath, error.localizedDescription)
        }
    }

    /// Reads one session's metadata, refusing symlinks and mismatched IDs.
    public static func load(home: FreehandHome, id: String) throws -> LocalSession {
        guard SessionID.isValid(id) else { throw WorkspaceError.invalidSessionID(id) }
        let data = try SafeFS.readSmallFile(home.path, ["sessions", id, "session.json"], limit: metadataLimit)
        let metadata = try SessionMetadata.parse(data, expectedID: id)
        let directory = home.sessionDirectory(id)
        return LocalSession(id: id, cwd: metadata.cwd, project: metadata.project, title: metadata.title,
                            interactive: metadata.interactive, lastActivity: JournalReader.lastModified(sessionDirectory: directory),
                            directory: directory)
    }
}
