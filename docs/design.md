# Kuri's design in detail

The [README](../README.md) gives the overview. This document explains how each part works; [flows.html](flows.html) shows the same parts in motion, [config.md](config.md) lists every configuration key, and [decisions/](decisions/) records why things are the way they are.

## Conversation model: items, not messages

A conversation is an ordered list of **items**, close to the Open Responses item model:

| Item | Meaning |
|---|---|
| `message` | A user or assistant message: its text (stored as Open Responses content parts) |
| `reasoning` | The model's reasoning: readable text plus optional opaque provider data |
| `toolCall` | The model asked to run a tool: call id, tool name, raw JSON arguments |
| `toolResult` | The output for a call id, with an error flag |
| `compaction` | A summary that stands in for the start of the conversation, up to the item it names |

Kuri is **stateless towards providers**: every request carries the history it needs, rebuilt from the database. That keeps behaviour identical across providers (local runtimes don't support server-side state anyway), works offline, and makes switching model mid-conversation trivial. The database is the source of truth.

## A turn

1. The user's message is stored as an item and a `turn` row is opened.
2. `TurnRunner` builds the request: instructions (base prompt, memories, attached folders, date, and the schema of the blocks the client draws natively, [decision 0026](decisions/0026-reply-blocks.md)) + the history (the latest summary, then everything it doesn't cover) + the specs of enabled tools. If that would overflow the model's context, it compacts first.
3. The provider streams `InferenceEvent`s. Deltas go straight to the UI; completed items are persisted as they arrive.
4. If the model called tools: each call is checked against its permission policy (`allow` / `ask` / `deny`), run, its output capped, and stored as a `toolResult`. Consecutive calls to read-only tools that run without asking go concurrently; anything that may change something, or needs the user, runs alone. Results are stored in call order either way. Back to step 2.
5. Otherwise the turn closes with its stop reason and token usage.

Guards against runaway turns: a round limit per turn, detection of identical repeated calls, and a cap on tool output size.

**Fallback models.** A model can list `fallbacks` in `config.json`. When a request fails before the model produced anything, the round is sent again to the next fallback, with that model's provider, settings and instructions (no tools mentioned if it can't use them), and `.modelFallback` tells the app which model took over and why. The fallback keeps the rest of the turn; the next turn starts with the conversation's model again. A request that fails after storing output isn't retried, since that would store it twice, and Stop never falls back. Only the conversation's model has fallbacks: titles and summaries don't.

**Titles.** A conversation starts with a provisional title, the first line of its first message. After its first completed turn, if `generateTitles` is on and the title is still the provisional one, the utility model (or the conversation's model) writes a 2-to-6-word title from the first exchange, in the background; labels, quotes and trailing punctuation are cleaned off. A title the user changed meanwhile is left alone, a failure keeps the provisional one, and quitting cancels any title still being written. A client can turn titles off for its engine (`Engine.open(titles: false)`): `kuri -p` does, since it exits as its turn ends.

**Messages sent during a turn are queued.** While a conversation is busy (a turn or a compaction), `Engine.send` queues the message instead of failing. The running turn takes the queue at each step boundary: after a tool round, and when its answer would otherwise end the turn, so the message joins the same turn and the next request includes it. A message that arrives after the turn has ended, or was queued before Stop, starts the next turn as soon as the conversation is free. Queued messages can be removed before delivery; they live in memory only.

**Clarify and approvals suspend the turn.** The `clarify` tool asks the user and *waits*: the answer is the tool's return value, so the model continues the same turn. A tool whose policy is `ask` waits the same way for Allow or Deny. While waiting, the turn's status is `awaiting_input`.

**Turns survive a relaunch.** Nothing extra is stored for a pending question: the tool call is already persisted, and a `toolCall` with no matching `toolResult` in an `awaiting_input` turn *is* the pending state. On launch, `Engine.resumePendingTurns()` re-runs those calls through the normal path, which asks the question (or for approval) again, and the turn carries on. Turns that were mid-stream when Kuri quit can't be resumed safely (a tool might have half-run), so they're marked failed with "Interrupted"; so are turns whose commands ran on the Mac, even when one was only waiting for a yes, because the chat is back in the sandbox by then and the shell there doesn't ask ([decision 0029](decisions/0029-commands-on-the-mac.md)). **Continue** (`Engine.continueConversation`) starts a turn without a new message, after an interrupted, failed or stopped turn; a call left without a result gets a placeholder result, so the model knows and moves on. **Retry** (`Engine.retry`) answers the last user message again: everything after it is deleted (the one exception to append-only items, [decision 0016](decisions/0016-retry-replaces-the-answer.md)) and a new turn starts from it.

**When a provider stops answering**, connection failures are reported as the provider being unreachable, naming its endpoint and whether it went away mid-reply, rather than in URLSession's networking terms: most providers are local servers.

## Compaction

A long conversation is summarized so it keeps fitting in the model's context.

- **When.** Before each request, if it would fill `compactAt` (75% by default, set in Settings › General or `config.json`) of the model's `contextWindow` (set per model in `config.json`; estimated at about four characters per token). Without a `contextWindow`, only on demand: the toolbar's context meter has a Compact action.
- **What's kept.** The latest exchange stays verbatim: everything from the latest user message on. If that alone is too big (more than two thirds of `compactAt`, so the next request doesn't compact again), only its tail is kept, cut where it doesn't separate a tool call from its result.
- **How it's stored.** The summary is a `compaction` item appended at the end, naming the last item it covers (`throughItemID`). The next request carries the summary, then every item after that one. Storage stays append-only and the transcript keeps everything; only the model's view shrinks. The next compaction folds the previous summary into the new one.
- **Who writes it.** The `utilityModel` if one is set, otherwise the conversation's model, from a plain-text transcript (tool results truncated) and instructions to keep goals, decisions, facts verbatim, tool outcomes, plan state and open questions.
- **Exact details after the fact.** `conversation_search` with `scope: "this_chat"` searches what a summary replaced.

## Providers

`open-responses` covers every OpenAI-style server.

`anthropic-messages` speaks Anthropic's Messages API (and the servers that copy it, Ollama among them). Items become alternating user and assistant messages of content blocks: consecutive items on one side merge, tool results lead their message, a result whose call was summarized away is left out, and a conversation that ends on the assistant's side gets a closing "Continue." (current models refuse prefills). Every request turns on adaptive thinking with summaries and asks for automatic prompt caching, which pays off because Kuri resends the whole conversation every round; request bodies are encoded with sorted keys so the same history is always the same bytes. Thinking comes back as `reasoning` items whose opaque state is the block's signature (or the whole block, when redacted). A signature is only valid with the exact history it was produced from, so Kuri replays thinking only within the current exchange, never from before a compaction, and asks the API to drop rather than refuse any block that no longer matches (see [decision 0014](decisions/0014-anthropic-thinking-replay.md)).

`apple-foundation-models` runs Apple's on-device model through the FoundationModels framework: each request becomes a fresh `LanguageModelSession` over a transcript rebuilt from the items (user-side and assistant-side text; tool calls and results from earlier turns with other models are described in words), and the reply streams back as text deltas. That model gets no tools: its 4,096-token context would be mostly spent on Kuri's tool definitions, and FoundationModels runs tools inside its own session, outside Kuri's policies and persistence (see [decision 0013](decisions/0013-apple-model-text-only.md)). A provider says whether it supports tools; when it doesn't, requests carry none and the instructions don't mention any.

Every adapter implements one method — `stream(InferenceRequest) -> AsyncThrowingStream<InferenceEvent>` — and maps its wire format to the shared item model in both directions. No official Swift SDK exists for these providers, so the adapters are hand-written over `URLSession` and a small SSE parser. A stream may stay silent for up to ten minutes before it fails: local servers queue requests and can take minutes over a long prompt before the first byte. Error responses show the server's own message when it sends one in the usual `{"error": {"message"}}` shape.

## Tools

**Policies.** `allow` runs the call, `ask` shows an approval panel first, `deny` hides the tool from the model entirely. Rules come from `config.json` (`tools`, by the name the model sees, for any tool) and `mcp.json` (`tools` inside a server, by the server's own names). An exact name beats a `*` glob, a longer glob beats a shorter one, and `config.json` wins over `mcp.json` on the same name. A tool can also carry a policy the user chose for one conversation (`chosenPolicy`), which only a `deny` beats: the shell on the Mac does.

**Built-in tools in detail.**

- `clarify` blocks the turn and shows a panel with the questions (and suggested answers, if the model gave any). The answers come back as the tool's result.
- `tasklist` has no table: the current plan is the arguments of the latest successful call. The app pins it above the composer while it has open tasks (or shows it in the inspector when that's open). There it takes room only for its folded height: unfolded, it floats up over the transcript, and when the inspector opens or closes it goes or comes back with a short fade once the slide is over (`toggleInspector()`, the one way the inspector is shown or hidden), so the transcript is never laid out again at every frame. The user's own edits, made in the inspector, are stored the same way: a `tasklist` call and its result with an id starting `kuri_user_tasklist_`, delivered at the next step boundary when a turn is running ([decision 0021](decisions/0021-inspector.md)).
- `memory` entries appear in every conversation's instructions with a short id (`m12`), so the model edits them directly. All changes in a call land atomically, and the call fails if the entries would exceed 4,000 characters in total, so the model has to make room in the same call. The tool's description spells out what *not* to save. You can view and edit memories in Settings.
- `conversation_search` matches any of the words (as prefixes, ranked by how many match), groups hits by conversation, and returns each hit with the messages before and after it. By default it searches the other conversations; `scope: "this_chat"` searches only the part of the current conversation that a summary replaced, to recover exact details after compaction. (If nothing was summarized yet, it searches the other conversations instead and says so.)

**No file tools.** The shell lists, reads, searches and writes files; separate `read_file`/`write_file`/`edit_file` tools would only duplicate it. One tool, one path namespace, one place to sandbox (or, when the user says so, [their Mac](#commands-on-the-mac)).

**No artifacts.** A file the model creates is just a file, in an attached folder or in the conversation's scratch folder. There is no separate concept of generated documents to store, list or preview.

## MCP

`KuriMCP` connects to the servers in `mcp.json` with the official [MCP Swift SDK](https://github.com/modelcontextprotocol/swift-sdk), over stdio or Streamable HTTP.

- **Same file format as other MCP clients.** Servers are declared under `mcpServers`, so existing snippets paste straight in. Kuri adds two optional keys per server: `enabled` and `tools` (policies).
- **Hot-reload.** The config folder is watched (and Kuri › Reload Settings, ⇧⌘R, reloads on demand); `MCPManager.apply` diffs the new file against what's running. New or changed servers (re)connect, removed or disabled ones disconnect, untouched ones are left alone.
- **Runtime discovery.** Tools come from `tools/list` (following pagination) and are refreshed on `notifications/tools/list_changed`. They join the registry as `<server>__<tool>` (sanitized to `[A-Za-z0-9_-]`, at most 64 characters). Discovery state lives in memory, not in the database.
- **Default policies from the server.** A tool annotated `readOnlyHint` runs without asking; any other asks first. `config.json` and `mcp.json` rules override this.
- **stdio servers** are launched by Kuri's own `ProcessTransport`, which owns the child process and is driven by readability callbacks, so an idle server costs nothing. (The SDK's stdio transport takes file descriptors and polls them.) Their stderr is kept as a short log shown in Settings, and a server that exits is marked as failed and its tools removed until it's reconnected.
- **`PATH`.** Apps launched from Finder get a minimal `PATH`, so `npx` or `uvx` wouldn't be found. Kuri asks the user's login shell for its `PATH` once (`LoginShell`, in `KuriConfig`) and uses it for every stdio server, and for commands on the Mac.
- **Remote servers** get their `headers` (secret references resolved) on every request. OAuth isn't supported yet.
- **Cancellation.** Stopping a turn cancels an in-flight call on the server too (`notifications/cancelled`).

Settings › Tools lists every server with its state, the server's own name and version, its tools and their policies, the log, and a Reconnect button.

## Sandbox

`KuriSandbox` gives each conversation a Linux container on Apple's [Containerization](https://github.com/apple/containerization) package. Each container is its own lightweight VM, run by Virtualization.framework in a separate system process, so a misbehaving VM can't take the app down; there's no extra XPC service to maintain.

- **One container per conversation, one kind of container.** Started on the first `shell` call (about half a second, VM boot included), reused for later commands (tens of milliseconds each), stopped after `idleMinutes` without one (10 by default), and recreated when the conversation's folders change.
- **The container is disposable; the folders are not.** One attached folder is mounted at `/work`, several at `/work/<name>`; with none, a per-conversation scratch folder (`~/.config/kuri/scratch/<id>`) is. Read-only folders are mounted read-only. Edits land directly on disk; anything else (installed packages, files outside `/work`) disappears with the container.
- **No network.** Containers get no network interface at all.
- **The shell is the only way the model touches files.** Commands run with `/bin/sh -lc` from `/work`, with a timeout (120 s by default, 900 at most). Output keeps its start and end when it's long; stopping the turn kills the command.
- **The image** is Kuri's own by default, `ghcr.io/haruno19/kuri-sandbox` ([decision 0022](decisions/0022-kuri-sandbox-image.md)): `python:3-slim` (Debian with bash, coreutils and Python) plus poppler-utils, pandoc, ImageMagick, ripgrep, jq, git and sqlite3, and the Python libraries pypdf, pdfplumber, pandas, openpyxl, python-docx, Pillow and matplotlib. Since there's no network, what the image ships with is what the model can use; with Kuri's image its instructions say what's there. `Sandbox/Dockerfile` defines it, `.github/workflows/sandbox-image.yml` builds it for arm64 and publishes it to GitHub's container registry when `Sandbox/` changes, tagged with `Sandbox/VERSION`; `SandboxSettings.kuriImage` pins that tag, and a test keeps the two in step. Settings › Sandbox also offers plain `python:3-slim`, or any other image as `sandbox.image`.
- **Setup, once** (Settings › Sandbox). It downloads:
  - a Linux kernel: Kata Containers publishes its container-tuned kernel only inside its release tarball (about 680 MB), so Kuri downloads it once and keeps just the kernel;
  - Apple's init filesystem (`ghcr.io/apple/containerization/vminit`, matching the package version);
  - the container image, unpacked once into a snapshot that each container clones (APFS copy-on-write).
  After that the sandbox works offline. Everything lives in `~/.config/kuri/sandbox`: about 0.8 GB with `python:3-slim` and an estimated 1.6 GB with Kuri's image (a 254 MB download against 45 MB), mostly image layers, Apple's init filesystem and the unpacked snapshot (the kernel itself is 18 MB). The `shell` tool only appears once setup is done, except in chats switched to the Mac.
- **The model is told where things are:** its instructions say which folder of the user's is mounted where (or that `/work` is a scratch folder).
- **Testing.** Starting a VM needs the `com.apple.security.virtualization` entitlement on the running executable, which `swift test` can't have; the package tests cover the logic, and real VMs are exercised by a signed executable and by the app.
- **Not covered by design:** macOS-native commands (`xcodebuild`, `open`…) and anything that needs the network. That's what running commands on the Mac is for.

### Commands on the Mac

The user can switch a conversation's shell from its container to the Mac itself ([decision 0029](decisions/0029-commands-on-the-mac.md)), asking before each command or not: `ShellMode` is `sandbox`, `host` or `host auto`.

- **Where the mode lives.** In `Engine.shellModes`, in memory only. `setShellMode` refuses during a turn, a relaunch starts every conversation in the sandbox, and `hostIdle` (an hour, counted from the last turn or switch, sleep included) takes one back. Every change is a `.shellModeChanged` event.
- **How a turn gets it.** The registry is shared by every conversation, so it always holds the sandbox's shell. A turn on the Mac brings a `ShellTool` of its own (`TurnRunner.ownTools`), which takes the place of the registry's for that turn only and works without the sandbox set up.
- **Running a command.** `HostShell` starts `/bin/bash -c` with `posix_spawn` in the first attached folder, or the scratch folder: in a session of its own (so a timeout, Stop or quitting kills everything it started, and nothing can wait on a terminal), with default signals and none of Kuri's file descriptors. stdout and stderr share a pipe, so they come out in order. Live output goes out at most 30 times a second. A program left in the background doesn't hold the call: half a second after the command itself ends, its output is taken as it is.
- **Environment.** Kuri's own, with the login shell's `PATH` and a UTF-8 locale when it was opened from Finder. `kuri`, started from a shell (`SHLVL`), keeps the terminal's.
- **Approvals** carry a `HostCommand`: the command as `ShellTool` decoded it and the folder it will start in. Clients show that, with `showingInvisibles`, rather than reading the arguments again.
- **What the model is told.** The tool's description and the instructions say commands run on the user's Mac, whether each is approved, and the folders' real paths, with the read-only ones to be left alone. Nothing enforces that last part.

## Configuration

Everything lives in `~/.config/kuri`. The location resolves in this order: the `KURI_HOME` environment variable, then `$XDG_CONFIG_HOME/kuri`, then `~/.config/kuri`.

```
~/.config/kuri/
├─ config.json     providers, models, defaults, tool policies, sandbox settings
├─ mcp.json        MCP servers
├─ kuri.sqlite     conversations, turns, items, memories
├─ kuri.lock       held by the running engine: one at a time
├─ scratch/        per-conversation working folders (mounted when no folder is attached)
└─ sandbox/        Linux kernel, images and snapshots for the sandbox
```

**One engine at a time.** The app and `kuri` in a terminal each open an engine of their own on this folder, so `Engine.open` takes an exclusive `flock` on `kuri.lock` before it touches the database, and fails with `homeInUse` naming the process that holds it ("kuri (process 4242) is already using ~/.config/kuri"). The file holds the holder's name and process id, so each client can offer to quit the other: kuri, at a terminal, asks the app to quit as you would and opens once it has; the app shows Quit kuri… beside Try Again and, once confirmed, sends kuri SIGTERM, which ends its session cleanly. Each checks that the id still runs the other client (`proc_pidpath`) before acting on it. Running turns, queues, open questions and VMs live in an engine's memory, and its startup marks turns left `running` as interrupted, so two engines would trip over each other. The kernel drops the lock when the process exits, so a crash leaves nothing stale ([decision 0028](decisions/0028-command-line-client.md)).

Every key is documented in [config.md](config.md). Both config files are **JSON5**: comments, unquoted keys and trailing commas are fine (decoded with Foundation's `JSONDecoder.allowsJSON5`, no extra dependency). Kuri writes a commented template on first launch. The files are the only source of truth for providers, models and MCP servers; nothing about them is copied into the database.

`config.json`:

```json5
{
  // "<provider>/<model>". Everything after the first slash is the model id.
  defaultModel: "ollama/qwen3.5:2b",

  providers: {
    ollama: {
      format: "open-responses",
      baseURL: "http://localhost:11434/v1",
      models: ["qwen3.5:2b", { id: "qwen3.5:9b", contextWindow: 65536 }],
    },
    anthropic: {
      format: "anthropic-messages",
      baseURL: "https://api.anthropic.com/v1",
      apiKey: "keychain:anthropic", // or "env:ANTHROPIC_API_KEY"
      models: ["claude-sonnet-5-5"],
    },
  },

  // Tool policies by the name the model sees; "*" globs work.
  tools: { memory: "deny", "github__*": "ask" },

  // The Linux sandbox. All optional; these are the defaults.
  // kernel: "/path/to/vmlinux" uses a kernel you already have instead of downloading one.
  sandbox: { image: "ghcr.io/haruno19/kuri-sandbox:1", cpus: 4, memoryMiB: 2048, idleMinutes: 10 },
}
```

`mcp.json`:

```json5
{
  mcpServers: {
    github: {
      url: "https://api.githubcopilot.com/mcp/",
      headers: { Authorization: "keychain:github-mcp" },
      tools: { "create_*": "ask", "*": "allow" },
    },
    notes: { command: "uvx", args: ["my-notes-mcp"], enabled: false },
  },
}
```

**Models.** Each provider lists its models under `models`, as bare ids or objects with optional `name`, `contextWindow`, `maxOutputTokens`, `reasoningEffort` and `fallbacks`. Two ways to fill that list without typing:

- **Settings › Models** registers models per provider. The id field is a combobox pre-filled with what the provider serves (`GET <baseURL>/models`, available for every OpenAI-style server: Ollama, LM Studio, vLLM, OpenAI, OpenRouter…). You can still type any id. Removing a model, picking the default model and saving the provider's API key (in the Keychain) live there too.
- **`discoverModels: true`** on a provider makes every model it serves pickable without registering it. Handy for a local Ollama.

When the app changes `config.json`, `ConfigEditor` edits it as a generic JSON tree, so keys Kuri doesn't know survive. It checks that the result still loads, then writes it back as tidy JSON5 with a stable key order. Hand-written comments and formatting are not kept; the file's header says so.

**Secrets** are references, never values: `keychain:<name>` reads the generic password stored under that name (Settings › Models saves a provider's API key there and writes the reference; the key is never shown again), `env:<VAR>` reads an environment variable. A literal string also works, but it then sits in a plain file.

UI preferences (theme, window state, hotkey) are not configuration in this sense; they live in `UserDefaults` like any Mac app's.

## Storage

One SQLite file, opened in WAL mode with foreign keys on, migrated with `PRAGMA user_version`. Accessed through the system `sqlite3` library and a thin wrapper — no ORM. The schema is deliberately small:

```sql
conversations        (id, parent_id, title, model, system_prompt, pinned, archived, created_at, updated_at)
conversation_folders (conversation_id, path, read_only)
turns                (id, conversation_id, model, status, stop_reason, error,
                      input_tokens, output_tokens, reasoning_tokens, cached_tokens, started_at, ended_at)
items                (id, conversation_id, turn_id, seq, kind, role, text, payload, created_at)
items_fts            -- FTS5 over items.text, kept in sync by triggers
memories             (id, content, source, status, supersedes_id, origin_conversation_id, created_at, updated_at)
```

- `items.payload` is the item's JSON; `items.text` is its searchable text, extracted on insert.
- `parent_id` is for forks and, later, sub-agent conversations.
- Things that *don't* need tables: pending questions and approvals and the task list (derived from items), MCP tool discovery (in memory), usage reports (aggregated from `turns`).

## App shell

- **Main window**: following [ui.md](ui.md): a collapsible native sidebar (New chat as the filled primary button, Settings outlined below it, then the conversations, renamed in place from the context menu, a double-click or Return), the transcript, and a composer holding the folder button, where commands run (`ShellModePicker`: an icon in the sandbox, a label in the accent on the Mac, also in Chat › Run Commands), the estimated context meter (with Compact), the model picker and send/stop. Each finished answer ends with a dim status line (when it ended, its turn's tokens, split into in and out on hover; Copy, which takes the reply as Markdown; Retry on the latest); a turn that didn't complete ends with a Continue bar; pending questions and approvals sit above the composer and come back after a relaunch (except commands for the Mac, whose card shows the whole command and takes ⌘Return, not Return). The new chat page has a pixel meadow along its bottom edge, a procedural scene drawn as a bitmap in a layer (`App/Views/Meadow.swift`, decision 0023).
- **Inspector** (`App/Views/Inspector.swift`): the right sidebar, ⌥⌘I or the glass toggle in the chat's top-right corner (View › Show Inspector), closed at launch. Both panes' toggles are Kuri's own (`PaneToggle`) and stay outside the panes they open: both are drawn over the chat, at its top corners (macOS's own sidebar toggle, which sits inside the open sidebar, is removed). The sidebar's sits just past the traffic lights while the sidebar is closed, read from the window's zoom button (`TrafficLightsReader`), and at the chat's leading edge while it's open; both line up with the traffic lights' centre. Being drawn by the chat rather than being toolbar items, they stay in place in full screen, where the toolbar only shows with the menu bar; their icons are the system's `sidebar.left` and `sidebar.right` ([decision 0025](decisions/0025-pane-toggles-in-the-chat.md)). *Steps* lists the conversation's tool calls under the message that led to them, commands first in mono with their exit status and duration (click for the output); *Tasks* is the plan, editable; *Context* splits the estimate into system, memory, messages and tool output, with the compaction mark at `compactAt`; *Git* shows each attached repository's branch, ahead/behind, changed files with line counts and last commit, read with the host's git (`RepositoryStatus` in `KuriAgent`, refreshed when folders change, a step finishes or Kuri comes to the front); *Sandbox* shows whether the container is running a command, awake (up, until its idle minutes pass) or asleep (no VM), and a terminal of the commands run for the latest message, the running one live from `.toolOutput` events; it opens only once the current turn has run a command. There's no persistent shell to show: every command is a fresh `/bin/sh -lc` in `/work`; what carries over is the files, and, until the container sleeps, anything written elsewhere in it. While the chat's commands run on the Mac the section is *Your Mac* instead: whether it asks, where commands start, and the same terminal. The sections are boxes in a column, each folding from its header, with Sandbox pinned at the bottom ([decision 0021](decisions/0021-inspector.md)). What the sections show is worked out when the items change, not as they render: `AppModel` keeps the steps (each call's arguments decoded once, as a `ToolSummary`) and the plan, and only a running command's row and the terminal read its live output. Git status stays in the model between openings, the first read after opening lands without animation so it doesn't fight the inspector's slide, and a repository lists its first 12 changes until Show all.
- **Menu bar icon and mini window** (`App/Mini/`): an `NSStatusItem`. Left click shows or hides the mini window, a small chat floating above other windows like picture in picture: a non-activating `NSPanel` (typing doesn't make Kuri the active app) whose content view is an `NSGlassEffectView`. Its title bar has close and maximize (which opens the chat in the main window) and, on the right, the chat's title opening a list of chats. Text is a size down (`chatScale`), panels are glass with no fill (`glassOnly`), Markdown has no LaTeX (`allowsMath`), and the composer is one line, two at most, with only send/stop; the folder, where commands run and the model sit above it. The glass has no corner radius of its own, so the window's mask rounds it at the system's radius. Right-clicking the title bar offers Open Kuri. The mini window has its own `AppModel` on the same engine (`start(sharing:)`), so it can show a different chat ([decision 0020](decisions/0020-mini-window.md)). Right click opens a native menu: Open Kuri, New Chat, Settings, Quit. With `menuBarIcon: false` there's no icon and no mini window, and Kuri keeps its Dock icon so a window is always within reach. The app keeps running with no windows open, and is in the Dock and ⌘-Tab only while the main window or Settings is open (`Dock` in `MiniWindow.swift`).
- **Settings**: *General* picks the theme (system, light, dark), sets Open at login (a macOS login item, through `SMAppService`; a failure shows under the toggle), Show in the menu bar (`menuBarIcon`) and Start in the background (only the menu bar icon at launch, so it needs the icon), toggles generated titles, sets when to compact (`compactAt`) and shows where the config lives; *Models* saves each provider's API key in the Keychain, registers models per provider (with discovery, asked again once a key is saved), edits their context windows and sets the default; *Tools* lists built-in tools and MCP servers with their state and policies; *Sandbox* sets it up and edits its image, CPUs, memory and idle timeout; *Memory* views and edits what Kuri remembers. Providers and MCP servers are still edited in their files.
- **Replies** are Markdown, parsed by Foundation and drawn block by block (`App/Views/Markdown.swift`); fenced code is coloured in Everforest Higure or Yoake by `App/Style/Highlighter.swift`, from the tokens of `Shared/Highlighting.swift` (kuri colours the same tokens), with a copy button ([decision 0017](decisions/0017-markdown-on-foundation.md)). LaTeX is typeset by MathJax in JavaScriptCore into SVG images placed in the text (`App/Style/MathRenderer.swift`, [decision 0019](decisions/0019-latex-with-mathjax.md)). Fenced ```` ```kpi ```` and ```` ```chart ```` blocks of JSON are drawn as key-figure tiles and Swift Charts instead (`App/Views/ReplyBlocks.swift`): a block that doesn't fit the schema stays code, and one still streaming shows a placeholder of its shape until its fence closes ([decision 0026](decisions/0026-reply-blocks.md)). The transcript is a lazy stack: only messages near the visible area are built, which keeps memory flat however long a conversation gets (built eagerly, each Markdown-heavy answer held about 5 MB). Parsed replies, highlighted code and typeset formulas are cached in bounded `NSCache`s.
- **Styling**: `App/Style/Style.swift` holds the palette (read from the environment), timings, faces, controls and pencil icons, so the look lives in one place. `Sketches/` is where directions are tried first (`Autumn.swift` for the window, `Inspector.swift` for the inspector).

## Command line

`kuri` (`CLI/`) is a second client: a command-line tool shipped inside the app at `Kuri.app/Contents/Helpers/kuri`, with an engine of its own on the same home folder, so the two share config, conversations and Keychain items. Only one runs at a time (`kuri.lock`, see Configuration); it can't be the app's `Contents/MacOS` neighbour, since `kuri` and `Kuri` are one name on a case-insensitive volume ([decision 0028](decisions/0028-command-line-client.md)).

- **Commands.** `kuri [prompt]` is a session in the current folder; `-p` runs one turn and exits (0 done, 1 failed, 130 stopped), with piped stdin added to the prompt; `-c` continues the latest conversation attached to this folder and `-r [id]` picks a recent one or opens one by id prefix; `-m`, `--no-folder`, `--read-only` and `--add` choose the model and folders of a new one. `kuri models` lists the models, `kuri sandbox status|setup` the sandbox. In a session: `/chat`, `/model`, `/mode`, `/folders`, `/context`, `/shell`, `/compact`, `/retry`, `/new`, `/clear`, `/exit`; Ctrl-C stops a turn, Ctrl-D quits.
- **One stream of inputs.** `Session` turns engine events, typed keys and lines (read by `InputReader` on a thread of its own, since a read blocks) and signals into one `AsyncStream` and handles them in order on the main actor, so a typed line, a streamed delta and a Ctrl-C never race. SIGINT's default action is ignored and the signal is watched by a dispatch source, which is what lets Ctrl-C stop a turn instead of killing the process.
- **The prompt.** While kuri waits for input (a message, or the answer to a question), the terminal is in raw mode and `LineEditor` draws what's typed instead of the terminal echoing it. That's what lets a command be styled as it's typed (bold from the `/`, chestnut once it names a command) and keeps a row free under the prompt, even at the bottom of the window. It handles the usual keys: arrows and Home/End, Option-arrows for words, Ctrl-A/E/K/U/W, Up/Down through what was sent this session, Ctrl-J or Option-Return for a new line, and bracketed paste, so a pasted newline doesn't send the message half-written. Ctrl-C clears what's typed and, on an empty line, is the session's; Ctrl-D on an empty line quits. Output that arrives while the prompt is up hides it, is written where it was, and the prompt is drawn again below. During a turn the terminal is back in line mode, so a line typed then is echoed and queued as before. `InputReader` switches modes under its lock, with the terminal settings, so no read straddles two. Without a terminal on both stdin and stdout, lines are read as the terminal edits them.
- **`/chat`.** Lists the 15 most recent conversations, the open one marked, with the start of the id that `/chat open`, `/chat delete` and `-r` take. Opening one goes back to a clean screen with its header and last exchange, as a resumed session starts; not during a turn. Deleting asks first, at the answer's `›`: anything but y or yes keeps it, and so does Ctrl-C. Deleting the open conversation leaves a new one with its folders and model, as `/new` does.
- **Suggestions.** While `/chat open` or `/chat delete` is typed, up to four conversations show under the line, matched by the start of their id or by every word of their title, most recent first; while `/model` is typed, the models whose name has every word typed, the default marked; while `/mode` is, the modes. Up and Down move the highlight, Tab or → completes the line, Return runs it with the highlighted one; a completed line offers nothing more until it changes. `LineEditor` knows nothing about conversations or models: the session hands it a function from the line to suggestions. It asks on every key, so the session answers from lists it keeps, refreshed by engine events (`.conversationUpdated`, `.conversationDeleted`, turns, `.configReloaded`); typing `/model` also asks providers again what they serve, in the background and at most every 10 seconds (`Engine.refreshModels()`), so a model pulled since the session started shows once its `.configReloaded` arrives.
- **`/mode`.** Lists where commands can run, or switches: `sandbox`, `host`, `host auto` ([Commands on the Mac](#commands-on-the-mac)). On the Mac the prompt says so (`host ›`). `/new` and deleting the open conversation go back to the sandbox, and `-p` never leaves it.
- **`/shell`.** Runs the rest of the line with `$SHELL -c` in the current folder, on the terminal itself: output isn't captured, interactive commands work, and nothing goes into the conversation. The command is started with `posix_spawn` in kuri's own process group: Foundation's `Process` gives a child a group of its own, which the terminal treats as a background job, stopping it at its first read of a key. Its signals are reset to their defaults (kuri ignores SIGINT to handle it, and an ignored signal survives exec), so Ctrl-C stops the command, and the session drops that Ctrl-C. `InputReader` pauses meanwhile, so it doesn't race the command for keys, and engine events wait, so a running turn's output can't land inside the command's.
- **Output.** The session starts on a clean terminal: like `clear`, kuri erases the screen and the scrollback (`ESC [ 3 J`), so scrolling up doesn't bring back what came before, with the header a line down and two columns in; `/clear` goes back there, keeping the conversation. Command names are bold, in Kuri's chestnut, in `/help` and as they're typed. The answer streams as raw text, except its fenced code blocks (`CodeBlocks`): the fences go, the language (when the model gives one) shows above the code, dim, and each line of code is indented behind a dim bar and coloured by the app's highlighter, with the app's code colours taken between their light and dark tones, comments in grey italics. Only the start of a line is held back, until it can't be a fence any more, and a line of code until it ends, since colouring needs the whole line (a line is coloured with the block so far, so comments and strings may span lines); what's held is written when the answer ends or activity follows. `-p` and pipes get the answer as the model wrote it. A tool call is a line (`$ command`, `• server › tool`), a command shows its first 8 lines of output and counts the rest, and the plan prints as a list. `/context` draws the inspector's Context pane in a few lines: the share used and the tokens, a bar of squares for its parts in their colours with a mark where compaction starts, the parts by name, and when it compacts. `/help`'s summaries are short enough for 80 columns and wrap in their own column in a narrower window. With `-p`, stdout carries only the answer: activity goes to stderr, and only when it's a terminal. Styles reach terminals only, never with `NO_COLOR`. The header's hero is a chestnut burr split open, the nut rising out of it, in the meadow's greens and browns: pixel art in half blocks, two pixels to a cell, 12 columns by 5 rows, with the three lines of text level with its middle (sketched in `Sketches/Hero.swift`). Terminals without 24-bit colour get the nearest of the 256; without styles it's a silhouette in the terminal's own colour. The folder on the header's second line is shortened from the left rather than wrapped back under the hero.
- **What the app keeps to itself.** The CLI never calls `resumePendingTurns()`, so questions left open in the app aren't asked again in a terminal; it has no commands for keys or config (keys are saved in Settings); `-p` opens its engine with `titles: false`. A new conversation is made with its first message and gets the current folder, read-write, unless that's the whole home folder or disk.
- **Approvals.** In a session, the question is a line and the answer is typed under it, at a `›` of its own; the next typed line answers (y or yes allows; a number picks a clarify option). `-p` asks on `/dev/tty`, in a task of its own so Ctrl-C still gets through, and declines when there's no terminal. There's no flag to approve everything.
- **Cold starts.** Each run starts MCP servers anew, so `-p` waits up to 10 seconds for them before its turn; the first `shell` call boots a VM. An engine shared between clients would remove this, and waits until something needs it (decision 0028).
- **Signing and size.** The helper carries the virtualization entitlement too (it starts VMs), is signed on copy into the bundle, and `Release/make-dmg.sh` signs it before the app. It links the engine statically, as the app does: stripped (the script builds with `DEPLOYMENT_POSTPROCESSING`, as an archive would), that's 25 MB beside the app's 27 MB. A shared framework won't load while builds are ad-hoc signed (decision 0028). It reads the Keychain items the app saved; macOS asks once per build while builds are ad-hoc signed.

## Distribution and security

- Distributed outside the Mac App Store: Developer ID signing, Hardened Runtime, notarization.
- **No App Sandbox.** Child processes inherit it, which breaks stdio MCP servers (`npx`, `uvx`) and real shell work. Safety comes from Kuri's own layers instead: the container VM (which only sees the attached folders) and the permission policy. A chat the user switches to the Mac has only the second.
- Entitlements: `com.apple.security.virtualization` (`App/Kuri.entitlements`), for the sandbox's VMs.
- Secrets in the Keychain; logs through `os.Logger`.

## Testing

- `swift test` in `Packages/KuriKit` runs the unit and integration tests, including MCP servers written as Python fixtures (standard library only) and engine tests against a stubbed Open Responses endpoint.
- Live tests run real turns against a model and are skipped unless `KURI_LIVE_MODEL` names one (`KURI_LIVE_MODEL=ollama/qwen3.5:2b swift test --filter LiveTests`). Small models aren't deterministic, so they assert on what the plumbing guarantees and print transcripts.
- Real sandbox VMs need the virtualization entitlement on the running executable, which `swift test` can't have; they're exercised from a signed executable (see [CLAUDE.md](../CLAUDE.md)).
