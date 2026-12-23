import Foundation
import KuriConfig
import KuriCore
import KuriInference
import KuriStore
import KuriTools
import Testing
@testable import KuriAgent

/// The shell on the user's Mac (decision 0029), through the engine. The
/// sandbox is never set up here, so only a conversation on the Mac has a shell.
extension EngineTests {
    private struct Fixture {
        let engine: Engine
        let conversation: UUID
        let folder: URL
        let home: KuriHome

        func clean() async {
            await engine.shutdown()
            try? FileManager.default.removeItem(at: home.root)
        }

        func outputs() async throws -> [ToolResult] {
            try await engine.store.items(of: conversation).compactMap {
                if case .toolResult(let result) = $0.payload { result } else { nil }
            }
        }
    }

    private func onTheMac(_ replies: [String], tools: [String: ToolPolicy]? = nil) async throws -> Fixture {
        StubResponsesProtocol.requestBodies.withLock { $0 = [] }
        StubResponsesProtocol.bodies.withLock { $0 = replies }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubResponsesProtocol.self]
        let root = FileManager.default.temporaryDirectory.appending(path: "kuri-host-\(UUID().uuidString)")
        let home = KuriHome(root: root)
        try home.prepare()
        let folder = root.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let engine = Engine(
            home: home, store: try Store(url: home.database),
            config: Config(defaultModel: ModelRef("stub/m"),
                           providers: ["stub": ProviderConfig(format: .openResponses, baseURL: URL(string: "http://stub.test/v1"))],
                           tools: tools, generateTitles: false),
            mcpConfig: MCPConfig(), factory: ProviderFactory(session: URLSession(configuration: configuration)))
        await engine.start()
        let conversation = try await engine.newConversation().id
        try await engine.setFolders([ConversationFolder(path: folder.path(percentEncoded: false))], for: conversation)
        return Fixture(engine: engine, conversation: conversation, folder: folder, home: home)
    }

    private static func shell(_ command: String, id: String = "c1") -> String {
        let arguments = String(decoding: try! JSONEncoder().encode(["command": command]), as: UTF8.self)
        let call = String(decoding: try! JSONEncoder().encode(
            ["type": "function_call", "id": "f\(id)", "call_id": id, "name": "shell", "arguments": arguments]), as: UTF8.self)
        return StubResponsesProtocol.sse([
            #"{"type":"response.output_item.done","item":\#(call)}"#, #"{"type":"response.completed","response":{}}"#,
        ])
    }

    private static let done = StubResponsesProtocol.sse([
        #"{"type":"response.output_item.done","item":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Done."}]}}"#,
        #"{"type":"response.completed","response":{}}"#,
    ])

    private func request(_ index: Int) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: StubResponsesProtocol.requestBodies.withLock { $0[index] })
    }

    private func toolNames(_ request: JSONValue) -> [String] {
        guard case .array(let tools) = request["tools"] else { return [] }
        return tools.compactMap { $0["name"]?.stringValue }
    }

    @Test func onTheMacCommandsAskAndRunInTheFolder() async throws {
        // `allow` was written for the sandbox: on the Mac commands ask.
        let fixture = try await onTheMac([Self.shell("basename \"$PWD\""), Self.done], tools: ["shell": .allow])
        let (engine, conversation) = (fixture.engine, fixture.conversation)
        let events = engine.events()
        #expect(await engine.shellMode(of: conversation) == .sandbox)
        try await engine.setShellMode(.host, for: conversation)
        try await engine.send("Where are you?", to: conversation)

        var switched: ShellMode?, approvals = 0
        for await event in events {
            if case .shellModeChanged(conversation, let mode) = event { switched = mode }
            if case .inputRequested(let asked) = event, case .approval(let approval) = asked.kind {
                approvals += 1
                #expect(approval.hostCommand == HostCommand(command: "basename \"$PWD\"",
                                                            folder: fixture.folder.path(percentEncoded: false), isScratch: false))
                #expect(try await fixture.outputs().isEmpty)
                // An approval says where its command runs, so that can't change under it.
                await #expect(throws: KuriError.self) { try await engine.setShellMode(.sandbox, for: conversation) }
                await engine.respond(to: asked.id, with: .approved(true))
            }
            if case .turnFinished = event { break }
        }
        #expect(switched == .host && approvals == 1)
        #expect(try await fixture.outputs().map(\.output) == ["Exit code 0.\nproject\n"])

        let first = try request(0)
        #expect(toolNames(first).contains("shell"))
        let instructions = try #require(first["instructions"]?.stringValue)
        #expect(instructions.contains("on the user's Mac, as the user") && instructions.contains("The user approves each command"))
        #expect(instructions.contains(fixture.folder.path(percentEncoded: false)) && !instructions.contains("/work"))
        await fixture.clean()
    }

    @Test func withoutAskingNothingWaits() async throws {
        let fixture = try await onTheMac([Self.shell("echo hi > made; cat made"), Self.done], tools: ["shell": .ask])
        let events = fixture.engine.events()
        try await fixture.engine.setShellMode(.hostAuto, for: fixture.conversation)
        try await fixture.engine.send("Go", to: fixture.conversation)
        for await event in events {
            if case .inputRequested = event { Issue.record("it asked") }
            if case .turnFinished = event { break }
        }
        #expect(try await fixture.outputs().map(\.output) == ["Exit code 0.\nhi\n"])
        #expect(try request(0)["instructions"]?.stringValue?.contains("Commands run right away") == true)
        await fixture.clean()
    }

    @Test func aDeniedShellStaysDenied() async throws {
        let fixture = try await onTheMac([Self.shell("touch ran"), Self.done], tools: ["shell": .deny])
        let events = fixture.engine.events()
        try await fixture.engine.setShellMode(.hostAuto, for: fixture.conversation)
        try await fixture.engine.send("Go", to: fixture.conversation)
        for await event in events { if case .turnFinished = event { break } }
        #expect(!toolNames(try request(0)).contains("shell"))
        #expect(try await fixture.outputs().map(\.isError) == [true])
        #expect(!FileManager.default.fileExists(atPath: fixture.folder.appending(path: "ran").path))
        await fixture.clean()
    }

    /// Every conversation shares one registry: a chat on the Mac mustn't
    /// give the others its shell.
    @Test func onlyTheSwitchedConversationIsOnTheMac() async throws {
        let fixture = try await onTheMac([Self.shell("touch ran"), Self.done])
        let engine = fixture.engine
        try await engine.setShellMode(.hostAuto, for: fixture.conversation)
        let other = try await engine.newConversation().id
        try await engine.setFolders([ConversationFolder(path: fixture.folder.path(percentEncoded: false))], for: other)
        #expect(await engine.shellMode(of: other) == .sandbox)
        let events = engine.events()
        try await engine.send("Go", to: other)
        for await event in events { if case .turnFinished = event { break } }
        #expect(!toolNames(try request(0)).contains("shell"))
        #expect(!FileManager.default.fileExists(atPath: fixture.folder.appending(path: "ran").path))
        #expect(await engine.toolCatalog().contains { $0.name == "shell" } == false)

        try await engine.delete(fixture.conversation)
        #expect(await engine.shellModes.isEmpty)
        await fixture.clean()
    }

    /// Quitting with a host command waiting for a yes: the relaunch is back
    /// in the sandbox, where the shell runs without asking. The command must
    /// not come back there.
    @Test func aRelaunchDoesntRunACommandLeftWaiting() async throws {
        let fixture = try await onTheMac([Self.shell("touch ran")])
        let (engine, conversation) = (fixture.engine, fixture.conversation)
        let events = engine.events()
        try await engine.setShellMode(.host, for: conversation)
        try await engine.send("Go", to: conversation)
        for await event in events { if case .inputRequested = event { break } }
        #expect(try await engine.store.turns(of: conversation).last?.status == .running)

        // What the next launch does with what's in the database now.
        let next = try Store(url: fixture.home.database)
        try await next.recoverInterruptedTurns()
        #expect(try await next.turns(withStatus: .awaitingInput).isEmpty)
        let turn = try await next.turns(of: conversation).last
        #expect(turn?.status == .failed && turn?.error == "Interrupted")
        #expect(!FileManager.default.fileExists(atPath: fixture.folder.appending(path: "ran").path))
        await fixture.clean()
    }

    @Test func quittingKillsARunningCommand() async throws {
        let fixture = try await onTheMac([Self.shell("echo $$ > pid; sleep 60")])
        let file = fixture.folder.appending(path: "pid")
        try await fixture.engine.setShellMode(.hostAuto, for: fixture.conversation)
        try await fixture.engine.send("Go", to: fixture.conversation)
        var pid: pid_t?
        while pid == nil {
            try await Task.sleep(for: .milliseconds(20))
            pid = (try? String(contentsOf: file, encoding: .utf8)).flatMap { Int32($0.trimmingCharacters(in: .newlines)) }
        }
        await fixture.engine.shutdown()
        var gone = false
        for _ in 0..<40 where !gone {
            gone = kill(pid!, 0) != 0
            if !gone { try await Task.sleep(for: .milliseconds(50)) }
        }
        #expect(gone)
        await fixture.clean()
    }

    /// Kuri can stay open for weeks: a chat left alone goes back.
    @Test func aConversationLeftAloneGoesBackToTheSandbox() async throws {
        let fixture = try await onTheMac([])
        let events = fixture.engine.events()
        await fixture.engine.setHostIdle(.milliseconds(80))
        try await fixture.engine.setShellMode(.hostAuto, for: fixture.conversation)
        var modes: [ShellMode] = []
        for await event in events {
            if case .shellModeChanged(_, let mode) = event { modes.append(mode) }
            if modes.count == 2 { break }
        }
        #expect(modes == [.hostAuto, .sandbox])
        #expect(await fixture.engine.shellMode(of: fixture.conversation) == .sandbox)
        await fixture.clean()
    }
}

extension Engine {
    fileprivate func setHostIdle(_ duration: Duration) { hostIdle = duration }
}
