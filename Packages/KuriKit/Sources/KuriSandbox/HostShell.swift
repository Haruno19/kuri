import Darwin
import Foundation
import KuriConfig
import KuriCore

/// Runs the model's commands on the user's Mac, for a conversation the user
/// switched there (decision 0029): `/bin/bash -c` as the user, with their
/// programs and network, and nothing to contain it. Not `/bin/sh`: macOS's
/// writes `echo -n` out literally, and models use it to write files.
enum HostShell {
    /// Once the command itself has ended, how long to wait for output still
    /// on its way. Something it left running in the background can hold the
    /// pipe open for good.
    static let drain: TimeInterval = 0.5
    /// Live output goes out at this pace, and at most this much at a time:
    /// a command can print faster than anything could draw it.
    static let flushEvery: TimeInterval = 1.0 / 30
    static let flushLimit = 256_000

    /// Runs `command` from `directory`. Its stdout and stderr share a pipe,
    /// so they come out in the order it wrote them. It leads a session of
    /// its own: a timeout or Stop kills everything it started, and with no
    /// terminal to ask on, `sudo` or `ssh` fail rather than wait for a
    /// password nobody can type.
    static func run(_ command: String, in directory: URL, environment: [String: String], timeout: Duration,
                    onOutput: (@Sendable (String) -> Void)? = nil) async throws -> CommandResult {
        let process = HostProcess(command: command, directory: directory, environment: environment,
                                  timeout: timeout, onOutput: onOutput)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { process.start($0) }
        } onCancel: {
            process.cancel()
        }
    }

    /// Kuri's own environment, made fit for commands. Opened from Finder,
    /// Kuri has macOS's minimal `PATH` and no locale, so it takes the login
    /// shell's `PATH` and UTF-8. Started from a shell (`kuri`, in a
    /// terminal; shells set `SHLVL`), it already has the user's, with
    /// whatever virtualenv is active, and keeps it.
    static func environment(from own: [String: String] = ProcessInfo.processInfo.environment,
                            loginPath: () async -> String? = LoginShell.path) async -> [String: String] {
        var environment = own
        if own["SHLVL"] == nil, let path = await loginPath() { environment["PATH"] = path }
        if own["LC_ALL"] == nil, own["LC_CTYPE"] == nil, own["LANG"] == nil { environment["LC_CTYPE"] = "UTF-8" }
        environment["TERM"] = "dumb"
        return environment
    }
}

/// One command, from spawn to exit. Everything after `init` happens on
/// `queue`, which is what makes it safe to share: `cancel` comes from
/// whichever thread stops the turn, and waits there until the kill is sent,
/// so a command can't outlive Kuri quitting.
private final class HostProcess: @unchecked Sendable {
    private static let shell = "/bin/bash"

    private let command: String
    private let directory: URL
    private let environment: [String: String]
    private let timeout: Duration
    private let onOutput: (@Sendable (String) -> Void)?

    private let queue = DispatchQueue(label: "kuri.host-command", qos: .userInitiated)
    private var continuation: CheckedContinuation<CommandResult, any Error>?
    private var pid: pid_t = 0
    private var reader: (any DispatchSourceRead)?
    private var exit: (any DispatchSourceProcess)?
    private var timer: (any DispatchSourceTimer)?
    private let output = OutputBuffer(limit: Sandbox.maxOutputBytes)
    private var live = Data()
    private var flushing = false
    private var cancelled = false
    private var timedOut = false
    private var exited = false
    private var atEnd = false

    init(command: String, directory: URL, environment: [String: String], timeout: Duration,
         onOutput: (@Sendable (String) -> Void)?) {
        self.command = command
        self.directory = directory
        self.environment = environment
        self.timeout = timeout
        self.onOutput = onOutput
    }

    func start(_ continuation: CheckedContinuation<CommandResult, any Error>) {
        queue.async { [self] in
            guard !cancelled else { return continuation.resume(throwing: CancellationError()) }
            do {
                let pipe = try spawn()
                self.continuation = continuation
                follow(pipe)
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    func cancel() {
        queue.sync {
            cancelled = true
            guard continuation != nil else { return }
            kill()
            // It had ended already, and only its output was awaited.
            if exited { finish() }
        }
    }

    /// Starts the shell and returns the end of the pipe its output comes from.
    private func spawn() throws -> Int32 {
        var ends: [Int32] = [0, 0]
        guard pipe(&ends) == 0 else { throw failure(errno) }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        defer { close(ends[1]) }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addchdir(&actions, directory.path(percentEncoded: false))
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, ends[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, ends[1], STDERR_FILENO)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Signals back to their defaults: an ignored one (kuri handles
        // SIGINT itself) stays ignored across exec.
        var signals = sigset_t()
        sigfillset(&signals)
        posix_spawnattr_setsigdefault(&attributes, &signals)
        sigemptyset(&signals)
        posix_spawnattr_setsigmask(&attributes, &signals)
        // Nothing but the three descriptors above reaches the command: one
        // left running would otherwise hold Kuri's open, `kuri.lock` among
        // them, and with it the home folder after Kuri has quit.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
                                                    | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

        let arguments = [Self.shell, "-c", command].map { strdup($0) } + [nil]
        let variables = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for string in arguments + variables { free(string) } }
        let code = posix_spawn(&pid, Self.shell, &actions, &attributes, arguments, variables)
        guard code == 0 else {
            close(ends[0])
            throw failure(code)
        }
        return ends[0]
    }

    private func failure(_ code: Int32) -> KuriError {
        .provider("Couldn't run the command in \(directory.path(percentEncoded: false)): \(String(cString: strerror(code))).")
    }

    private func follow(_ pipe: Int32) {
        let reader = DispatchSource.makeReadSource(fileDescriptor: pipe, queue: queue)
        reader.setEventHandler { [self] in read(pipe) }
        reader.setCancelHandler { close(pipe) }
        self.reader = reader
        reader.activate()

        let exit = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        exit.setEventHandler { [self] in ended() }
        self.exit = exit
        exit.activate()

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [self] in
            guard !exited else { return }
            timedOut = true
            kill()
        }
        timer.schedule(deadline: .now() + .seconds(Int(max(1, timeout.components.seconds))))
        self.timer = timer
        timer.activate()
    }

    /// One read at a time, so a command that never stops printing can't
    /// keep the queue from a timeout or Stop.
    private func read(_ pipe: Int32) {
        guard continuation != nil else { return }
        var bytes = [UInt8](repeating: 0, count: 65_536)
        let count = Darwin.read(pipe, &bytes, bytes.count)
        guard count > 0 else {
            if count < 0, errno == EINTR || errno == EAGAIN { return }
            atEnd = true
            reader?.cancel()
            if exited { finish() }
            return
        }
        let data = Data(bytes[..<count])
        try? output.write(data)
        guard onOutput != nil else { return }
        live.append(data)
        if live.count > HostShell.flushLimit { live.removeFirst(live.count - HostShell.flushLimit) }
        guard !flushing else { return }
        flushing = true
        queue.asyncAfter(deadline: .now() + HostShell.flushEvery) { [self] in
            flushing = false
            flush(all: false)
        }
    }

    /// Whole characters only: the start of one split across reads waits.
    private func flush(all: Bool) {
        let ready = all ? live.count : OutputBuffer.completePrefix(of: live)
        guard let onOutput, ready > 0 else { return }
        onOutput(String(decoding: live.prefix(ready), as: UTF8.self))
        live = Data(live.dropFirst(ready))
    }

    private func ended() {
        guard !exited else { return }
        exited = true
        if atEnd || cancelled {
            finish()
        } else {
            queue.asyncAfter(deadline: .now() + HostShell.drain) { [self] in finish() }
        }
    }

    /// The whole process group. Safe against its id being reused, since the
    /// shell that leads it isn't reaped before `finish`.
    private func kill() {
        _ = Darwin.kill(-pid, SIGKILL)
    }

    private func finish() {
        guard let continuation else { return }
        self.continuation = nil
        reader?.cancel()
        exit?.cancel()
        timer?.cancel()
        // The sources' handlers hold this object.
        (reader, exit, timer) = (nil, nil, nil)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        flush(all: true)
        guard !cancelled else { return continuation.resume(throwing: CancellationError()) }
        // The low 7 bits are the signal that ended it, if any; shells
        // report that as 128 and the signal's number.
        let signal = status & 0x7F
        let code = signal == 0 ? (status >> 8) & 0xFF : 128 + signal
        continuation.resume(returning: CommandResult(exitCode: timedOut ? nil : code, output: output.text, timedOut: timedOut))
    }
}
