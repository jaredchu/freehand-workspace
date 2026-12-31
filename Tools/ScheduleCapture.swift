import CryptoKit
import Darwin
import Foundation
import FreehandCore

/// One operator-requested snapshot. Never search PATH, run a shell, or accept a job command.
public enum ScheduleCapture {
    public enum Failure: Error { case missingRuntime, missingResource, timeout, failed }

    static let workspaceID = "com.jaredchu.FreehandWorkspace"
    public static let previewID = "com.jaredchu.FreehandWorkspace.SchedulerPreview"
    public static var isPreview: Bool { Bundle.main.bundleIdentifier == previewID }

    // Select by identity, not file presence: a damaged app must not fall back to uv.
    static func usesPackagedReader(_ identifier: String?) -> Bool {
        identifier == workspaceID || identifier == previewID
    }
    public static var hasPackagedReader: Bool { usesPackagedReader(Bundle.main.bundleIdentifier) }
    static let packagedPython = "/opt/homebrew/opt/python@3.14/bin/python3.14"

    public static func read(watch: Bool = false) async throws -> ScheduleSnapshot {
        let worker = Task.detached(priority: .userInitiated) {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let data = try capture(home: home, bundle: .main, watch: watch)
            return try ScheduleSnapshot.read(data, now: Date())
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    // Both local apps read from trusted app resources, never the installed uv tool.
    // -I -S ignores the cwd, environment, user site and system site packages.
    static func capture(home: String, bundle: Bundle, watch: Bool) throws -> Data {
        let packaged = usesPackagedReader(bundle.bundleIdentifier)
        let python = packaged ? packagedPython : home + "/.local/share/uv/tools/freehand-scheduler/bin/python3"
        guard FileManager.default.isExecutableFile(atPath: python) else { throw Failure.missingRuntime }
        var arguments: [String]
        if packaged {
            guard let resources = bundle.resourceURL else { throw Failure.missingResource }
            let engine = resources.appendingPathComponent("Scheduler")
            guard FileManager.default.fileExists(atPath: engine.appendingPathComponent("freehand_scheduler/__init__.py").path) else {
                throw Failure.missingResource
            }
            let script = try exporter(roots: [resources])
            arguments = ["-ISB", "-c", "import sys; sys.path.append(sys.argv.pop(1))\n" + script, engine.path]
        } else {
            arguments = ["-IB", "-c", try exporter()]
        }
        if watch { arguments.append("--watch-sample") }
        return try run(executable: python, arguments: arguments, home: home)
    }

    // Do not use Bundle.module's fatal missing-resource fallback in a repackaged app.
    // Run the checked bytes, not a path that could be replaced between check and exec.
    static func exporter(roots: [URL?] = [Bundle.main.resourceURL,
                                          Bundle.main.executableURL?.deletingLastPathComponent()]) throws -> String {
        try checkedScript(roots, "schedule_snapshot.py", "40a8f011e7e84fa756f532d929e6409925008bb7ad665047f4328a7c7e3d7679")
    }

    private static func checkedScript(_ roots: [URL?], _ name: String, _ digest: String) throws -> String {
        let bundle = "FreehandWorkspace_ScheduleBridge.bundle"
        // Swift Build and the native SwiftPM backend can use different resource layouts.
        let candidates = roots.compactMap { $0 }.flatMap { root in
            ["Contents/Resources/" + name, name].map {
                root.appendingPathComponent(bundle).appendingPathComponent($0)
            }
        }
        for url in candidates {
            let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { continue }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 32_768,
                  let data = try? file.read(upToCount: 32_769),
                  SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest,
                  let script = String(data: data, encoding: .utf8) else { continue }
            return script
        }
        throw Failure.missingResource
    }

    /// Only the staged Preview ships a matching engine. Never use the installed scheduler.
    public static func checkDraft(_ input: Data) async throws -> Data {
        guard isPreview, let resources = Bundle.main.resourceURL else { throw Failure.missingResource }
        let worker = Task.detached(priority: .userInitiated) { try checkDraft(input, resources: resources) }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    static func checkDraft(_ input: Data, resources: URL) throws -> Data {
        let engine = resources.appendingPathComponent("Scheduler")
        let check = "import sys; sys.path.append(sys.argv[1]); from freehand_scheduler.draft import main; main()"
        return try run(executable: packagedPython, arguments: ["-ISB", "-c", check, engine.path],
                       home: "/__workspace_sample__", timeout: .seconds(5), input: input)
    }

    public static let askModel = "gpt-6-astra"

    /// Only called on explicit send. The profile and question never enter argv.
    public static func ask(instruction: String, text: String) async throws -> String {
        let worker = Task.detached(priority: .userInitiated) {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let profile = try FreehandHome.resolve(environment: ProcessInfo.processInfo.environment, userHome: home)
            let python = home + "/.local/share/uv/tools/freehand-ai/bin/python3"
            guard FileManager.default.isExecutableFile(atPath: python) else { throw Failure.missingRuntime }
            let script = try checkedScript([Bundle.main.resourceURL, Bundle.main.executableURL?.deletingLastPathComponent()],
                                           "schedule_ask.py", "c6d6de04ac53faa2368a7eb11ec8ff0334c1190d0aa1b9706bcb7a5d84c74f0d")
            let input = try JSONEncoder().encode(["instruction": instruction, "text": text, "model": askModel])
            let data = try run(executable: python, arguments: ["-IB", "-c", script, String(getpid())], home: home,
                               timeout: .seconds(90), input: input, profile: profile.path)
            guard !data.isEmpty, data.count <= 16384, let reply = String(data: data, encoding: .utf8) else {
                throw Failure.failed
            }
            return reply
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    /// Private child process group, stdout only, no inherited terminal or app descriptors.
    /// Internal parameters allow the runner to be tested without a scheduler installation.
    static func run(executable: String, arguments: [String], home: String, timeout: Duration = .seconds(12),
                    input: Data? = nil, profile: String? = nil) throws -> Data {
        let deadline = ContinuousClock.now + timeout
        try Task.checkCancellation()
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { throw Failure.failed }
        defer { for fd in fds where fd >= 0 { close(fd) } }
        guard fcntl(fds[0], F_SETFD, FD_CLOEXEC) != -1, fcntl(fds[1], F_SETFD, FD_CLOEXEC) != -1,
              fds[0] > STDERR_FILENO, fds[1] > STDERR_FILENO,
              fcntl(fds[0], F_SETFL, O_NONBLOCK) != -1 else { throw Failure.failed }
        var actions: posix_spawn_file_actions_t?
        var attrs: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw Failure.failed }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attrs) == 0 else { throw Failure.failed }
        defer { posix_spawnattr_destroy(&attrs) }
        var flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP
        if input != nil {
            // Detached macOS workers can block TERM. Ask must receive it even if
            // cancelled during credential refresh, before the provider call.
            var mask = sigset_t(), defaults = sigset_t()
            guard sigemptyset(&mask) == 0, sigemptyset(&defaults) == 0,
                  sigaddset(&defaults, SIGTERM) == 0,
                  posix_spawnattr_setsigmask(&attrs, &mask) == 0,
                  posix_spawnattr_setsigdefault(&attrs, &defaults) == 0 else { throw Failure.failed }
            flags |= POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
        }
        guard posix_spawnattr_setflags(&attrs, Int16(flags)) == 0,
              posix_spawnattr_setpgroup(&attrs, 0) == 0,
              posix_spawn_file_actions_addchdir_np(&actions, "/") == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO) == 0 else { throw Failure.failed }
        // Queue bounded, nonblocking stdin before spawn. No temporary prompt file or
        // blocking writes if the helper exits early. Only the read end enters the child.
        var stdinPair: [Int32] = [-1, -1]
        defer { for fd in stdinPair where fd >= 0 { close(fd) } }
        if let input {
            var buffer: Int32 = 32_768 // macOS local sockets may default to just 8 KiB.
            let size = socklen_t(MemoryLayout<Int32>.size)
            guard !input.isEmpty, input.count <= 16384,
                  socketpair(AF_UNIX, SOCK_STREAM, 0, &stdinPair) == 0,
                  stdinPair.allSatisfy({ $0 > STDERR_FILENO && fcntl($0, F_SETFD, FD_CLOEXEC) != -1 }),
                  setsockopt(stdinPair[0], SOL_SOCKET, SO_RCVBUF, &buffer, size) == 0,
                  setsockopt(stdinPair[1], SOL_SOCKET, SO_SNDBUF, &buffer, size) == 0,
                  fcntl(stdinPair[1], F_SETFL, O_NONBLOCK) != -1,
                  input.withUnsafeBytes({ Darwin.write(stdinPair[1], $0.baseAddress, $0.count) }) == input.count,
                  shutdown(stdinPair[1], SHUT_WR) == 0,
                  posix_spawn_file_actions_adddup2(&actions, stdinPair[0], STDIN_FILENO) == 0 else { throw Failure.failed }
        } else if posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) != 0 {
            throw Failure.failed
        }
        let argv = ([executable] + arguments).map { strdup($0) }
        var environment = ["HOME=" + home, "PATH=/usr/bin:/bin", "LC_CTYPE=UTF-8"]
        if let profile { environment.append("FREEHAND_HOME=" + profile) }
        let env = environment.map { strdup($0) }
        defer { for ptr in argv + env { free(ptr) } }
        var pid: pid_t = 0
        try Task.checkCancellation()
        guard !(argv + env).contains(nil),
              posix_spawn(&pid, executable, &actions, &attrs, argv + [nil], env + [nil]) == 0 else { throw Failure.failed }
        close(fds[1]); fds[1] = -1
        var reaped = false
        defer {
            // Ask can be unwinding a temporary request or updating ChatGPT credentials.
            // Give it bounded cleanup time; retain the immediate stop for snapshots.
            if !reaped, input != nil {
                kill(-pid, SIGTERM)
                for _ in 0..<50 {
                    let result = waitpid(pid, nil, WNOHANG)
                    if result == pid || (result == -1 && errno == ECHILD) {
                        reaped = true
                        break
                    }
                    usleep(10_000)
                }
            }
            if !reaped {
                kill(-pid, SIGKILL)
                while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
            }
        }
        var output = Data()
        var bytes = [UInt8](repeating: 0, count: 8192)
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw Failure.timeout }
            let count = Darwin.read(fds[0], &bytes, bytes.count)
            if count > 0 {
                guard output.count + count <= 128 * 1024 else { throw ScheduleSnapshot.Failure.invalid }
                output.append(contentsOf: bytes.prefix(count))
                continue
            }
            if count == 0 {
                var status: Int32 = 0
                let result = waitpid(pid, &status, WNOHANG)
                if result == pid {
                    reaped = true
                    if status == 2 << 8 { throw ScheduleSnapshot.Failure.incompatible }
                    guard status == 0 else { throw Failure.failed }
                    return output
                }
                if result < 0 && errno != EINTR {
                    reaped = errno == ECHILD
                    throw Failure.failed
                }
            } else if errno != EAGAIN && errno != EINTR { throw Failure.failed }
            usleep(10_000)
        }
    }
}
