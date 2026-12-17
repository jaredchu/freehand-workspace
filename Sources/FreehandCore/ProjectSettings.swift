import Foundation

public enum ProjectSettingsError: LocalizedError, Equatable {
    case invalidHome(String)
    case invalidFolder(String)
    case folderUnavailable(String)
    case unsafeFile(String)
    case unreadable(String, String)
    case malformed(String)
    case tooLarge(String)
    case busy(String)
    case changed(String)
    case writeFailed(String, String)
    /// The folder to hide or add now resolves to another path, or was replaced, since it was chosen.
    case folderChanged(String)

    /// Names files and folders only, never the contents of `config.json`.
    public var errorDescription: String? {
        switch self {
        case .invalidHome(let path):
            return "FREEHAND_HOME \(path) must be an absolute path to a folder. Nothing was changed."
        case .invalidFolder(let path):
            return "\(path) cannot be saved as a project folder: it must be an absolute path without control characters or \"..\" components. Nothing was changed."
        case .folderUnavailable(let path):
            return "\(path) does not exist or is not a folder, so it cannot be added. Nothing was changed."
        case .unsafeFile(let path):
            return "\(path) is a symbolic link or not a regular file, so Freehand Workspace does not change it. Nothing was changed."
        case .unreadable(let path, let reason):
            return "Could not open or read \(path): \(reason). Nothing was changed."
        case .malformed(let path):
            return "\(path) is not valid JSON, or web_projects, web_projects.added or web_projects.hidden has an unexpected type or appears more than once. It was not changed. Fix the file, then try again."
        case .tooLarge(let path):
            return "\(path) is, or would become, larger than 1 MB, so it was not changed."
        case .busy(let path):
            return "Freehand is changing its settings (\(path) is locked). Nothing was changed. Try again in a moment."
        case .changed(let path):
            return "\(path) changed while it was being updated, so it was not replaced. Try again."
        case .writeFailed(let path, let reason):
            return "Could not save \(path): \(reason). The file was not changed."
        case .folderChanged(let path):
            return "\(path) changed since it was chosen (it was renamed or replaced, or now leads through a symbolic link to another folder), so the project list was not changed. Refresh and try again."
        }
    }
}

/// Changes Freehand's project list in `<FREEHAND_HOME>/config.json`, only when the user hides or adds a project. Works
/// like Freehand 0.1.5 itself: an exclusive `flock` on the persistent `<FREEHAND_HOME>/config.lock`, then the latest
/// `config.json` is read, one list membership is changed, and a private temporary file next to it replaces it in one
/// `rename` while the lock is held.
///
/// Only the changed lists (`web_projects.added`, `web_projects.hidden`) are rewritten, keeping their other entries
/// (including ones the reader skips) as they were. Every other byte of the file stays as it was: other settings, unknown
/// `web_projects` fields, key order, number spelling and formatting. A file that is not valid JSON, has a list or
/// section of an unexpected type, a duplicate `web_projects`, `added` or `hidden` key, is a symbolic link, not a
/// regular file or over 1 MB is never replaced. Nothing below `FREEHAND_HOME` is followed through a symbolic link.
/// Blocking file system work: call it off the main thread.
public enum ProjectSettings {
    public enum Change: Equatable, Sendable {
        /// Hide a listed project folder, which may no longer exist. Stored in lexical form, as given (the sidebar passes
        /// its captured canonical folder). A path that now resolves elsewhere is refused, so it never hides that other folder.
        case hide(String)
        /// Add an existing folder, or show a hidden one again. Stored as its canonical path (`realpath`), like a pin.
        case add(String)
    }

    public struct Outcome: Equatable, Sendable {
        /// The path stored in the list.
        public let path: String
        /// The lists as saved (or as found, when nothing had to change).
        public let projects: WebProjects
        /// False when the file already had exactly this membership; then nothing was written.
        public let changed: Bool
    }

    public static let lockName = "config.lock"

    enum List: String { case added, hidden }

    /// Hide: removes every entry naming the same folder (same lexical or canonical path) from both lists, then appends the
    /// folder to `hidden`. Add: the same, appending to `added`. Creates `FREEHAND_HOME`, `config.lock` and `config.json`
    /// if they are missing. While the lock is held by someone else, retries `lockAttempts` times, `retryInterval` apart.
    ///
    /// Once the lock is held the folder is checked again (`revalidate`): a hide target that now resolves to another path
    /// (renamed, its path replaced by a link) and an added folder that now resolves elsewhere or was replaced are refused
    /// with `folderChanged`, so neither changes a folder other than the one chosen. A hide target that does not exist is
    /// still hidden.
    @discardableResult
    public static func apply(_ change: Change, home: FreehandHome, lockAttempts: Int = 40,
                             retryInterval: TimeInterval = 0.05) throws -> Outcome {
        try apply(change, home: home, lockAttempts: lockAttempts, retryInterval: retryInterval, whileLocked: {})
    }

    /// `whileLocked` runs right after the lock is acquired and before the folder is checked again, so tests can change
    /// the folder as if it changed while the change waited for the lock.
    static func apply(_ change: Change, home: FreehandHome, lockAttempts: Int, retryInterval: TimeInterval,
                      whileLocked: () throws -> Void) throws -> Outcome {
        guard home.path.hasPrefix("/"), !TextSafety.containsControlCharacters(home.path) else {
            throw ProjectSettingsError.invalidHome(TextSafety.singleLine(home.path))
        }
        let (list, target, identity) = try resolve(change)
        let configPath = (home.path as NSString).appendingPathComponent(WebProjectsConfig.fileName)
        let lockPath = (home.path as NSString).appendingPathComponent(lockName)

        let directory = try openHome(home.path)
        defer { close(directory) }
        let lock = try openLock(directory, path: lockPath)
        defer { close(lock) }  // also releases the lock
        try acquire(lock, path: lockPath, attempts: lockAttempts, interval: retryInterval)
        try whileLocked()
        try revalidate(change, target: target, identity: identity)

        // Re-read under the lock: whatever Freehand (or anything else) saved last is what gets changed.
        let (current, snapshot) = try readConfig(directory, path: configPath)
        let targetFolder = FolderPath.canonical(target)
        var canonicals: [String: String] = [:]
        func sameFolder(_ raw: String) -> Bool {
            guard let lexical = FolderPath.normalized(raw) else { return false }
            if lexical == target { return true }
            if canonicals[lexical] == nil { canonicals[lexical] = FolderPath.canonical(lexical) }
            return canonicals[lexical] == targetFolder
        }
        let updated: Data?
        do {
            updated = try edit(current, list: list, target: target, equivalent: sameFolder)
        } catch {
            throw ProjectSettingsError.malformed(configPath)
        }
        // Never save anything the reader would refuse or that lacks the requested membership.
        guard let saved = updated ?? current, let projects = WebProjectsConfig.parse(saved),
              (list == .hidden ? projects.hidden : projects.added).last == target else {
            throw ProjectSettingsError.malformed(configPath)
        }
        if let updated {
            guard updated.count <= WebProjectsConfig.sizeLimit else { throw ProjectSettingsError.tooLarge(configPath) }
            try replace(in: directory, with: updated, previous: snapshot, path: configPath)
        }
        return Outcome(path: target, projects: projects, changed: updated != nil)
    }

    /// The list, the path to store and, for an add, the chosen folder's identity.
    static func resolve(_ change: Change) throws -> (List, String, FolderIdentity?) {
        switch change {
        case .hide(let path):
            return (.hidden, try lexical(path), nil)
        case .add(let path):
            let given = try lexical(path)
            guard let identity = FolderIdentity(path: given), let resolved = FolderPath.resolved(given) else {
                throw ProjectSettingsError.folderUnavailable(TextSafety.singleLine(path))
            }
            return (.added, try lexical(resolved), identity)
        }
    }

    /// Checks the folder again under the lock, after any wait for it.
    ///
    /// Hide: the sidebar passes its captured canonical folder. If that path exists but now resolves to another path (the
    /// folder was renamed and its path became a link to another project), the entries that would be matched, and the
    /// hidden path itself, would name that other folder, so it is refused. A path that still resolves to itself, or no
    /// longer exists, is hidden as given.
    ///
    /// Add: the chosen path must still resolve to the same canonical path and be the same folder (device and inode) as
    /// when it was resolved, so a link retargeted or a folder replaced while waiting is not added.
    static func revalidate(_ change: Change, target: String, identity: FolderIdentity?) throws {
        switch change {
        case .hide(let path):
            if let now = FolderPath.resolved(target), Array(now.utf8) != Array(target.utf8) {
                throw ProjectSettingsError.folderChanged(TextSafety.singleLine(path))
            }
        case .add(let path):
            let given = try lexical(path)
            guard let current = FolderIdentity(path: given) else {
                throw ProjectSettingsError.folderUnavailable(TextSafety.singleLine(path))
            }
            guard current == identity, let resolved = FolderPath.resolved(given), Array(resolved.utf8) == Array(target.utf8)
            else { throw ProjectSettingsError.folderChanged(TextSafety.singleLine(path)) }
        }
    }

    static func lexical(_ path: String) throws -> String {
        guard let lexical = FolderPath.normalized(path), !lexical.split(separator: "/").contains("..") else {
            throw ProjectSettingsError.invalidFolder(TextSafety.singleLine(path))
        }
        return lexical
    }

    // MARK: - Files

    /// `FREEHAND_HOME` itself may be reached through symbolic links, as for reading; everything in it is opened relative
    /// to this descriptor without following links.
    static func openHome(_ path: String) throws -> Int32 {
        var fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if fd < 0, errno == ENOENT {
            do {
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            } catch {
                throw ProjectSettingsError.writeFailed(path, error.localizedDescription)
            }
            fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        guard fd >= 0 else {
            let code = errno
            if code == ENOTDIR { throw ProjectSettingsError.invalidHome(path) }
            throw ProjectSettingsError.unreadable(path, SafeFS.describe(code))
        }
        return fd
    }

    static func failure(_ path: String, _ code: Int32) -> ProjectSettingsError {
        switch code {
        case ELOOP, EISDIR, ENOTDIR: return .unsafeFile(path)
        default: return .unreadable(path, SafeFS.describe(code))
        }
    }

    static func openLock(_ directory: Int32, path: String) throws -> Int32 {
        let fd = openat(directory, lockName, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw failure(path, errno) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            throw ProjectSettingsError.unsafeFile(path)
        }
        return fd
    }

    static func acquire(_ fd: Int32, path: String, attempts: Int, interval: TimeInterval) throws {
        var tries = 0
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            if code == EINTR { continue }
            guard code == EWOULDBLOCK else { throw ProjectSettingsError.unreadable(path, SafeFS.describe(code)) }
            tries += 1
            guard tries < max(1, attempts) else { throw ProjectSettingsError.busy(path) }
            Thread.sleep(forTimeInterval: interval)
        }
    }

    /// The whole file and its snapshot, or nil for both when it does not exist.
    static func readConfig(_ directory: Int32, path: String) throws -> (Data?, FileSnapshot?) {
        let fd = openat(directory, WebProjectsConfig.fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            let code = errno
            if code == ENOENT { return (nil, nil) }
            throw failure(path, code)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw failure(path, errno) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw ProjectSettingsError.unsafeFile(path) }
        guard info.st_size <= off_t(WebProjectsConfig.sizeLimit) else { throw ProjectSettingsError.tooLarge(path) }
        let size = Int(info.st_size)
        // One byte more than expected, so a file that grew or shrank while it was read is refused.
        var data = Data(count: size + 1)
        var done = 0
        let code: Int32 = data.withUnsafeMutableBytes { raw in
            while done < size + 1 {
                let got = pread(fd, raw.baseAddress! + done, size + 1 - done, off_t(done))
                if got < 0 {
                    if errno == EINTR { continue }
                    return errno
                }
                if got == 0 { break }
                done += got
            }
            return 0
        }
        guard code == 0 else { throw ProjectSettingsError.unreadable(path, SafeFS.describe(code)) }
        guard done == size else { throw ProjectSettingsError.changed(path) }
        return (Data(data.prefix(size)), FileSnapshot(info))
    }

    /// Writes a new private file next to `config.json` and renames it over the file, but only if `config.json` is still
    /// the file that was read (or still absent). The temporary file is removed on any failure.
    static func replace(in directory: Int32, with data: Data, previous: FileSnapshot?, path: String) throws {
        try MetadataFile.replace(in: directory, fileName: WebProjectsConfig.fileName, with: data,
                                 previous: previous, path: path)
    }

    // MARK: - Editing

    /// The new file contents, or nil when the lists already have exactly this membership. `equivalent` tells whether a
    /// string entry names the target folder. Pure apart from `equivalent`; throws `ConfigEditError` for input to refuse.
    static func edit(_ original: Data?, list: List, target: String, equivalent: (String) -> Bool) throws -> Data? {
        guard let entry = try? JSONSerialization.data(withJSONObject: target,
                                                      options: [.fragmentsAllowed, .withoutEscapingSlashes]) else {
            throw ConfigEditError.malformed
        }
        func section(_ style: ConfigStyle) -> Data {
            style.object([(key: list.rawValue, value: style.array([entry], level: 2))], level: 1)
        }
        guard let original else {
            let style = ConfigStyle(unit: "  ")
            return style.object([(key: "web_projects", value: section(style))], level: 0) + Data("\n".utf8)
        }
        guard let parsed = try? JSONSerialization.jsonObject(with: original), parsed is [String: Any] else {
            throw ConfigEditError.malformed
        }
        let bytes = [UInt8](original)
        var scanner = JSONScanner(bytes)
        let top = try scanner.object()
        scanner.skipSpace()
        guard scanner.atEnd else { throw ConfigEditError.malformed }
        let style = ConfigStyle(bytes: bytes, object: top)

        var edits: [(range: Range<Int>, text: Data)] = []
        let sections = top.members.filter { $0.key == "web_projects" }
        guard sections.count <= 1 else { throw ConfigEditError.malformed }
        guard let current = sections.first else {
            edits += style.insert([(key: "web_projects", value: section(style))], into: top, level: 0)
            return splice(edits, into: bytes)
        }
        switch bytes[current.value.lowerBound] {
        case JSONByte.n:
            edits.append((range: current.value, text: section(style)))
        case JSONByte.openBrace:
            var inner = JSONScanner(bytes, at: current.value.lowerBound)
            let object = try inner.object()
            var inserts: [(key: String, value: Data)] = []
            for kind in [List.added, .hidden] {
                let found = object.members.filter { $0.key == kind.rawValue }
                guard found.count <= 1 else { throw ConfigEditError.malformed }
                var old: [Data] = []
                if let member = found.first {
                    switch bytes[member.value.lowerBound] {
                    case JSONByte.n:
                        break
                    case JSONByte.openBracket:
                        var items = JSONScanner(bytes, at: member.value.lowerBound)
                        old = try items.array().map { Data(bytes[$0]) }
                    default:
                        throw ConfigEditError.malformed
                    }
                }
                // Entries that are not strings, or not paths, are kept as they are.
                var new = old.filter { item in string(item).map { !equivalent($0) } ?? true }
                if kind == list { new.append(entry) }
                guard new != old else { continue }
                let value = style.array(new, level: 2)
                if let member = found.first {
                    edits.append((range: member.value, text: value))
                } else {
                    inserts.append((key: kind.rawValue, value: value))
                }
            }
            edits += style.insert(inserts, into: object, level: 1)
        default:
            throw ConfigEditError.malformed
        }
        return edits.isEmpty ? nil : splice(edits, into: bytes)
    }

    static func string(_ raw: Data) -> String? {
        guard raw.first == JSONByte.quote else { return nil }
        return (try? JSONSerialization.jsonObject(with: raw, options: .fragmentsAllowed)) as? String
    }

    static func splice(_ edits: [(range: Range<Int>, text: Data)], into bytes: [UInt8]) -> Data {
        var result = bytes
        for edit in edits.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            result.replaceSubrange(edit.range, with: edit.text)
        }
        return Data(result)
    }
}

enum ConfigEditError: Error { case malformed }

private enum JSONByte {
    static let quote = UInt8(ascii: "\"")
    static let backslash = UInt8(ascii: "\\")
    static let openBrace = UInt8(ascii: "{")
    static let closeBrace = UInt8(ascii: "}")
    static let openBracket = UInt8(ascii: "[")
    static let closeBracket = UInt8(ascii: "]")
    static let comma = UInt8(ascii: ",")
    static let colon = UInt8(ascii: ":")
    static let newline = UInt8(ascii: "\n")
    static let n = UInt8(ascii: "n")

    static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D }
}

struct JSONMember {
    let key: String
    let keyStart: Int
    let value: Range<Int>
}

struct JSONObjectSpan {
    let range: Range<Int>
    let members: [JSONMember]
}

/// Byte offsets of the members of an object and the items of an array, in a document already validated by
/// `JSONSerialization`. Nested values are skipped without recursion, so deep nesting cannot exhaust the stack.
struct JSONScanner {
    let bytes: [UInt8]
    private(set) var position: Int

    init(_ bytes: [UInt8], at position: Int = 0) {
        self.bytes = bytes
        self.position = position
    }

    var atEnd: Bool { position >= bytes.count }
    private var current: UInt8? { position < bytes.count ? bytes[position] : nil }

    mutating func skipSpace() {
        while let byte = current, JSONByte.isSpace(byte) { position += 1 }
    }

    private mutating func consume(_ byte: UInt8) throws {
        guard current == byte else { throw ConfigEditError.malformed }
        position += 1
    }

    private mutating func string() throws -> Range<Int> {
        let start = position
        try consume(JSONByte.quote)
        while let byte = current {
            position += 1
            if byte == JSONByte.backslash {
                position += 1
            } else if byte == JSONByte.quote {
                return start..<position
            }
        }
        throw ConfigEditError.malformed
    }

    /// Skips one value and returns its range.
    mutating func value() throws -> Range<Int> {
        skipSpace()
        let start = position
        guard let first = current else { throw ConfigEditError.malformed }
        if first == JSONByte.quote { return try string() }
        if first == JSONByte.openBrace || first == JSONByte.openBracket {
            var depth = 0
            while let byte = current {
                if byte == JSONByte.quote {
                    _ = try string()
                    continue
                }
                position += 1
                if byte == JSONByte.openBrace || byte == JSONByte.openBracket {
                    depth += 1
                } else if byte == JSONByte.closeBrace || byte == JSONByte.closeBracket {
                    depth -= 1
                    if depth == 0 { return start..<position }
                }
            }
            throw ConfigEditError.malformed
        }
        while let byte = current, byte != JSONByte.comma, byte != JSONByte.closeBrace, byte != JSONByte.closeBracket,
              !JSONByte.isSpace(byte) {
            position += 1
        }
        guard position > start else { throw ConfigEditError.malformed }
        return start..<position
    }

    mutating func object() throws -> JSONObjectSpan {
        skipSpace()
        let start = position
        try consume(JSONByte.openBrace)
        var members: [JSONMember] = []
        skipSpace()
        if current == JSONByte.closeBrace {
            position += 1
            return JSONObjectSpan(range: start..<position, members: members)
        }
        while true {
            skipSpace()
            let keyRange = try string()
            guard let key = (try? JSONSerialization.jsonObject(with: Data(bytes[keyRange]), options: .fragmentsAllowed))
                as? String else { throw ConfigEditError.malformed }
            skipSpace()
            try consume(JSONByte.colon)
            let span = try value()
            members.append(JSONMember(key: key, keyStart: keyRange.lowerBound, value: span))
            skipSpace()
            if current == JSONByte.comma {
                position += 1
                continue
            }
            try consume(JSONByte.closeBrace)
            return JSONObjectSpan(range: start..<position, members: members)
        }
    }

    mutating func array() throws -> [Range<Int>] {
        skipSpace()
        try consume(JSONByte.openBracket)
        var items: [Range<Int>] = []
        skipSpace()
        if current == JSONByte.closeBracket {
            position += 1
            return items
        }
        while true {
            let span = try value()
            items.append(span)
            skipSpace()
            if current == JSONByte.comma {
                position += 1
                continue
            }
            try consume(JSONByte.closeBracket)
            return items
        }
    }
}

/// Layout for the few bytes that are written: indented like the file's top level, or single-line if it is single-line.
struct ConfigStyle {
    /// One indentation step, or nil for single-line output.
    let unit: String?

    init(unit: String?) { self.unit = unit }

    /// Indented when the top-level object starts its first member on a new line (that line's indentation is the step);
    /// single-line otherwise. An empty object is indented by two spaces.
    init(bytes: [UInt8], object: JSONObjectSpan) {
        guard let first = object.members.first else {
            unit = "  "
            return
        }
        let gap = bytes[(object.range.lowerBound + 1)..<first.keyStart]
        if let newline = gap.lastIndex(of: JSONByte.newline) {
            unit = String(decoding: gap[(newline + 1)...], as: UTF8.self)
        } else {
            unit = nil
        }
    }

    func indent(_ level: Int) -> String { String(repeating: unit ?? "", count: level) }

    /// An array that is the value of a member at `level`.
    func array(_ items: [Data], level: Int) -> Data {
        guard !items.isEmpty else { return Data("[]".utf8) }
        guard unit != nil else { return Data("[".utf8) + joined(items, ", ") + Data("]".utf8) }
        let lines = items.map { Data(indent(level + 1).utf8) + $0 }
        return Data("[\n".utf8) + joined(lines, ",\n") + Data("\n\(indent(level))]".utf8)
    }

    /// An object that is the value of a member at `level` (0 for the document itself).
    func object(_ members: [(key: String, value: Data)], level: Int) -> Data {
        guard unit != nil else {
            return Data("{".utf8) + joined(members.map { Data("\"\($0.key)\": ".utf8) + $0.value }, ", ") + Data("}".utf8)
        }
        let lines = members.map { Data("\(indent(level + 1))\"\($0.key)\": ".utf8) + $0.value }
        return Data("{\n".utf8) + joined(lines, ",\n") + Data("\n\(indent(level))}".utf8)
    }

    /// Appends members after the last member of `object` (the value of a member at `level`), or replaces it when empty.
    func insert(_ members: [(key: String, value: Data)], into object: JSONObjectSpan,
                level: Int) -> [(range: Range<Int>, text: Data)] {
        guard !members.isEmpty else { return [] }
        guard let last = object.members.last else { return [(range: object.range, text: self.object(members, level: level))] }
        var text = Data()
        for member in members {
            text += Data((unit == nil ? ", " : ",\n" + indent(level + 1)).utf8)
            text += Data("\"\(member.key)\": ".utf8) + member.value
        }
        return [(range: last.value.upperBound..<last.value.upperBound, text: text)]
    }

    private func joined(_ parts: [Data], _ separator: String) -> Data {
        Data(parts.joined(separator: Data(separator.utf8)))
    }
}

/// Atomic same-directory replacement shared by config.json and session.json. Callers supply
/// any locking and revalidate the directory after staging, before the last snapshot check.
enum MetadataFile {
    static func replace(in directory: Int32, fileName: String, with data: Data, previous: FileSnapshot?,
                        path: String, revalidate: () throws -> Void = {}) throws {
        let name = ".\(fileName).\(UUID().uuidString).tmp"
        let fd = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ProjectSettingsError.writeFailed(path, SafeFS.describe(errno)) }
        var renamed = false
        defer { if !renamed { unlinkat(directory, name, 0) } }

        var code: Int32 = data.withUnsafeBytes { raw in
            var done = 0
            while done < raw.count {
                let wrote = write(fd, raw.baseAddress! + done, raw.count - done)
                if wrote < 0 {
                    if errno == EINTR { continue }
                    return errno
                }
                if wrote == 0 { return EIO }
                done += wrote
            }
            return fsync(fd) == 0 ? 0 : errno
        }
        if close(fd) != 0, code == 0 { code = errno }
        guard code == 0 else { throw ProjectSettingsError.writeFailed(path, SafeFS.describe(code)) }

        try revalidate()
        var info = stat()
        let found: FileSnapshot?
        if fstatat(directory, fileName, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            found = FileSnapshot(info)
        } else {
            let statError = errno
            guard statError == ENOENT else { throw ProjectSettingsError.unreadable(path, SafeFS.describe(statError)) }
            found = nil
        }
        guard found == previous else { throw ProjectSettingsError.changed(path) }
        guard renameat(directory, name, directory, fileName) == 0 else {
            throw ProjectSettingsError.writeFailed(path, SafeFS.describe(errno))
        }
        renamed = true
        _ = fsync(directory)
    }
}
