import CryptoKit
import Darwin
import Foundation
import FreehandCore

/// One operator-requested snapshot. Never search PATH, run a shell, or accept a job command.
public enum ScheduleCapture {
    public enum Failure: Error { case missingRuntime, missingResource, timeout, failed }

    public static let previewID = "com.jaredchu.FreehandWorkspace.SchedulerPreview"
    public static var isPreview: Bool { Bundle.main.bundleIdentifier == previewID }
    static let previewPython = "/opt/homebrew/opt/python@3.14/bin/python3.14"

    public static func read(watch: Bool = false) async throws -> ScheduleSnapshot {
        let worker = Task.detached(priority: .userInitiated) {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let data = try capture(home: home, preview: isPreview, resources: Bundle.main.resourceURL, watch: watch)
            return try ScheduleSnapshot.read(data, now: Date())
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    // Preview reads from its own trusted app resources, never the installed uv tool.
    // -I -S ignores the cwd, environment, user site and system site packages.
    static func capture(home: String, preview: Bool, resources: URL?, watch: Bool) throws -> Data {
        let python = preview ? previewPython : home + "/.local/share/uv/tools/freehand-scheduler/bin/python3"
        guard FileManager.default.isExecutableFile(atPath: python) else { throw Failure.missingRuntime }
        var arguments: [String]
        if preview {
            guard let resources else { throw Failure.missingResource }
            let engine = resources.appendingPathComponent("Scheduler")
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
        let bundle = "FreehandWorkspace_ScheduleBridge.bundle"
        // Swift Build and the native SwiftPM backend can use different resource layouts.
        let candidates = roots.compactMap { $0 }.flatMap { root in
            ["Contents/Resources/schedule_snapshot.py", "schedule_snapshot.py"].map {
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
                  SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() ==
                    "48a6863649b0133fb9f5da9977627c1d4e115e05d1699925bb74a681075da346",
                  let script = String(data: data, encoding: .utf8) else { continue }
            return script
        }
        throw Failure.missingResource
    }

    /// Private child process group, stdout only, no inherited terminal or app descriptors.
    /// Internal parameters allow the runner to be tested without a scheduler installation.
    static func run(executable: String, arguments: [String], home: String, timeout: Duration = .seconds(12)) throws -> Data {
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
        guard posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP)) == 0,
              posix_spawnattr_setpgroup(&attrs, 0) == 0,
              posix_spawn_file_actions_addchdir_np(&actions, "/") == 0,
              posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO) == 0 else { throw Failure.failed }
        let argv = ([executable] + arguments).map { strdup($0) }
        let env = ["HOME=" + home, "PATH=/usr/bin:/bin", "LC_CTYPE=UTF-8"].map { strdup($0) }
        defer { for ptr in argv + env { free(ptr) } }
        var pid: pid_t = 0
        guard !(argv + env).contains(nil),
              posix_spawn(&pid, executable, &actions, &attrs, argv + [nil], env + [nil]) == 0 else { throw Failure.failed }
        close(fds[1]); fds[1] = -1
        var reaped = false
        defer {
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
