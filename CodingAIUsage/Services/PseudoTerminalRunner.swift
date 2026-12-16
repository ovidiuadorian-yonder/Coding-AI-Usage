import Darwin
import Foundation

/// Runs a program attached to a pseudo-terminal and captures what it draws.
///
/// Needed because Claude Code only shows plan limits on its interactive screen, which it renders
/// only when stdin and stdout are terminals. The interactive CLI never exits on its own, so the
/// caller supplies `isComplete`; once it returns true (or `timeout` elapses) the child's whole
/// process group is stopped.
enum PseudoTerminalRunner {
    static let rows: UInt16 = 100
    static let columns: UInt16 = 200

    /// How long to keep reading after `isComplete` first holds, so a redraw already in flight is
    /// captured. Fixed rather than "until output goes quiet": spinners keep the screen busy.
    private static let settleInterval: TimeInterval = 0.3
    private static let completionCheckInterval: TimeInterval = 0.2
    private static let terminationGrace: TimeInterval = 2

    // Darwin extensions to posix_spawn; not always surfaced to Swift.
    private static let spawnSetSID: Int32 = 0x0400 // POSIX_SPAWN_SETSID
    private static let spawnCloexecDefault: Int32 = 0x4000 // POSIX_SPAWN_CLOEXEC_DEFAULT

    static func run(
        executable: String,
        arguments: [String],
        workingDirectory: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        timeout: TimeInterval,
        isComplete: (String) -> Bool
    ) -> ClaudeCLIExecutionResult {
        var master: Int32 = -1
        var slave: Int32 = -1
        var size = winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&master, &slave, nil, nil, &size) == 0 else {
            return ClaudeCLIExecutionResult(exitCode: 1, output: "")
        }
        defer { close(master) }

        guard let slaveName = ttyname(slave).map({ String(cString: $0) }) else {
            close(slave)
            return ClaudeCLIExecutionResult(exitCode: 1, output: "")
        }

        var environment = environment
        environment["TERM"] = "xterm-256color"
        environment["COLUMNS"] = String(columns)
        environment["LINES"] = String(rows)

        let pid = spawn(
            executable: executable,
            arguments: arguments,
            environment: environment,
            workingDirectory: workingDirectory,
            slaveName: slaveName
        )
        // The child holds its own descriptors; keeping ours would stop EOF from ever arriving.
        close(slave)
        guard let pid else {
            return ClaudeCLIExecutionResult(exitCode: 1, output: "")
        }

        let output = readOutput(from: master, timeout: timeout, isComplete: isComplete)
        let exitCode = stop(pid, draining: master)
        return ClaudeCLIExecutionResult(exitCode: exitCode, output: String(decoding: output, as: UTF8.self))
    }

    private static func spawn(
        executable: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: String?,
        slaveName: String
    ) -> pid_t? {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // New session: opening the terminal below makes it the child's controlling terminal, and
        // the child's pid becomes a process group we can signal as a whole.
        //
        // The signal mask survives exec, and the dispatch worker threads this runs on block most
        // signals, so without a reset the CLI would ignore SIGTERM and only die to SIGKILL.
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        posix_spawnattr_setsigmask(&attributes, &emptyMask)
        var defaultSignals = sigset_t()
        sigemptyset(&defaultSignals)
        for signal in [SIGTERM, SIGHUP, SIGINT, SIGPIPE, SIGCHLD] { sigaddset(&defaultSignals, signal) }
        posix_spawnattr_setsigdefault(&attributes, &defaultSignals)
        posix_spawnattr_setflags(
            &attributes,
            Int16(spawnSetSID | spawnCloexecDefault | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)
        )

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, slaveName, O_RDWR, 0)
        posix_spawn_file_actions_adddup2(&actions, 0, 1)
        posix_spawn_file_actions_adddup2(&actions, 0, 2)
        if let workingDirectory {
            posix_spawn_file_actions_addchdir_np(&actions, workingDirectory)
        }

        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var pid: pid_t = 0
        let status = posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
        return status == 0 ? pid : nil
    }

    private static func readOutput(
        from master: Int32,
        timeout: TimeInterval,
        isComplete: (String) -> Bool
    ) -> Data {
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        let deadline = Date().addingTimeInterval(timeout)
        var lastCheck = Date.distantPast
        var completedAt: Date?

        while Date() < deadline {
            if let completedAt, Date().timeIntervalSince(completedAt) >= settleInterval {
                break
            }

            var descriptor = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 50)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }

            if ready > 0 {
                let count = read(master, &buffer, buffer.count)
                // 0 or EIO: every holder of the terminal's slave side is gone, i.e. the child exited.
                if count <= 0 {
                    if count < 0, errno == EINTR || errno == EAGAIN { continue }
                    break
                }
                output.append(buffer, count: count)
            }

            if completedAt == nil, Date().timeIntervalSince(lastCheck) >= completionCheckInterval {
                lastCheck = Date()
                if isComplete(String(decoding: output, as: UTF8.self)) {
                    completedAt = Date()
                }
            }
        }

        return output
    }

    /// Stops the child and everything it started, then reaps it. Returns its exit status.
    ///
    /// The terminal is drained meanwhile: the CLI writes while shutting down, and with nobody
    /// reading, a full terminal buffer blocks it until the SIGKILL backstop.
    private static func stop(_ pid: pid_t, draining master: Int32) -> Int32 {
        var status: Int32 = 0
        if waitpid(pid, &status, WNOHANG) == pid {
            return exitCode(from: status)
        }

        // SIGTERM lets the CLI shut down its own children; SIGKILL to the group is the backstop.
        kill(-pid, SIGTERM)
        let deadline = Date().addingTimeInterval(terminationGrace)
        while Date() < deadline {
            if waitpid(pid, &status, WNOHANG) == pid {
                kill(-pid, SIGKILL)
                return exitCode(from: status)
            }
            drain(master, waitingUpTo: 50)
        }

        kill(-pid, SIGKILL)
        waitpid(pid, &status, 0)
        return exitCode(from: status)
    }

    private static func drain(_ master: Int32, waitingUpTo milliseconds: Int32) {
        var descriptor = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
        guard poll(&descriptor, 1, milliseconds) > 0 else { return }
        var discard = [UInt8](repeating: 0, count: 16_384)
        // Once the child closes the terminal, poll reports a hang-up at once; don't spin on it.
        if read(master, &discard, discard.count) <= 0 { usleep(UInt32(milliseconds) * 1_000) }
    }

    private static func exitCode(from status: Int32) -> Int32 {
        let signal = status & 0x7F
        return signal == 0 ? (status >> 8) & 0xFF : 128 + signal
    }
}
