import Foundation
import KuriAgent
import KuriCore
import KuriSandbox
import KuriStore
import KuriTools

/// `kuri models` and `kuri sandbox`.
enum Commands {
    /// Every model `-m` and `/model` accept: the declared ones and, for
    /// providers that discover theirs, what they serve now (the engine's own
    /// discovery runs in the background and may not have finished).
    static func models(_ engine: Engine) async -> Int32 {
        let out = Stream.out
        let config = await engine.config
        var models = await engine.models
        for (name, provider) in config.providers.sorted(by: { $0.key < $1.key }) where provider.discoverModels == true {
            for id in (try? await engine.availableModels(provider: name)) ?? [] {
                let model = ModelRef(provider: name, model: id)
                if !models.contains(model) { models.append(model) }
            }
        }
        guard !models.isEmpty else {
            Stream.err.line("kuri: no models yet: add one in Kuri's Settings › Models")
            return 1
        }
        for model in models {
            out.line(model == config.defaultModel ? "\(model)  " + out.style("default", .dim) : model.description)
        }
        return 0
    }

    static func sandbox(_ action: Invocation.SandboxAction, _ engine: Engine) async -> Int32 {
        let out = Stream.out
        let settings = SandboxSettings(await engine.config.sandbox)
        switch action {
        case .status:
            switch await engine.sandbox.status {
            case .ready:
                out.line("Ready")
                out.line(out.style("\(settings.image) · \(settings.cpus) CPUs · \(settings.memoryMiB) MiB · stops after \(settings.idleMinutes) idle minutes", .dim))
            case .notInstalled:
                out.line("Not set up: kuri sandbox setup downloads a Linux kernel and the image (\(settings.image)).")
            case .installing(let step, _):
                out.line("Setting up: \(step)")
            case .failed(let message):
                out.line("Failed: \(message)")
                return 1
            }
            return 0
        case .setup:
            if await engine.sandbox.status == .ready {
                out.line("The sandbox is already set up.")
                return 0
            }
            let events = engine.events()
            let progress = Task {
                var lastStep = ""
                for await event in events {
                    guard case .sandboxChanged(.installing(let step, let fraction)) = event else { continue }
                    let percent = fraction.map { String(format: " %3.0f%%", $0 * 100) } ?? ""
                    if out.isTerminal {
                        out.write("\r\u{1B}[K\(step)" + out.style(percent, .dim))
                    } else if step != lastStep {
                        out.line(step)
                    }
                    lastStep = step
                }
            }
            defer { progress.cancel() }
            do {
                try await engine.setUpSandbox()
                out.endLine()
                out.line("Ready")
                return 0
            } catch {
                out.endLine()
                Stream.err.line("kuri: \(error.localizedDescription)")
                return 1
            }
        }
    }
}

/// Finding the conversation `-c`, `-r` and `/chat` mean, and how one is named.
enum Conversations {
    /// How many `-r` offers.
    static let offered = 10

    /// Most recently active first, archived ones left out.
    static func recent(in engine: Engine) async throws -> [Conversation] {
        try await engine.store.conversations().sorted { $0.updatedAt > $1.updatedAt }
    }

    static func latest(attachedTo path: String, in engine: Engine) async throws -> Conversation? {
        for conversation in try await recent(in: engine) where try await engine.folders(of: conversation.id).contains(where: { Folders.same($0.path, path) }) {
            return conversation
        }
        return nil
    }

    static func find(_ prefix: String, in engine: Engine) async throws -> Conversation {
        let matches = try await engine.store.conversations(includeArchived: true)
            .filter { $0.id.uuidString.lowercased().hasPrefix(prefix) }
        switch matches.count {
        case 0: throw UsageError(message: "no conversation's id starts with \(prefix)")
        case 1: return matches[0]
        default: throw UsageError(message: "\(matches.count) conversations' ids start with \(prefix): give more of it")
        }
    }

    /// Lists the recent conversations and reads a number; `nil` if none is chosen.
    static func pick(in engine: Engine) async throws -> Conversation? {
        let out = Stream.out
        let all = try await recent(in: engine)
        guard !all.isEmpty else { throw UsageError(message: "there are no conversations yet") }
        let shown = Array(all.prefix(offered))
        for (index, conversation) in shown.enumerated() {
            let folders = try await engine.folders(of: conversation.id).map { Folders.display($0.path) }
            let details = [ago(conversation.updatedAt)] + folders
            out.line(out.style(String(format: "%2d", index + 1), .dim) + "  " + title(of: conversation)
                     + out.style("  " + details.joined(separator: " · "), .dim))
        }
        out.write("Which one? " + out.style("(number, or Return to cancel)", .dim) + " ")
        guard let line = readLine(), let number = Int(line.trimmingCharacters(in: .whitespaces)),
              shown.indices.contains(number - 1)
        else { return nil }
        return shown[number - 1]
    }

    static func title(of conversation: Conversation) -> String {
        conversation.title.isEmpty ? "Untitled" : conversation.title
    }

    /// The start of its id that `-r` and `/chat` take: enough to tell
    /// conversations apart.
    static func shortID(of conversation: Conversation) -> String {
        String(conversation.id.uuidString.lowercased().prefix(8))
    }

    private static let ages = RelativeDateTimeFormatter()

    static func ago(_ date: Date) -> String {
        ages.localizedString(for: date, relativeTo: .now)
    }
}

/// What the line could become, offered under it as a command's argument
/// is typed. The line editor asks on every key, so these answer from what
/// the session already holds, never from the store or a provider.
enum Suggestions {
    /// While `/chat open` or `/chat delete` is typed: the conversations
    /// whose id starts with what follows, or whose title has all its words,
    /// most recent first. Each completes to the command with the id's start.
    static func chat(_ line: String, among conversations: [Conversation]) -> [LineEditor.Suggestion] {
        guard line.hasPrefix("/chat ") else { return [] }
        let rest = line.dropFirst("/chat ".count)
        guard let space = rest.firstIndex(of: " ") else { return [] }
        let action = rest[..<space]
        guard action == "open" || action == "delete" else { return [] }
        let query = rest[space...].trimmingCharacters(in: .whitespaces).lowercased()
        let words = query.split(separator: " ")
        return conversations
            .filter { conversation in
                let title = conversation.title.lowercased()
                return conversation.id.uuidString.lowercased().hasPrefix(query) || words.allSatisfy { title.contains($0) }
            }
            .prefix(LineEditor.suggestionsShown)
            .map { conversation in
                let id = Conversations.shortID(of: conversation)
                return LineEditor.Suggestion(line: "/chat \(action) \(id)", title: Conversations.title(of: conversation),
                                             detail: "\(id) · \(Conversations.ago(conversation.updatedAt))")
            }
    }

    /// While `/model` is typed: the models whose name has every word that
    /// follows, in the order `/model` lists them.
    static func model(_ line: String, among models: [ModelRef], default defaultModel: ModelRef?) -> [LineEditor.Suggestion] {
        guard line.hasPrefix("/model ") else { return [] }
        let words = line.dropFirst("/model ".count).lowercased().split(separator: " ")
        return models
            .filter { model in words.allSatisfy { model.description.lowercased().contains($0) } }
            .prefix(LineEditor.suggestionsShown)
            .map { model in
                LineEditor.Suggestion(line: "/model \(model)", title: model.description,
                                      detail: model == defaultModel ? "default" : "")
            }
    }

    /// While `/mode` is typed: the modes that start with what follows.
    static func mode(_ line: String) -> [LineEditor.Suggestion] {
        guard line.hasPrefix("/mode ") else { return [] }
        let query = line.dropFirst("/mode ".count).lowercased()
        return ShellMode.allCases.filter { $0.rawValue.hasPrefix(query) }.map { mode in
            LineEditor.Suggestion(line: "/mode \(mode.rawValue)", title: mode.rawValue, detail: Session.summary(of: mode))
        }
    }
}

/// The folders a new conversation gets, and how paths are compared and shown.
enum Folders {
    static var current: String {
        FileManager.default.currentDirectoryPath
    }

    /// The current folder unless `--no-folder`, then `--add`'s. Not a whole
    /// home folder or disk on its own, though: that's more than a session
    /// opened by habit should get, and `--add` says it on purpose.
    static func forNewConversation(_ invocation: Invocation) throws -> ([ConversationFolder], note: String?) {
        var folders: [ConversationFolder] = []
        var note: String?
        if invocation.attachCurrentFolder {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            if same(current, home) || same(current, "/") {
                note = "\(display(current)) isn't attached: it's your whole \(same(current, "/") ? "disk" : "home folder"). --add attaches it anyway."
            } else {
                folders.append(ConversationFolder(path: current, readOnly: invocation.readOnly))
            }
        }
        for path in invocation.extraFolders {
            let resolved = try resolve(path)
            if !folders.contains(where: { same($0.path, resolved) }) {
                folders.append(ConversationFolder(path: resolved, readOnly: invocation.readOnly))
            }
        }
        return (folders, note)
    }

    /// An absolute path to an existing folder, from what was typed.
    static func resolve(_ path: String) throws -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(filePath: expanded, relativeTo: URL(filePath: current, directoryHint: .isDirectory)).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw UsageError(message: "no folder at \(path)")
        }
        return url.path
    }

    static func same(_ a: String, _ b: String) -> Bool {
        func canonical(_ path: String) -> String {
            URL(filePath: path).resolvingSymlinksInPath().standardizedFileURL.path
        }
        return canonical(a) == canonical(b)
    }

    static func display(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    static func describe(_ folder: ConversationFolder) -> String {
        display(folder.path) + (folder.readOnly ? " (read-only)" : "")
    }
}
