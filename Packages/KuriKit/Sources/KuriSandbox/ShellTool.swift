import Foundation
import KuriCore
import KuriStore
import KuriTools

/// Runs the conversation's commands: in its Linux container, or on the
/// user's Mac when they switched it there (decision 0029). The only way the
/// model touches files: listing, reading, searching and editing all go
/// through it, on the folders mounted at `/work`, or where they really are.
public struct ShellTool: Tool {
    public static let name = "shell"
    static let defaultTimeout = 120
    static let maxTimeout = 900
    /// Characters returned to the model: the start and, mostly, the end.
    static let headCharacters = 8_000
    static let tailCharacters = 20_000

    let sandbox: Sandbox
    let scratch: @Sendable (UUID) -> URL
    let mode: ShellMode

    public init(sandbox: Sandbox, scratch: @escaping @Sendable (UUID) -> URL, mode: ShellMode = .sandbox) {
        self.sandbox = sandbox
        self.scratch = scratch
        self.mode = mode
    }

    /// On the Mac, the mode decides whether commands ask.
    public var chosenPolicy: ToolPolicy? {
        switch mode {
        case .sandbox: nil
        case .host: .ask
        case .hostAuto: .allow
        }
    }

    private static func description(_ mode: ShellMode) -> String {
        guard mode.isHost else {
            return """
                Run a shell command in this conversation's Linux sandbox and get its output and exit code. \
                The working directory is /work, where the conversation's folders are (see your instructions). \
                Files written under /work persist; everything else is disposable, since the container may be \
                restarted. There is no network access. Commands run with /bin/sh -lc; call bash explicitly for \
                bash features. Use it to list, read, search and edit files, and to run programs. Keep commands \
                non-interactive, and pass timeout_seconds for long ones.
                """
        }
        let approval = mode == .host
            ? "The user approves each command before it runs."
            : "Commands run right away: the user doesn't see them first."
        return """
            Run a shell command on the user's Mac and get its output and exit code. It runs as the user, with \
            their programs and network access, starting in the conversation's first folder (see your \
            instructions). \(approval) Changes are made to their real files. This is macOS, with its BSD \
            versions of sed, date and other tools. Commands run with /bin/bash -c (version 3.2); call zsh \
            explicitly for its features. Use it to list, read, search and edit files, and to build and run programs. Keep \
            commands non-interactive, and pass timeout_seconds for long ones. To leave a program running in \
            the background, send its output to a file.
            """
    }

    public var spec: ToolSpec {
        ToolSpec(name: Self.name, description: Self.description(mode), parameters: Self.parameters)
    }

    private static let parameters: JSONValue = [
        "type": "object",
        "properties": [
            "command": ["type": "string", "description": "The command line to run."],
            "timeout_seconds": [
                "type": "integer", "minimum": 1, "maximum": 900,
                "description": "Stop the command after this many seconds. Default 120.",
            ],
        ],
        "required": ["command"],
    ]

    private struct Arguments: Decodable {
        let command: String
        let timeout_seconds: Int?
    }

    public func run(arguments: Data, context: ToolContext) async throws -> ToolOutput {
        let args = try decode(Arguments.self, from: arguments)
        guard !args.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .error("`command` is empty.")
        }
        let timeout = min(max(args.timeout_seconds ?? Self.defaultTimeout, 1), Self.maxTimeout)
        let scratch = scratch(context.conversationID)
        let result: CommandResult
        if mode.isHost {
            // The scratch folder is made on first use. A folder of the
            // user's that's gone stays gone: the command says so.
            if context.folders.isEmpty {
                try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            }
            result = try await HostShell.run(args.command, in: Self.hostDirectory(folders: context.folders, scratch: scratch),
                                             environment: await HostShell.environment(),
                                             timeout: .seconds(timeout), onOutput: context.progress)
        } else {
            let mounts = SandboxMounts.plan(folders: context.folders, scratch: scratch)
            result = try await sandbox.run(args.command, conversationID: context.conversationID, mounts: mounts,
                                           timeout: .seconds(timeout), onOutput: context.progress)
        }
        return Self.output(for: result, timeout: timeout)
    }

    /// What a call would run on the Mac; `nil` in the sandbox, and for
    /// arguments that can't be read, which `run` turns down.
    public func hostCommand(arguments: Data, folders: [ConversationFolder], conversationID: UUID) -> HostCommand? {
        guard mode.isHost, let args = try? decode(Arguments.self, from: arguments) else { return nil }
        let folder = Self.hostDirectory(folders: folders, scratch: scratch(conversationID))
        return HostCommand(command: args.command, folder: folder.path(percentEncoded: false), isScratch: folders.isEmpty)
    }

    /// Where commands start on the Mac: the first attached folder, or the
    /// conversation's scratch folder when none is.
    public static func hostDirectory(folders: [ConversationFolder], scratch: URL) -> URL {
        folders.first.map { URL(filePath: $0.path, directoryHint: .isDirectory) } ?? scratch
    }

    static func output(for result: CommandResult, timeout: Int) -> ToolOutput {
        let status = if result.timedOut {
            "Timed out after \(timeout) s; the command was stopped."
        } else {
            "Exit code \(result.exitCode.map(String.init) ?? "unknown")."
        }
        let text = result.output.isEmpty ? "(no output)" : trimmed(result.output)
        return ToolOutput("\(status)\n\(text)", isError: result.timedOut)
    }

    /// Long output keeps its start and end; errors tend to be at the end.
    static func trimmed(_ output: String) -> String {
        guard output.count > headCharacters + tailCharacters else { return output }
        let head = output.prefix(headCharacters)
        let tail = output.suffix(tailCharacters)
        return "\(head)\n[… \(output.count - headCharacters - tailCharacters) characters …]\n\(tail)"
    }
}
