import Foundation

/// A confirmation is for one saved session, never the currently selected row. Both steps
/// run off the main thread. Only `move` can write, and never to the project's working folder.
public struct SessionTrash: Sendable {
    public let session: LocalSession
    public let home: FreehandHome
    private let directory: FolderIdentity
    private let metadata: FileSnapshot
    private let journal: FileSnapshot?

    public enum Failure: LocalizedError {
        case changed, collision, unsafe, containsProject, editing, move(String)

        public var errorDescription: String? {
            switch self {
            case .containsProject: return "The session contains its working or project folder. It can’t be moved to Trash."
            case .editing: return "The session metadata is being edited. Wait for the edit to finish, then try again."
            case .changed: return "The session changed. Refresh the list and try again."
            case .collision: return "Freehand Trash already contains this session ID. Nothing was overwritten."
            case .unsafe: return "The session or its Trash destination is unsafe. Check the session files and permissions."
            case .move(let reason): return "Couldn’t move the session to Freehand Trash: \(reason)."
            }
        }
    }

    public static func prepare(_ session: LocalSession, home: FreehandHome) throws -> Self {
        guard home.path.hasPrefix("/"), !TextSafety.containsControlCharacters(home.path),
              SessionID.isValid(session.id), session.directory.utf8.elementsEqual(home.sessionDirectory(session.id).utf8)
        else { throw Failure.changed }
        let folder = try SafeFS.openPath(home.path, ["sessions", session.id], directory: true)
        defer { close(folder.fd) }
        let file = try SafeFS.openSessionFile(session.directory, ["session.json"])
        defer { close(file.fd) }
        guard file.info.st_nlink == 1, file.info.st_size <= SessionDiscovery.metadataLimit else { throw Failure.unsafe }
        let bytes = try SafeFS.read(fd: file.fd, offset: 0, count: Int(file.info.st_size))
        let current = try SessionMetadata.parse(bytes, expectedID: session.id)
        var scanner = JSONScanner(Array(bytes))
        guard let object = try? scanner.object(), Set(object.members.map(\.key)).count == object.members.count
        else { throw Failure.unsafe }
        guard current.cwd.utf8.elementsEqual(session.cwd.utf8), current.title == session.title,
              current.project == session.project, current.interactive == session.interactive,
              JournalReader.lastModified(sessionDirectory: session.directory) == session.lastActivity
        else { throw Failure.changed }
        try checkProject(session)
        if try ResumeLauncher.lockState(sessionDirectory: session.directory) == .held {
            throw WorkspaceError.sessionBusy(session.id)
        }
        return Self(session: session, home: home, directory: identity(folder.info),
                    metadata: FileSnapshot(file.info), journal: try journalSnapshot(session))
    }

    /// Even a valid session ID can name a folder someone has used as a project. Check
    /// both the recorded path and the physical one (including aliases through a linked home).
    private static func checkProject(_ session: LocalSession) throws {
        guard let path = FolderPath.normalized(session.directory),
              let physical = FolderPath.resolved(session.directory) else { throw Failure.changed }
        for folder in [session.cwd, session.project].compactMap({ $0 }) where folder.hasPrefix("/") {
            guard let lexical = FolderPath.normalized(folder) else { throw Failure.unsafe }
            for candidate in [lexical, FolderPath.resolved(folder)].compactMap({ $0 }) {
                if candidate == path || candidate.hasPrefix(path + "/") ||
                    candidate == physical || candidate.hasPrefix(physical + "/") { throw Failure.containsProject }
            }
        }
    }

    private static func identity(_ info: stat) -> FolderIdentity {
        FolderIdentity(device: Int64(info.st_dev), inode: info.st_ino)
    }

    private static func journalSnapshot(_ session: LocalSession) throws -> FileSnapshot? {
        do {
            let file = try SafeFS.openSessionFile(session.directory, ["log", "journal.jsonl"])
            defer { close(file.fd) }
            return FileSnapshot(file.info)
        } catch WorkspaceError.missingFile { return nil }
    }

    /// Like Freehand 0.1.5 session.trash, hold the exclusive turn lock through the move,
    /// creating it for a session that has never run. An exclusive rename never merges,
    /// overwrites, or falls back to a cross-volume copy and recursive delete.
    public func move() throws { try move(beforeCommit: {}) }

    func move(beforeCommit: () throws -> Void) throws {
        let id = session.id
        let root = try SafeFS.openPath(home.path, [], directory: true)
        defer { close(root.fd) }
        let sessions = try Self.openDirectory("sessions", in: root.fd)
        defer { close(sessions) }
        let folder = try Self.openDirectory(id, in: sessions)
        defer { close(folder) }
        guard try Self.identity(Self.info(folder)) == directory else { throw Failure.changed }
        let file = try SafeFS.openSessionFile(session.directory, ["session.json"])
        defer { close(file.fd) }
        guard FileSnapshot(file.info) == metadata, try Self.journalSnapshot(session) == journal else {
            throw Failure.changed
        }
        guard flock(file.fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.editing }
        try Self.checkProject(session)

        let state = try Self.openDirectory(".state", in: folder, create: true)
        defer { close(state) }
        let lock = try Self.openRegular("session.lock", in: state)
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw WorkspaceError.sessionBusy(id) }
        let trash = try Self.openDirectory("trash", in: root.fd, create: true)
        defer { close(trash) }
        var existing = stat()
        if fstatat(trash, id, &existing, AT_SYMLINK_NOFOLLOW) == 0 { throw Failure.collision }
        guard errno == ENOENT else { throw Failure.unsafe }

        try beforeCommit()
        try Self.checkProject(session)
        // Reopen from the configured home, not just through a descriptor that may no
        // longer name the user's session, lock or trash folder.
        let destination = try SafeFS.openPath(home.path, ["trash"], directory: true)
        defer { close(destination.fd) }
        let source = try SafeFS.openPath(home.path, ["sessions", id], directory: true)
        defer { close(source.fd) }
        let turn = try SafeFS.openSessionFile(session.directory, [".state", "session.lock"])
        defer { close(turn.fd) }
        let current = try SafeFS.openSessionFile(session.directory, ["session.json"])
        defer { close(current.fd) }
        guard Self.identity(source.info) == directory,
              try Self.identity(Self.info(trash)) == Self.identity(destination.info),
              try Self.identity(Self.info(lock)) == Self.identity(turn.info),
              FileSnapshot(current.info) == metadata, try Self.journalSnapshot(session) == journal
        else { throw Failure.changed }

        // Freehand GC uses this timestamp, not the age of the last message. A restored
        // session can already have a marker. Never follow or touch a linked marker.
        let marker = try Self.openRegular(".trashed-at", in: folder)
        defer { close(marker) }
        guard try Self.info(marker).st_size == 0, futimes(marker, nil) == 0 else { throw Failure.unsafe }
        guard renameatx_np(sessions, id, trash, id, UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)) == 0 else {
            let code = errno
            if code == EEXIST { throw Failure.collision }
            throw Failure.move(SafeFS.describe(code))
        }
    }

    private static func info(_ fd: Int32) throws -> stat {
        var value = stat()
        guard fstat(fd, &value) == 0 else { throw Failure.unsafe }
        return value
    }

    private static func openDirectory(_ name: String, in parent: Int32, create: Bool = false) throws -> Int32 {
        if create, mkdirat(parent, name, 0o700) != 0, errno != EEXIST { throw Failure.move(SafeFS.describe(errno)) }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unsafe }
        return fd
    }

    private static func openRegular(_ name: String, in parent: Int32) throws -> Int32 {
        let fd = openat(parent, name, O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_RDONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.unsafe }
        guard let file = try? info(fd), file.st_mode & S_IFMT == S_IFREG, file.st_nlink == 1 else {
            close(fd)
            throw Failure.unsafe
        }
        return fd
    }
}
