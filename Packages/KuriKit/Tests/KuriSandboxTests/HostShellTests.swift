import Darwin
import Foundation
import KuriConfig
import KuriCore
import KuriStore
import KuriTools
import Synchronization
import Testing
@testable import KuriSandbox

/// Commands on the Mac itself (decision 0029). No VM, so they really run.
@Suite struct HostShellTests {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "kuri-host-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private func run(_ command: String, timeout: Duration = .seconds(20),
                     onOutput: (@Sendable (String) -> Void)? = nil) async throws -> CommandResult {
        try await HostShell.run(command, in: folder, environment: ProcessInfo.processInfo.environment,
                                timeout: timeout, onOutput: onOutput)
    }

    /// The process whose id a command wrote to `file`.
    private func pid(in file: String) -> pid_t? {
        (try? String(contentsOf: folder.appending(path: file), encoding: .utf8))
            .flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    /// Whether a process ends within two seconds.
    private func ends(_ pid: pid_t) async throws -> Bool {
        for _ in 0..<40 {
            if kill(pid, 0) != 0, errno == ESRCH { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    @Test func runsAsTheUserInTheFolder() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let streamed = Mutex("")
        let result = try await run("echo perché > note.txt; cat note.txt; pwd -P; echo oops >&2; echo \"$HOME\"; exit 3") { text in
            streamed.withLock { $0 += text }
        }
        // stdout and stderr in the order they were written.
        let path = try #require(realpath(folder.path, nil).map { String(cString: $0) })
        #expect(result.output == "perché\n\(path)\noops\n\(NSHomeDirectory())\n")
        #expect(result.exitCode == 3 && !result.timedOut)
        #expect(streamed.withLock { $0 } == result.output)
    }

    @Test func itReadsWhatModelsWrite() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = try await run("echo -n chestnut > a; cat a; [[ -s a ]] && echo -e '\\tfull'")
        #expect(result.output == "chestnut\tfull\n")
    }

    @Test func aTimeoutKillsEverythingTheCommandStarted() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = try await run("sleep 60 & echo $! > child; wait", timeout: .seconds(1))
        #expect(result.timedOut && result.exitCode == nil)
        #expect(try await ends(#require(pid(in: "child"))))
    }

    @Test func stopKillsEverythingTheCommandStarted() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let task = Task { try await run("sleep 60 & echo $! > child; wait") }
        while pid(in: "child") == nil { try await Task.sleep(for: .milliseconds(20)) }
        let started = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(try await ends(#require(pid(in: "child"))))
    }

    /// `sudo`, `ssh` and the like ask on /dev/tty: with none they fail now
    /// instead of hanging until the timeout.
    @Test func thereIsNoTerminalToAskOn() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = try await run("cat < /dev/tty; echo \"status $?\"; cat")
        #expect(result.output.contains("status 1") && result.exitCode == 0)
    }

    @Test func aProgramLeftRunningDoesntHoldTheCommand() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let started = ContinuousClock.now
        // One with its output in a file, one still holding the pipe.
        let result = try await run("sleep 30 > log 2>&1 & echo $! > child; sleep 30 & echo $! > holder; echo up")
        #expect(result.output == "up\n" && result.exitCode == 0)
        #expect(ContinuousClock.now - started < .seconds(5))
        for file in ["child", "holder"] {
            let left = try #require(pid(in: file))
            #expect(kill(left, 0) == 0, "what a finished command left running stays")
            kill(left, SIGKILL)
        }
    }

    /// `kuri.lock` is one of Kuri's descriptors: a server left running with
    /// a copy of it would keep the home folder locked after Kuri quit.
    @Test func kurisDescriptorsStayItsOwn() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let descriptor = open("/dev/null", O_RDONLY)  // no O_CLOEXEC
        defer { close(descriptor) }
        let result = try await run("[ -e /dev/fd/\(descriptor) ] && echo leaked || echo closed")
        #expect(result.output == "closed\n")
    }

    @Test func ignoredSignalsWorkAgainInTheCommand() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        signal(SIGUSR1, SIG_IGN)  // as kuri does with SIGINT
        let result = try await run("kill -USR1 $$; echo survived")
        #expect(result.exitCode == 128 + SIGUSR1 && result.output.isEmpty)
    }

    /// A command can end before Kuri starts watching it.
    @Test func quickCommandsAllReturn() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        for number in 0..<60 {
            #expect(try await run("exit \(number % 3)").exitCode == Int32(number % 3))
        }
    }

    @Test func endlessOutputStaysBounded() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let pieces = Mutex((count: 0, longest: 0))
        let result = try await run("yes chestnut", timeout: .seconds(1)) { text in
            pieces.withLock { $0 = ($0.count + 1, max($0.longest, text.utf8.count)) }
        }
        #expect(result.timedOut)
        #expect(result.output.utf8.count < Sandbox.maxOutputBytes + 200)
        let (count, longest) = pieces.withLock { $0 }
        #expect(count > 0 && count < 100 && longest <= HostShell.flushLimit)
    }

    @Test func aMissingFolderIsAnError() async throws {
        try FileManager.default.removeItem(at: folder)
        await #expect(throws: KuriError.self) { try await run("pwd") }
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func fromFinderItTakesTheLoginShellsPath() async {
        let finder = await HostShell.environment(from: ["PATH": "/usr/bin:/bin", "HOME": "/Users/me"]) { "/opt/homebrew/bin:/usr/bin" }
        #expect(finder == ["PATH": "/opt/homebrew/bin:/usr/bin", "HOME": "/Users/me", "LC_CTYPE": "UTF-8", "TERM": "dumb"])
        let terminal = await HostShell.environment(from: ["PATH": "/venv/bin:/usr/bin", "SHLVL": "1", "LANG": "it_IT.UTF-8"]) { "/other" }
        #expect(terminal["PATH"] == "/venv/bin:/usr/bin" && terminal["LC_CTYPE"] == nil)
    }

    /// On the Mac the user's mode decides, not config.json's `allow` or
    /// `ask`, which were written for the sandbox; only `deny` holds there.
    @Test func policiesByMode() async {
        let home = KuriHome(root: folder)
        let shells = ShellMode.allCases.map { mode in
            ShellTool(sandbox: Sandbox(home: home, settings: SandboxSettings(nil)), scratch: { _ in folder }, mode: mode)
        }
        let expected: [(ToolPolicy?, [ToolPolicy])] = [
            (nil, [.allow, .ask, .allow]), (.allow, [.allow, .ask, .allow]),
            (.ask, [.ask, .ask, .allow]), (.deny, [.deny, .deny, .deny]),
        ]
        for (configured, policies) in expected {
            let registry = ToolRegistry()
            await registry.setPolicies(configured.map { ["shell": $0] } ?? [:])
            for (shell, policy) in zip(shells, policies) {
                #expect(await registry.policy(for: shell) == policy, "\(shell.mode), config \(String(describing: configured))")
            }
        }
    }
}
