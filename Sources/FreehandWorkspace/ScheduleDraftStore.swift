import CommonCrypto
import CryptoKit
import Darwin
import Foundation
import ScheduleBridge

/// A separate, opt-in Preview library. Never a scheduler registry or an executable configuration.
struct ScheduleDraftStore {
    typealias Failure = EncryptedDraftFile.Failure
    private var file: EncryptedDraftFile
    private struct Library: Codable {
        var drafts: [ScheduleDraft] = []
        var previous: [String: ScheduleDraft] = [:]
    }
    private var library: Library
    var drafts: [ScheduleDraft] { library.drafts }
    func previous(_ id: String) -> ScheduleDraft? { library.previous[id] }

    static func openLibrary(path: String, password: String, create: Bool) throws -> Self {
        let (file, clear) = try EncryptedDraftFile.unlock(.sample, path: path, password: password, create: create)
        var library = Library()
        if let clear {
            library = try JSONDecoder().decode(Library.self, from: clear)
            let ids = Set(library.drafts.map(\.id))
            guard ids.count == library.drafts.count, library.drafts.allSatisfy({ $0.errors.isEmpty }),
                  library.previous.allSatisfy({ ids.contains($0.key) && $0.key == $0.value.id && $0.value.errors.isEmpty })
            else { throw Failure.unavailable }
        }
        return Self(file: file, library: library)
    }

    /// No unchecked snapshot writer. Require the reviewed result AND another parser round trip.
    func saving(_ review: ScheduleDraftBook.Review, checked: ScheduleDraftCheck?,
                engine: (Data) async throws -> Data = { try await ScheduleCapture.checkDraft($0) },
                beforePublish: () throws -> Void = {}) async throws -> Self {
        guard let checked, checked.matched, checked.reviewID == review.id else { throw Failure.validation }
        let check = try ScheduleDraftCheck(review)
        try check.verify(try await engine(check.input))
        try Task.checkCancellation()
        guard review.editor.current else { throw Failure.validation }
        var next = self
        let draft = review.proposed
        if let index = drafts.firstIndex(where: { $0.id == draft.id }) {
            guard review.editor.saved, review.editor.previous == drafts[index] else { throw Failure.conflict }
            next.library.previous[draft.id] = drafts[index]
            next.library.drafts[index] = draft
        } else {
            guard !review.editor.saved else { throw Failure.conflict }
            next.library.drafts.append(draft)
        }
        let clear = try JSONEncoder().encode(next.library)
        next.file = try file.saving(clear, beforePublish: beforePublish, valid: { review.editor.origin?.current != false })
        return next
    }
}

/// Same publication safeguards, distinct directories and authenticated formats.
struct EncryptedDraftFile {
    enum Domain {
        case sample, native, rehearsal, execution
        var folder: String {
            switch self {
            case .sample: return "workspace-preview-drafts"
            case .native: return "workspace-native-drafts"
            case .rehearsal: return "workspace-run-rehearsal"
            case .execution: return "workspace-execution-fixture"
            }
        }
        var header: Data {
            switch self {
            case .sample: return Data("Workspace disabled samples v1\n".utf8)
            case .native: return Data("Workspace native disabled drafts v1\n".utf8)
            case .rehearsal: return Data("Workspace simulated claims v1\n".utf8)
            case .execution: return Data("Workspace isolated execution fixture v1\n".utf8)
            }
        }
    }
    private let domain: Domain
    enum Failure: Error { case unavailable, conflict, validation, size, uncertain }
    private static let filename = "drafts.v1"
    private static let limit = 4 * 1024 * 1024
    private let path: String
    private let key: SymmetricKey
    private let prefix: Data
    private let keys: (any NativeDraftKeys)?
    private static let magic = Data("FreehandDrafts2\n".utf8)
    private static func account(_ prefix: Data) -> String {
        prefix.suffix(16).map { String(format: "%02x", $0) }.joined()
    }
    private var authenticatedHeader: Data { keys == nil && domain != .execution ? domain.header : domain.header + prefix }
    private var validateExecutionKey: (@Sendable () throws -> Void)?
    private let device: dev_t
    private let inode: ino_t
    private var revision: SHA256.Digest?

    // The directory must already exist. Refuse relative names, aliases, shared modes and symlinks.
    private static func directory(_ path: String, _ domain: Domain) throws -> (Int32, stat) {
        guard path.hasPrefix("/"), path.hasSuffix("/" + domain.folder),
              !path.contains("//"), !path.contains("/../"), !path.contains("/./"),
              !path.utf8.contains(0) else { throw Failure.unavailable }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unavailable }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else {
            close(fd); throw Failure.unavailable
        }
        return (fd, info)
    }

    private static func readLibrary(_ dir: Int32, name: String = filename) throws -> Data? {
        let fd = openat(dir, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw Failure.unavailable }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o777 == 0o600,
              info.st_size >= 44, info.st_size <= limit else { throw Failure.unavailable }
        var data = Data(count: Int(info.st_size))
        let count = data.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        guard count == data.count else { throw Failure.unavailable }
        return data
    }

    /// A blank library is only an in-memory candidate. Its first approved save installs
    /// a new random key. An existing file never authorizes creation of a missing key.
    static func automatic(path: String, keys: any NativeDraftKeys) throws -> (Self, Data?) {
        let (dir, info) = try directory(path, .native)
        defer { close(dir) }
        let bytes = try readLibrary(dir)
        let prefix: Data
        let key: SymmetricKey
        if let bytes {
            guard bytes.starts(with: magic) else { throw NativeDraftAccess.passphraseRequired }
            guard bytes.count >= magic.count + 16 + 28 else { throw Failure.unavailable }
            prefix = Data(bytes.prefix(magic.count + 16))
            key = try keys.read(account: account(prefix))
            guard key.bitCount == 256 else { throw NativeDraftAccess.keyUnavailable }
        } else {
            prefix = magic + SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
            key = SymmetricKey(size: .bits256)
        }
        let file = Self(domain: .native, path: path, key: key, prefix: prefix, keys: keys,
                        device: info.st_dev, inode: info.st_ino, revision: bytes.map { SHA256.hash(data: $0) })
        guard let bytes else { return (file, nil) }
        let box = try AES.GCM.SealedBox(combined: bytes.dropFirst(prefix.count))
        return (file, try AES.GCM.open(box, using: key, authenticating: file.authenticatedHeader))
    }

    // Separate path, format, authenticated slot and key source. Reuse only the
    // conflict-safe publication mechanism. Never look up a slot supplied by a file.
    static func execution(path: String, slot: UUID, keys: any ExecutionFixtureKeys, create: Bool) throws -> (Self, Data?) {
        let (dir, info) = try directory(path, .execution)
        defer { close(dir) }
        let bytes = try readLibrary(dir)
        guard create == (bytes == nil) else { throw Failure.unavailable }
        let prefix = Data(("ExecutionFixture1:" + slot.uuidString + "\n").utf8)
        guard bytes?.starts(with: prefix) != false else { throw Failure.unavailable }
        let key = try keys.read(slot: slot).material
        var file = Self(domain: .execution, path: path, key: key, prefix: prefix, keys: nil,
                        device: info.st_dev, inode: info.st_ino, revision: bytes.map { SHA256.hash(data: $0) })
        file.validateExecutionKey = {
            guard try keys.read(slot: slot).material == key else { throw Failure.unavailable }
        }
        guard let bytes else { return (file, nil) }
        let box = try AES.GCM.SealedBox(combined: bytes.dropFirst(prefix.count))
        return (file, try AES.GCM.open(box, using: key, authenticating: file.authenticatedHeader))
    }

    // Derive once per unlock, off the main thread. Never keep the passphrase on the book.
    static func unlock(_ domain: Domain, path: String, password: String, create: Bool) throws -> (Self, Data?) {
        guard domain != .execution else { throw Failure.unavailable }
        let (dir, info) = try directory(path, domain)
        defer { close(dir) }
        let bytes = try readLibrary(dir)
        guard create == (bytes == nil), password.count >= 12, password.utf8.count <= 1024 else {
            throw Failure.unavailable
        }
        let salt = bytes.map { Data($0.prefix(16)) } ?? SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        var derived = [UInt8](repeating: 0, count: 32)
        defer { _ = derived.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) } }
        let status = password.withCString { text in
            salt.withUnsafeBytes { raw in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), text, password.utf8.count,
                                      raw.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                      CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600_000, &derived, 32)
            }
        }
        guard status == kCCSuccess else { throw Failure.unavailable }
        let key = SymmetricKey(data: derived)
        let file = Self(domain: domain, path: path, key: key, prefix: salt, keys: nil, device: info.st_dev, inode: info.st_ino,
                        revision: bytes.map { SHA256.hash(data: $0) })
        guard let bytes else { return (file, nil) }
        let box = try AES.GCM.SealedBox(combined: bytes.dropFirst(16))
        return (file, try AES.GCM.open(box, using: key, authenticating: domain.header))
    }

    func saving(_ clear: Data, beforePublish: () throws -> Void = {},
                afterRename: () -> Void = {}, valid: () -> Bool = { true }) throws -> Self {
        var next = self
        guard let sealed = try AES.GCM.seal(clear, using: key, authenticating: authenticatedHeader).combined,
              sealed.count + prefix.count <= Self.limit else { throw Failure.size }
        let data = prefix + sealed
        try publish(data, valid: valid, beforePublish: beforePublish, afterRename: afterRename)
        next.revision = SHA256.hash(data: data)
        return next
    }

    private func publish(_ data: Data, valid: () -> Bool, beforePublish: () throws -> Void,
                         afterRename: () -> Void) throws {
        let (dir, info) = try Self.directory(path, domain)
        defer { close(dir) }
        guard device == info.st_dev, inode == info.st_ino, flock(dir, LOCK_EX | LOCK_NB) == 0 else {
            throw Failure.conflict
        }
        if let keys {
            // Check for a competing first save before inserting. Recheck the snapshot
            // below after any system dialog. Never remove a key on ambiguous publication.
            let account = Self.account(prefix)
            guard try Self.readLibrary(dir).map({ SHA256.hash(data: $0) }) == revision else { throw Failure.conflict }
            try Task.checkCancellation()
            if revision == nil { try keys.insert(key, account: account) }
            guard try keys.read(account: account) == key else { throw NativeDraftAccess.keyUnavailable }
        }
        let temp = ".pending-" + UUID().uuidString
        let fd = openat(dir, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.unavailable }
        defer { close(fd) }
        var published = false
        defer { if !published { unlinkat(dir, temp, 0) } }
        let count = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard count == data.count, fsync(fd) == 0 else { throw Failure.unavailable }
        try beforePublish()
        try validateExecutionKey?()
        try Task.checkCancellation()
        // A moved directory or replaced staging file is not the location we reviewed.
        let (fresh, latest) = try Self.directory(path, domain)
        defer { close(fresh) }
        guard latest.st_dev == device, latest.st_ino == inode,
              try Self.readLibrary(dir, name: temp) == data else { throw Failure.conflict }
        let current = try Self.readLibrary(dir).map { SHA256.hash(data: $0) }
        guard current == revision else { throw Failure.conflict }
        let flags = revision == nil ? UInt32(RENAME_EXCL) : 0
        guard valid() else { throw Failure.validation }
        guard renameatx_np(dir, temp, dir, Self.filename, flags) == 0 else { throw Failure.unavailable }
        published = true
        afterRename()
        guard fsync(dir) == 0, (try? Self.readLibrary(fresh)) == data else { throw Failure.uncertain }
    }
}
