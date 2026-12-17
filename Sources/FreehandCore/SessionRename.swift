import Foundation

/// Like Freehand 0.1.5's session.set_title: replace session.json, never the journal or
/// the turn lock. Only an explicit user edit of a listed session can request this write.
public enum SessionRename {
    public enum Failure: LocalizedError {
        case invalidTitle, unsafeMetadata, changed

        public var errorDescription: String? {
            switch self {
            case .invalidTitle: return "Enter a nonempty, single-line title without control characters."
            case .unsafeMetadata: return "The session metadata is ambiguous or unsafe to replace. Nothing was changed."
            case .changed: return "The session changed while you were editing it. Refresh and try again."
            }
        }
    }

    public static func save(_ title: String, for session: LocalSession, home: FreehandHome) throws -> LocalSession {
        try save(title, for: session, home: home, beforeCommit: {})
    }

    static func save(_ title: String, for session: LocalSession, home: FreehandHome,
                     beforeCommit: () throws -> Void) throws -> LocalSession {
        let clean = title.trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty, !TextSafety.containsControlCharacters(title) else { throw Failure.invalidTitle }
        guard home.path.hasPrefix("/"), !TextSafety.containsControlCharacters(home.path), SessionID.isValid(session.id),
              session.directory.utf8.elementsEqual(home.sessionDirectory(session.id).utf8) else { throw Failure.changed }
        let parts = ["sessions", session.id]
        let name = "session.json", path = session.directory + "/" + name
        let directory = try SafeFS.openPath(home.path, parts, directory: true)
        defer { close(directory.fd) }
        let file = try SafeFS.openPath(home.path, parts + [name], directory: false)
        defer { close(file.fd) }
        guard file.info.st_nlink == 1 else { throw Failure.unsafeMetadata }
        guard file.info.st_size <= SessionDiscovery.metadataLimit,
              clean.utf8.count <= SessionDiscovery.metadataLimit else { throw WorkspaceError.fileTooLarge(path) }
        // Serialize overlapping Workspace saves. Freehand does not take this lock; check the
        // original title and identity now, then check the file snapshot just before renameat.
        guard flock(file.fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.changed }
        let bytes = try SafeFS.read(fd: file.fd, offset: 0, count: Int(file.info.st_size))
        let metadata = try SessionMetadata.parse(bytes, expectedID: session.id)
        guard metadata.cwd.utf8.elementsEqual(session.cwd.utf8), metadata.project == session.project,
              metadata.interactive == session.interactive, metadata.title == session.title else { throw Failure.changed }
        let edited = try edit(bytes, title: clean)
        guard edited.count <= SessionDiscovery.metadataLimit else { throw WorkspaceError.fileTooLarge(path) }
        guard try SessionMetadata.parse(edited, expectedID: session.id).title == clean else { throw Failure.unsafeMetadata }
        if metadata.title != clean {
            try MetadataFile.replace(in: directory.fd, fileName: name, with: edited,
                                     previous: FileSnapshot(file.info), path: path) {
                try beforeCommit()
                let current = try SafeFS.openPath(home.path, parts, directory: true)
                defer { close(current.fd) }
                guard current.info.st_dev == directory.info.st_dev, current.info.st_ino == directory.info.st_ino
                else { throw Failure.changed }
            }
        }
        return session.withTitle(clean)
    }

    /// Keep unrelated bytes (even large numbers, whitespace and nested titles) exactly as written.
    private static func edit(_ data: Data, title: String) throws -> Data {
        let bytes = [UInt8](data)
        var scanner = JSONScanner(bytes)
        guard let object = try? scanner.object() else { throw Failure.unsafeMetadata }
        scanner.skipSpace()
        guard scanner.atEnd, Set(object.members.map(\.key)).count == object.members.count else {
            throw Failure.unsafeMetadata
        }
        let value = try JSONEncoder().encode(title)
        if let member = object.members.first(where: { $0.key == "title" }) {
            guard bytes[member.value.lowerBound] == UInt8(ascii: "\"") || bytes[member.value].elementsEqual("null".utf8)
            else { throw Failure.unsafeMetadata }
            var result = data
            result.replaceSubrange(member.value, with: value)
            return result
        }
        let style = ConfigStyle(bytes: bytes, object: object)
        return ProjectSettings.splice(style.insert([("title", value)], into: object, level: 0), into: bytes)
    }
}
