/// Where the `shell` tool runs a conversation's commands (decision 0029).
/// Every conversation starts in the sandbox, and only the user switches it:
/// no tool and no config key does.
public enum ShellMode: String, Sendable, Hashable, CaseIterable {
    case sandbox
    /// On the user's Mac, asking before each command.
    case host
    /// On the user's Mac, without asking.
    case hostAuto = "host auto"

    public var isHost: Bool { self != .sandbox }
}
