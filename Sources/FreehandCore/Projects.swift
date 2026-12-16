import Foundation

/// Folder path helpers. Nothing here creates or changes files.
public enum FolderPath {
    /// Lexical form: absolute, without empty or `.` components or a trailing slash. Nil for a relative path or
    /// one with control characters. `..` is kept (and refused later wherever a launch depends on it).
    public static func normalized(_ path: String) -> String? {
        guard path.hasPrefix("/"), !TextSafety.containsControlCharacters(path) else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).filter { $0 != "." }
        return "/" + parts.joined(separator: "/")
    }

    /// `realpath(3)`: absolute, symbolic links and `..` resolved. Nil when the path does not exist.
    public static func resolved(_ path: String) -> String? {
        guard path.hasPrefix("/"), let raw = realpath(path, nil) else { return nil }
        defer { free(raw) }
        return String(cString: raw)
    }

    /// The resolved path when it exists, otherwise the lexical form. Used to merge aliases of one folder.
    public static func canonical(_ path: String) -> String { resolved(path) ?? normalized(path) ?? path }

    public static func isDirectory(_ path: String) -> Bool { FolderIdentity(path: path) != nil }

    /// Display name for a folder: its last component.
    public static func displayName(_ folder: String) -> String {
        let last = TextSafety.singleLine((folder as NSString).lastPathComponent)
        return last.isEmpty ? TextSafety.singleLine(folder) : last
    }
}

/// Device and inode of an existing folder (following symbolic links), so aliases of one folder compare equal.
public struct FolderIdentity: Hashable, Sendable {
    public let device: Int64
    public let inode: UInt64

    public init?(path: String) {
        var info = stat()
        guard path.hasPrefix("/"), stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
        device = Int64(info.st_dev)
        inode = UInt64(info.st_ino)
    }

    public init(device: Int64, inode: UInt64) {
        self.device = device
        self.inode = inode
    }
}

/// What a path named when it was captured: its lexical form, its canonical path and, if it was a folder, its device and
/// inode. `capture` touches the file system (call it off the main thread); every comparison on the value is pure.
public struct FolderInfo: Equatable, Sendable {
    /// The path as given.
    public let path: String
    /// `realpath` when it resolved at capture, otherwise the lexical form.
    public let canonical: String
    /// Nil when the path was not a folder at capture, or was never checked (`unresolved`).
    public let identity: FolderIdentity?

    public init(path: String, canonical: String, identity: FolderIdentity?) {
        self.path = path
        self.canonical = canonical
        self.identity = identity
    }

    /// Lexical form of `path` (no file system access).
    public var lexical: String { FolderPath.normalized(path) ?? path }

    /// Calls `realpath` and `stat`.
    public static func capture(_ path: String) -> FolderInfo {
        FolderInfo(path: path, canonical: FolderPath.canonical(path), identity: FolderIdentity(path: path))
    }

    /// Without touching the file system: only the path and its lexical form are known.
    public static func unresolved(_ path: String) -> FolderInfo {
        let lexical = FolderPath.normalized(path) ?? path
        return FolderInfo(path: path, canonical: lexical, identity: nil)
    }
}

/// Folder information captured off the main thread (at Refresh or when pinning), so the sidebar and the launch flow
/// compare paths and identities without blocking on a slow or unresponsive volume. Each capture has a stamp; when
/// two captures are merged, the later one wins for each path.
public struct FolderSnapshot: Sendable, Equatable {
    struct Captured: Sendable, Equatable {
        let info: FolderInfo
        let stamp: UInt64
    }

    private(set) var entries: [String: Captured] = [:]

    public init() {}

    /// Captures every path and its canonical form (`realpath` and `stat`); run it off the main thread.
    public static func capture(_ paths: some Sequence<String>, stamp: UInt64 = 0) -> FolderSnapshot {
        var snapshot = FolderSnapshot()
        for path in paths where snapshot.entries[path] == nil {
            let info = FolderInfo.capture(path)
            snapshot.entries[path] = Captured(info: info, stamp: stamp)
            // The canonical key names the same folder (or the same missing path) as the path it came from.
            if snapshot.entries[info.canonical] == nil {
                snapshot.entries[info.canonical] = Captured(
                    info: FolderInfo(path: info.canonical, canonical: info.canonical, identity: info.identity), stamp: stamp)
            }
        }
        return snapshot
    }

    /// Keeps, for each path, whichever capture is later.
    public mutating func merge(_ other: FolderSnapshot) {
        for (path, captured) in other.entries where entries[path].map({ $0.stamp <= captured.stamp }) ?? true {
            entries[path] = captured
        }
    }

    /// Only the entries captured after `stamp`.
    public func captured(after stamp: UInt64) -> FolderSnapshot {
        var result = FolderSnapshot()
        result.entries = entries.filter { $0.value.stamp > stamp }
        return result
    }

    /// Only the entries for `paths` and for their captured canonical paths, with their original stamps.
    public func entries(for paths: some Sequence<String>) -> FolderSnapshot {
        var result = FolderSnapshot()
        for path in paths {
            guard let captured = entries[path] else { continue }
            result.entries[path] = captured
            if let canonical = entries[captured.info.canonical] { result.entries[captured.info.canonical] = canonical }
        }
        return result
    }

    public func contains(_ path: String) -> Bool { entries[path] != nil }

    /// The captured information, or `FolderInfo.unresolved` for a path that was never captured.
    public func info(_ path: String) -> FolderInfo { entries[path]?.info ?? .unresolved(path) }

    /// The folder a path belongs to in the sidebar: its captured canonical path, otherwise its lexical form.
    public func canonical(_ path: String) -> String { info(path).canonical }

    /// Captured and not a folder at that time. A path never captured is unknown, not missing.
    public func isMissing(_ path: String) -> Bool { entries[path].map { $0.info.identity == nil } ?? false }

    /// Canonical folder for every captured path, as `ProjectCatalog.entries` takes it.
    public var canonicalMap: [String: String] { entries.mapValues(\.info.canonical) }
}

// MARK: - Pinned project folders

/// Where pinned folder paths are kept. The app uses its own `UserDefaults` suite; tests use memory or a disposable suite.
public protocol PinStorage: AnyObject {
    func strings(forKey key: String) -> [String]?
    func setStrings(_ values: [String], forKey key: String)
}

public final class MemoryPinStorage: PinStorage {
    public private(set) var values: [String: [String]] = [:]
    public init() {}
    public func strings(forKey key: String) -> [String]? { values[key] }
    public func setStrings(_ values: [String], forKey key: String) { self.values[key] = values }
}

public final class DefaultsPinStorage: PinStorage {
    public let defaults: UserDefaults
    public init(_ defaults: UserDefaults) { self.defaults = defaults }
    public func strings(forKey key: String) -> [String]? { defaults.stringArray(forKey: key) }
    public func setStrings(_ values: [String], forKey key: String) { defaults.set(values, forKey: key) }
}

/// Folder paths pinned in the sidebar, scoped to one resolved `FREEHAND_HOME`. Only the paths are stored:
/// no session data, nothing in the project folders or in Freehand's files.
public struct ProjectPins {
    public static let keyPrefix = "pinnedProjectFolders:"
    static let limit = 500

    public let home: FreehandHome
    let storage: PinStorage

    public init(home: FreehandHome, storage: PinStorage) {
        self.home = home
        self.storage = storage
    }

    public var key: String { Self.keyPrefix + home.path }

    /// Stored paths that are absolute and free of control characters, in pin order, without duplicates.
    public func load() -> [String] { Self.sanitize(storage.strings(forKey: key) ?? []) }

    /// Pins the folder's canonical path (a symbolic link is stored as its target). Pinning twice changes nothing.
    /// Resolves the path and every stored pin, so the app calls `pin(_:folders:)` with a snapshot captured off the main thread.
    @discardableResult
    public func pin(_ path: String) -> [String] {
        pin(path, folders: FolderSnapshot.capture([path] + load()))
    }

    /// Same as `pin(_:)`, using captured folders instead of the file system. A path missing from `folders` falls back
    /// to its lexical form.
    @discardableResult
    public func pin(_ path: String, folders: FolderSnapshot) -> [String] {
        guard FolderPath.normalized(path) != nil else { return load() }
        let folder = folders.canonical(path)
        var pins = load()
        guard !pins.contains(where: { $0 == folder || folders.canonical($0) == folder }) else { return pins }
        pins.append(folder)
        storage.setStrings(pins, forKey: key)
        return pins
    }

    /// Removes the stored path. Nothing on disk is touched.
    @discardableResult
    public func unpin(_ path: String) -> [String] {
        let pins = load().filter { $0 != path }
        storage.setStrings(pins, forKey: key)
        return pins
    }

    static func sanitize(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for value in values {
            guard let normalized = FolderPath.normalized(value), seen.insert(normalized).inserted else { continue }
            result.append(normalized)
            if result.count == limit { break }
        }
        return result
    }
}

// MARK: - Sidebar projects

/// One sidebar project: a folder with its sessions, pinned or discovered or both.
public struct ProjectEntry: Identifiable, Sendable, Equatable {
    /// Canonical folder path; aliases of one folder share it.
    public let folder: String
    public let name: String
    /// Shown next to the name when another project has the same name (parent folder, or the full path).
    public let disambiguation: String?
    /// Matching sessions, most recent first.
    public let sessions: [LocalSession]
    /// The stored pin, if pinned. Unpinning removes exactly this value.
    public let pinnedPath: String?
    /// A pinned folder that no longer exists. Shown so it can be unpinned; nothing can start there.
    public let missing: Bool
    /// Listed only because `config.json` `web_projects.added` names it (no pin, no sessions). Not a pin.
    public let fromConfig: Bool

    public var id: String { folder }
    public var isPinned: Bool { pinnedPath != nil }
}

public enum ProjectCatalog {
    /// Canonical folders for every session cwd and pinned path. Calls `realpath`, so run it off the main thread.
    public static func canonicalFolders(_ paths: some Sequence<String>) -> [String: String] {
        var result: [String: String] = [:]
        for path in paths where result[path] == nil { result[path] = FolderPath.canonical(path) }
        return result
    }

    static func folder(_ path: String, _ canonical: [String: String]) -> String {
        canonical[path] ?? FolderPath.normalized(path) ?? path
    }

    /// Canonical folders that `web_projects.hidden` names.
    public static func hiddenFolders(_ hidden: [String], canonical: [String: String]) -> Set<String> {
        Set(hidden.map { folder($0, canonical) })
    }

    /// A session is hidden when its cwd's folder is hidden, or when its `project` is an absolute path to a hidden
    /// folder (a worktree recorded with another cwd). Its cwd is never changed.
    public static func isHidden(_ session: LocalSession, hiddenFolders: Set<String>, canonical: [String: String]) -> Bool {
        guard !hiddenFolders.isEmpty else { return false }
        if hiddenFolders.contains(folder(session.cwd, canonical)) { return true }
        if let project = session.project, project.hasPrefix("/"), hiddenFolders.contains(folder(project, canonical)) {
            return true
        }
        return false
    }

    /// Merges sessions, pins and `web_projects.added` folders by canonical folder. Pinned projects come first in pin
    /// order, then the others by their most recent session, then added folders that no pin or session represents,
    /// newest added (last in the list) first. Hidden folders win over all of them; stored pins are not changed. The
    /// caller passes only added folders that exist. With a query, a project is kept when a session matches it, or when
    /// it is pinned or added (also when merged with a pin or sessions) and its name, canonical folder, pinned path or
    /// configured added path matches.
    public static func entries(sessions: [LocalSession], pinned: [String], canonical: [String: String],
                               missing: Set<String>, matching query: String,
                               added: [String] = [], hidden: [String] = []) -> [ProjectEntry] {
        func folder(_ path: String) -> String { Self.folder(path, canonical) }
        let hiddenKeys = hiddenFolders(hidden, canonical: canonical)
        var order: [String] = []
        var represented = Set<String>()
        var members: [String: [LocalSession]] = [:]
        for session in sessions where !isHidden(session, hiddenFolders: hiddenKeys, canonical: canonical) {
            let key = folder(session.cwd)
            if members[key] == nil { order.append(key) }
            members[key, default: []].append(session)
            // A worktree already represents its parent project. Keep its actual cwd for resume.
            if !added.isEmpty, let project = session.project, project.hasPrefix("/") {
                represented.insert(folder(project))
            }
        }
        var pins: [String: String] = [:]
        var pinOrder: [String] = []
        for path in pinned {
            let key = folder(path)
            if pins[key] == nil && !hiddenKeys.contains(key) {
                pins[key] = path
                pinOrder.append(key)
            }
        }
        represented.formUnion(pinOrder)
        represented.formUnion(order)
        var extra: [String] = []
        // Configured paths of every visible added folder by canonical folder, including those merged into a pin or a
        // session group, so search finds them by either path. Not a row marker: `fromConfig` stays config-only rows.
        var addedPaths: [String: [String]] = [:]
        for path in added.reversed() {
            let key = folder(path)
            guard !hiddenKeys.contains(key) else { continue }
            addedPaths[key, default: []].append(path)
            if represented.insert(key).inserted { extra.append(key) }
        }
        let fromConfig = Set(extra)
        let folders = pinOrder + order.filter { pins[$0] == nil } + extra
        let names = folders.map { members[$0]?.first?.projectName ?? FolderPath.displayName($0) }

        // Disambiguate over every project, not just the matching ones, so labels do not change while searching.
        var byName: [String: [Int]] = [:]
        for (index, name) in names.enumerated() { byName[name, default: []].append(index) }
        var details = [String?](repeating: nil, count: folders.count)
        for indexes in byName.values where indexes.count > 1 {
            let parents = indexes.map { FolderPath.displayName((folders[$0] as NSString).deletingLastPathComponent) }
            let unique = Set(parents).count == parents.count
            for (offset, index) in indexes.enumerated() {
                details[index] = unique ? parents[offset] : TextSafety.singleLine(folders[index])
            }
        }

        return folders.enumerated().compactMap { index, key in
            let all = members[key] ?? []
            let matching = all.filter { $0.matches(query) }
            let pin = pins[key]
            let configured = addedPaths[key] ?? []
            let named = query.isEmpty || names[index].localizedCaseInsensitiveContains(query)
                || key.localizedCaseInsensitiveContains(query) || (pin?.localizedCaseInsensitiveContains(query) ?? false)
                || configured.contains { $0.localizedCaseInsensitiveContains(query) }
            // Pinned or added (alone or merged with sessions): listed by its name or folder even if no session matches.
            let listedAlone = pin != nil || !configured.isEmpty
            guard !matching.isEmpty || (listedAlone && named) else { return nil }
            return ProjectEntry(folder: key, name: names[index], disambiguation: details[index], sessions: matching,
                                pinnedPath: pin, missing: pin.map(missing.contains) ?? false,
                                fromConfig: fromConfig.contains(key))
        }
    }
}

// MARK: - New sessions

/// A fresh interactive Freehand in a chosen folder: `/usr/bin/env -C <folder> <freehand>`, with no shell, no
/// `--resume`, no `-p` and no input. Freehand itself handles trust and login and creates the session; the app
/// never learns or guesses its ID.
public struct NewSessionPlan: Equatable, Sendable {
    /// Canonical folder (no symbolic links, no `..`).
    public let cwd: String
    public let executable: String
    public let freehandHome: String
    /// The folder's identity when checked, so a replaced folder fails the re-check after confirmation.
    public let folder: FolderIdentity

    public static let embeddedLauncher = ResumePlan.embeddedLauncher

    public var embeddedArguments: [String] { ["-C", cwd, executable] }

    public func embeddedEnvironment(from base: [String: String]) -> [String] {
        ResumePlan.environment(from: base, cwd: cwd, freehandHome: freehandHome)
    }

    /// The plan's own folder as captured at launch, without touching the file system.
    public var folderInfo: FolderInfo { FolderInfo(path: cwd, canonical: cwd, identity: folder) }

    /// Whether `info` names the folder this session was launched in: the launch path itself (as given or in lexical
    /// form, since Freehand records that path), the same canonical path, or the same device and inode captured at
    /// launch. A path that now resolves elsewhere (a renamed folder replaced by a link) matches only by its own text,
    /// never through the folder it now points to. Pure: the caller captures `info` off the main thread.
    public func reserves(_ info: FolderInfo) -> Bool {
        info.path == cwd || info.lexical == cwd || info.canonical == cwd || (info.identity != nil && info.identity == folder)
    }
}

public enum NewSessionLauncher {
    /// Checks the folder, `FREEHAND_HOME` and executable. Creates nothing.
    public static func prepare(folder: String, home: FreehandHome, executable: String?) throws -> NewSessionPlan {
        if TextSafety.containsControlCharacters(folder) { throw WorkspaceError.controlCharacters("project folder") }
        if TextSafety.containsControlCharacters(home.path) { throw WorkspaceError.controlCharacters("FREEHAND_HOME path") }
        guard home.path.hasPrefix("/") else { throw WorkspaceError.homeNotAbsolute(home.path) }
        guard folder.hasPrefix("/") else { throw WorkspaceError.folderUnavailable(folder) }
        if folder.split(separator: "/").contains("..") { throw WorkspaceError.folderParentComponent(folder) }
        guard let identity = FolderIdentity(path: folder), let resolved = FolderPath.resolved(folder) else {
            throw WorkspaceError.folderUnavailable(folder)
        }
        // The folder shown and confirmed must be the one Freehand opens: no link may redirect it.
        guard Array(resolved.utf8) == Array(folder.utf8) else {
            throw WorkspaceError.folderNotCanonical(folder, resolved: TextSafety.singleLine(resolved))
        }
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: home.path, isDirectory: &isDirectory), !isDirectory.boolValue {
            throw WorkspaceError.homeNotFolder(home.path)
        }
        let executable = try ResumeLauncher.checkExecutable(executable)
        return NewSessionPlan(cwd: folder, executable: executable, freehandHome: home.path, folder: identity)
    }

    public static func prepareFromEnvironment(folder: String, home: FreehandHome) throws -> NewSessionPlan {
        let executable = ResumeLauncher.locateExecutable(environment: ProcessInfo.processInfo.environment, userHome: NSHomeDirectory())
        return try prepare(folder: folder, home: home, executable: executable)
    }
}
