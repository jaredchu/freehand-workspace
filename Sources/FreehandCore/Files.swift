import Foundation

public enum WorkspaceError: LocalizedError, Equatable {
    case homeNotAbsolute(String)
    case symlinkRefused(String)
    case missingFile(String)
    case unexpectedFileType(String)
    case fileTooLarge(String)
    case unreadable(String, String)
    case malformedMetadata(String)
    case idMismatch(expected: String, found: String)
    case invalidSessionID(String)
    case journalChanged
    case journalLineTooLarge(offset: UInt64, limit: Int)
    case ambiguousRewind(offset: UInt64)
    case controlCharacters(String)
    case staleSession(String)
    case cwdUnavailable(String)
    case cwdParentComponent(String)
    case executableNotFound
    case executableUnsafe(String)
    case sessionBusy(String)
    case launchFailed(String)
    case folderUnavailable(String)
    case folderParentComponent(String)
    case folderNotCanonical(String, resolved: String)
    case homeNotFolder(String)

    public var errorDescription: String? {
        switch self {
        case .homeNotAbsolute(let value):
            return "FREEHAND_HOME must be an absolute path (got \"\(value)\"). Fix it and relaunch."
        case .symlinkRefused(let path):
            return "Refused symbolic link at \(path). Freehand Workspace only reads real session files."
        case .missingFile(let path):
            return "\(path) does not exist. Refresh the session list."
        case .unexpectedFileType(let path):
            return "\(path) is not the expected kind of file."
        case .fileTooLarge(let path):
            return "\(path) is too large to be session metadata."
        case .unreadable(let path, let reason):
            return "Could not read \(path): \(reason)."
        case .malformedMetadata(let reason):
            return "Malformed session.json: \(reason)."
        case .idMismatch(let expected, let found):
            return "session.json id \"\(found)\" does not match folder \(expected)."
        case .invalidSessionID(let id):
            return "\"\(id)\" is not a valid Freehand session ID."
        case .journalChanged:
            return "The journal changed while it was being read or since the preview was loaded. Reload to read the latest messages."
        case .journalLineTooLarge(let offset, let limit):
            let size = ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .binary)
            return "The journal has a line larger than \(size) at byte \(offset). That line could be a prompt or a rewind, so the preview was refused rather than showing turns that may be wrong. Use Resume in Terminal… to read this session in Freehand."
        case .ambiguousRewind(let offset):
            return "The rewind at byte \(offset) of the journal follows an unreadable line that may have been a prompt, so the remaining turns cannot be determined. The preview was refused rather than showing messages Freehand may have rewound. Use Resume in Terminal… to read this session in Freehand."
        case .controlCharacters(let field):
            return "The \(field) contains control characters, so it cannot be passed to Terminal safely."
        case .staleSession(let reason):
            return "Session details changed since they were listed (\(reason)). Refresh and try again."
        case .cwdUnavailable(let path):
            return "The session's working directory \(path) is missing or not a folder."
        case .cwdParentComponent(let path):
            return "The session's working directory \(path) contains a \"..\" component. Terminal's cd can resolve \"..\" before symbolic links and open a different folder than Freehand recorded, so resume is refused. Open a terminal in the intended folder and run freehand --resume yourself."
        case .executableNotFound:
            return "Could not find an executable `freehand` in PATH, ~/.local/bin, /opt/homebrew/bin or /usr/local/bin. Install Freehand or start this app from a shell where `freehand` is on PATH."
        case .executableUnsafe(let path):
            return "The freehand path \(path) must be absolute and must not contain \"=\" or control characters."
        case .sessionBusy(let id):
            return "Freehand is running a turn in session \(id) (its session lock is held). Wait for the turn to finish, then try again."
        case .launchFailed(let reason):
            return "Terminal could not be opened: \(reason). If macOS asked for permission, allow control of Terminal in System Settings › Privacy & Security › Automation."
        case .folderUnavailable(let path):
            return "The project folder \(path) is missing or not a folder. A new session cannot start there."
        case .folderParentComponent(let path):
            return "The project folder \(path) contains a \"..\" component, which can name a different folder than shown, so a new session is refused."
        case .folderNotCanonical(let path, let resolved):
            return "The project folder \(path) now resolves to \(resolved) (a symbolic link or a renamed folder), so a new session is refused. Add the folder you mean again and start from it."
        case .homeNotFolder(let path):
            return "FREEHAND_HOME \(path) exists but is not a folder."
        }
    }
}

struct JournalLine {
    let offset: UInt64
    /// Byte length without the trailing newline.
    let length: Int
    /// Nil when the line exceeded the size limit and was not buffered.
    let data: Data?
}

/// Read-only helpers. Nothing here creates files, and nothing below a base folder follows symlinks.
enum SafeFS {
    static func describe(_ code: Int32) -> String { String(cString: strerror(code)) }

    /// Opens `base` (which may itself be reached through symlinks), then each component beneath it
    /// with `O_NOFOLLOW`, so a symlinked session folder, log folder or file is refused.
    static func openPath(_ base: String, _ components: [String], directory: Bool) throws -> (fd: Int32, info: stat) {
        var fd = open(base, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw failure(base, errno) }
        var path = base
        for (index, name) in components.enumerated() {
            let isLast = index == components.count - 1
            let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (isLast && !directory ? 0 : O_DIRECTORY)
            path = (path as NSString).appendingPathComponent(name)
            let next = openat(fd, name, flags)
            let code = errno
            close(fd)
            guard next >= 0 else { throw failure(path, code) }
            fd = next
        }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            let code = errno
            close(fd)
            throw failure(path, code)
        }
        guard (info.st_mode & S_IFMT) == (directory ? S_IFDIR : S_IFREG) else {
            close(fd)
            throw WorkspaceError.unexpectedFileType(path)
        }
        return (fd, info)
    }

    /// Reopen from the home boundary, not a previously discovered directory that
    /// could have been replaced by a link while the sidebar was open.
    static func openSessionFile(_ directory: String, _ components: [String]) throws -> (fd: Int32, info: stat) {
        let session = directory as NSString
        let parent = session.deletingLastPathComponent as NSString
        return try openPath(parent.deletingLastPathComponent, [parent.lastPathComponent, session.lastPathComponent] + components,
                            directory: false)
    }

    static func failure(_ path: String, _ code: Int32) -> WorkspaceError {
        switch code {
        case ELOOP:
            return .symlinkRefused(path)
        case ENOENT:
            return .missingFile(path)
        case ENOTDIR:
            var info = stat()
            if lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK { return .symlinkRefused(path) }
            return .unexpectedFileType(path)
        default:
            return .unreadable(path, describe(code))
        }
    }

    static func readSmallFile(_ base: String, _ components: [String], limit: Int) throws -> Data {
        let (fd, info) = try openPath(base, components, directory: false)
        defer { close(fd) }
        guard info.st_size <= off_t(limit) else { throw WorkspaceError.fileTooLarge(base + "/" + components.joined(separator: "/")) }
        return try read(fd: fd, offset: 0, count: Int(info.st_size))
    }

    static func read(fd: Int32, offset: UInt64, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        var done = 0
        try data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            while done < count {
                let got = pread(fd, raw.baseAddress! + done, count - done, off_t(offset) + off_t(done))
                if got < 0 {
                    let code = errno
                    if code == EINTR { continue }
                    throw WorkspaceError.unreadable("journal", describe(code))
                }
                if got == 0 { break }
                done += got
            }
        }
        return done == count ? data : data.prefix(done)
    }

    /// Streams newline-terminated lines up to `limit` bytes using a fixed 64 KB buffer.
    /// Returns true when bytes after the last newline were ignored (a write in progress).
    static func forEachLine(fd: Int32, limit: UInt64, maxLineBytes: Int, chunkSize: Int = 1 << 16,
                            _ body: (JournalLine) throws -> Void) throws -> Bool {
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        var pending = Data()
        var oversized = false
        var lineStart: UInt64 = 0
        var position: UInt64 = 0
        while position < limit {
            let want = Int(min(UInt64(chunkSize), limit - position))
            let got = chunk.withUnsafeMutableBytes { pread(fd, $0.baseAddress, want, off_t(position)) }
            if got < 0 {
                let code = errno
                if code == EINTR { continue }
                throw WorkspaceError.unreadable("journal", describe(code))
            }
            if got == 0 { break }
            var start = 0
            while start < got {
                let newline: Int? = chunk.withUnsafeBytes { raw in
                    let base = raw.baseAddress!
                    guard let hit = memchr(base + start, 0x0A, got - start) else { return nil }
                    return base.distance(to: UnsafeRawPointer(hit))
                }
                let end = newline ?? got
                if !oversized {
                    if pending.count + (end - start) > maxLineBytes {
                        oversized = true
                        pending = Data()
                    } else {
                        pending.append(contentsOf: chunk[start..<end])
                    }
                }
                guard let newline else { break }
                let lineEnd = position + UInt64(newline)
                try body(JournalLine(offset: lineStart, length: Int(lineEnd - lineStart), data: oversized ? nil : pending))
                pending.removeAll(keepingCapacity: true)
                oversized = false
                lineStart = lineEnd + 1
                start = newline + 1
            }
            position += UInt64(got)
        }
        return lineStart < position
    }
}

enum JSONValue {
    static func bool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number as CFTypeRef) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number as CFTypeRef) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.rounded() == double, abs(double) < 1e15 else { return nil }
        return number.intValue
    }
}

public enum TextSafety {
    /// Unicode control and format characters (including bidi overrides) and line separators.
    public static func containsControlCharacters(_ value: String) -> Bool {
        value.unicodeScalars.contains(where: isControl)
    }

    /// Display-only: replaces control characters with spaces and trims.
    public static func singleLine(_ value: String) -> String {
        let scalars = value.unicodeScalars.map { isControl($0) ? " " : $0 }
        return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces)
    }

    static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.controlCharacters.contains(scalar) || scalar.value == 0x2028 || scalar.value == 0x2029
    }
}
