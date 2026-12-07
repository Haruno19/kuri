import Darwin
import Foundation
import Synchronization

/// stdout or stderr. Styles reach only a terminal, and never with
/// `NO_COLOR` set (no-color.org), so piped output stays plain text.
final class Stream {
    static let out = Stream(fd: STDOUT_FILENO)
    static let err = Stream(fd: STDERR_FILENO)

    let fd: Int32
    let isTerminal: Bool
    let styled: Bool
    /// How many newlines the output ends with, so blocks can be kept one
    /// blank line apart without counting what came before. Nothing written
    /// yet counts as a blank line: no block starts with an empty one.
    private(set) var trailingNewlines = 2

    private init(fd: Int32) {
        self.fd = fd
        isTerminal = isatty(fd) == 1
        styled = isTerminal && (ProcessInfo.processInfo.environment["NO_COLOR"] ?? "").isEmpty
    }

    func write(_ text: String) {
        guard !text.isEmpty else { return }
        var text = text
        text.withUTF8 { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if written <= 0 { break }
                offset += written
            }
        }
        let newlines = text.reversed().prefix(while: \.isNewline).count
        trailingNewlines = newlines == text.count ? trailingNewlines + newlines : newlines
    }

    /// Ends the current line, if one is open.
    func endLine() {
        if trailingNewlines == 0 { write("\n") }
    }

    /// Leaves exactly one empty line before what comes next.
    func blankLine() {
        if trailingNewlines < 2 { write(String(repeating: "\n", count: 2 - trailingNewlines)) }
    }

    /// The terminal echoed the Return that ended a typed line, so the
    /// cursor is at the start of a line we didn't write.
    func inputEnded() {
        trailingNewlines = 1
    }

    /// The terminal echoed a control key (`^C`) after the cursor.
    func controlEchoed() {
        trailingNewlines = 0
    }

    /// Writes cursor movements and other control sequences, which leave
    /// the count of trailing newlines as it was.
    func writeControl(_ text: String) {
        let kept = trailingNewlines
        write(text)
        trailingNewlines = kept
    }

    /// Something drawn and then erased (the prompt, hidden to write output
    /// above it) left the output ending as it did before.
    func restoreTrailingNewlines(_ count: Int) {
        trailingNewlines = count
    }

    /// The terminal's size; 80 by 24 when it can't tell.
    var size: (columns: Int, rows: Int) {
        var size = winsize()
        guard isTerminal, withUnsafeMutablePointer(to: &size, { ioctl(fd, TIOCGWINSZ, $0) }) == 0,
              size.ws_col > 0, size.ws_row > 0
        else { return (80, 24) }
        return (Int(size.ws_col), Int(size.ws_row))
    }

    var columns: Int { size.columns }

    func line(_ text: String = "") {
        endLine()
        write(text + "\n")
    }

    func style(_ text: String, _ styles: Style...) -> String {
        style(text, styles)
    }

    func style(_ text: String, _ styles: [Style]) -> String {
        guard styled, !styles.isEmpty, !text.isEmpty else { return text }
        return "\u{1B}[\(styles.map(\.code).joined(separator: ";"))m\(text)\u{1B}[0m"
    }

    /// Clears the screen and the scrollback, as `clear` does: the session
    /// starts on a blank terminal, and `/clear` goes back to one. `ESC [ 3 J`
    /// empties the scrollback; after `ESC [ 2 J`, since some terminals keep
    /// what that erases there.
    func clearScreen() {
        guard isTerminal else { return }
        write("\u{1B}[H\u{1B}[2J\u{1B}[3J")
        trailingNewlines = 2
    }

    /// Something else wrote to the terminal (a `/shell` command): assume it
    /// ended its line, as commands do.
    func othersWrote() {
        trailingNewlines = 1
    }
}

enum Style {
    case bold, dim, italic, red, green, yellow
    /// Grey that reads on dark and light backgrounds alike.
    case grey
    /// Kuri's chestnut, for commands.
    case accent
    /// Its lighter tone, as the inspector's context bar uses for messages.
    case accentLight
    /// A colour of 24 bits, or the nearest of the 256 where they aren't.
    case colour(Int, Int, Int, else: Int)

    var code: String {
        switch self {
        case .bold: "1"
        case .dim: "2"
        case .italic: "3"
        case .red: "31"
        case .green: "32"
        case .yellow: "33"
        case .grey: "38;5;245"
        case .accent: Self.accentCode
        case .accentLight: Self.accentLightCode
        case .colour(let red, let green, let blue, let fallback): Self.color(red: red, green: green, blue: blue, else: fallback)
        }
    }

    /// Between the app's light and dark accents (#A4693D, #C08452), since a
    /// terminal's background may be either; terminals without 24-bit colour
    /// get the nearest of the 256 (#AF875F).
    static let accentCode = color(red: 0xB2, green: 0x77, blue: 0x48, else: 137)
    /// Between #C18A5B and #D6A06F, the same way; else #D7875F.
    static let accentLightCode = color(red: 0xCB, green: 0x95, blue: 0x65, else: 173)

    static let truecolor: Bool = {
        let colorterm = ProcessInfo.processInfo.environment["COLORTERM"] ?? ""
        return colorterm == "truecolor" || colorterm == "24bit"
    }()

    private static func color(red: Int, green: Int, blue: Int, else fallback: Int) -> String {
        truecolor ? "38;2;\(red);\(green);\(blue)" : "38;5;\(fallback)"
    }
}

/// The session's opening lines: the hero on the left, three lines of text
/// level with its middle.
enum Header {
    /// A chestnut burr split open, the nut rising out of it, in the meadow's
    /// colours (sketched in Sketches/Hero.swift). One letter a pixel, `.`
    /// for none; drawn in half blocks, two pixels to a cell, one above the
    /// other, so they come out about square. The app's logo turns into
    /// the same pixels (`Burr` in App/Views/Logo.swift); keep the two in step.
    static let hero = [
        ".....hN.....",
        "...ghNNng...",
        "..GNNNNNng..",
        ".GGnNNNNngg.",
        "..GGccccgg..",
        ".GGGGGggggg.",
        "..GGGggggg..",
        ".G.GGgggg.g.",
        "....G..g....",
        "............",
    ]

    /// Each pixel's colour, and the nearest of the 256 for terminals
    /// without 24-bit colour.
    static let colours: [Character: (red: Int, green: Int, blue: Int, fallback: Int)] = [
        "G": (0xA4, 0xAE, 0x58, 143),  // burr, light
        "g": (0x7E, 0x8A, 0x3C, 101),  // burr, dark
        "N": (0xB0, 0x70, 0x3F, 131),  // nut
        "n": (0x8A, 0x4F, 0x2A, 94),   // nut, in shadow
        "h": (0xD9, 0xA0, 0x6F, 179),  // nut, lit
        "c": (0xE6, 0xD3, 0xA3, 187),  // the nut's pale base
    ]

    /// Space around the header: lines above it, columns before it.
    static let topMargin = 1
    static let leftMargin = 2
    static let gap = "   "
    /// Where the text starts: past the margin, the hero and the gap.
    static var indent: Int { leftMargin + (hero.map(\.count).max() ?? 0) + gap.count }

    /// The hero as rows of text. In colour where styles reach; otherwise
    /// its silhouette, in the terminal's own colour.
    static func drawing(on stream: Stream) -> [String] {
        let width = hero.map(\.count).max() ?? 0
        let pixels = hero.map { Array($0.padding(toLength: width, withPad: ".", startingAt: 0)) }
        return stride(from: 0, to: pixels.count, by: 2).map { row in
            let top = pixels[row]
            let bottom = row + 1 < pixels.count ? pixels[row + 1] : Array(repeating: ".", count: width)
            return (0..<width).map { x in
                cell(top: colours[top[x]], bottom: colours[bottom[x]], styled: stream.styled)
            }.joined()
        }
    }

    private static func cell(top: (red: Int, green: Int, blue: Int, fallback: Int)?,
                             bottom: (red: Int, green: Int, blue: Int, fallback: Int)?, styled: Bool) -> String {
        guard styled else {
            switch (top, bottom) {
            case (nil, nil): return " "
            case (.some, nil): return "▀"
            case (nil, .some): return "▄"
            case (.some, .some): return "█"
            }
        }
        func code(_ colour: (red: Int, green: Int, blue: Int, fallback: Int), _ layer: Int) -> String {
            Style.truecolor ? "\(layer);2;\(colour.red);\(colour.green);\(colour.blue)" : "\(layer);5;\(colour.fallback)"
        }
        switch (top, bottom) {
        case (nil, nil): return " "
        case (let top?, nil): return "\u{1B}[\(code(top, 38))m▀\u{1B}[0m"
        case (nil, let bottom?): return "\u{1B}[\(code(bottom, 38))m▄\u{1B}[0m"
        case (let top?, let bottom?): return "\u{1B}[\(code(top, 38));\(code(bottom, 48))m▀\u{1B}[0m"
        }
    }

    /// The header as text to write, margins included.
    static func text(_ lines: [String], on stream: Stream) -> String {
        let drawing = drawing(on: stream)
        let width = hero.map(\.count).max() ?? 0
        let rows = max(drawing.count, lines.count)
        let textTop = (rows - lines.count) / 2
        let margin = String(repeating: " ", count: leftMargin)
        let body = (0..<rows).map { row in
            let art = row < drawing.count ? drawing[row] : String(repeating: " ", count: width)
            let line = row - textTop
            let words = lines.indices.contains(line) ? lines[line] : ""
            return (margin + art + (words.isEmpty ? "" : gap + words))
        }
        return String(repeating: "\n", count: topMargin) + body.joined(separator: "\n") + "\n"
    }
}

/// What's typed, read on a thread of their own: a read blocks until a key
/// or line arrives, and the main actor has events to handle meanwhile.
/// Lines, as the terminal edits and echoes them, while kuri isn't waiting
/// for input; keys, for the line editor, while it is (the terminal in raw
/// mode); or nothing, while a `/shell` command has the terminal's input to
/// itself instead of racing this thread for every key.
nonisolated final class InputReader: Sendable {
    enum Mode: Sendable {
        case lines, keys, paused
    }

    enum Typed: Sendable {
        case line(String)
        case keys([UInt8])
    }

    /// How often a paused or idle reader looks again.
    static let pollInterval: Int32 = 50

    let typed: AsyncStream<Typed>
    /// The mode, and a count of switches, so a read never mixes two modes.
    private let state = Mutex((mode: Mode.lines, switches: 0))

    init() {
        let (typed, continuation) = AsyncStream.makeStream(of: Typed.self)
        self.typed = typed
        Thread { [self] in read(into: continuation) }.start()
    }

    /// Switches mode, running `apply` (the terminal's settings) while no
    /// read is under way: what's read next is read in the new mode.
    func switchTo(_ mode: Mode, _ apply: () -> Void = {}) {
        state.withLock { state in
            guard state.mode != mode else { return }
            state.mode = mode
            state.switches += 1
            apply()
        }
    }

    private func read(into continuation: AsyncStream<Typed>.Continuation) {
        var pending: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let (mode, switches) = state.withLock { $0 }
            if mode == .paused {
                usleep(useconds_t(Self.pollInterval) * 1000)
                continue
            }
            var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, Self.pollInterval)
            if ready < 0, errno != EINTR { break }
            guard ready > 0 else { continue }
            // Read under the lock, and only if the mode hasn't changed since
            // the poll: a line read now can't block on a terminal that was
            // meanwhile put back into line mode.
            let count = state.withLock { state in
                state.switches == switches
                    ? buffer.withUnsafeMutableBytes { Darwin.read(STDIN_FILENO, $0.baseAddress, $0.count) }
                    : nil
            }
            guard let count else { continue }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            pending += buffer[..<count]
            if mode == .keys {
                continuation.yield(.keys(pending))
                pending = []
                continue
            }
            while let end = pending.firstIndex(of: UInt8(ascii: "\n")) {
                continuation.yield(.line(String(decoding: pending[..<end], as: UTF8.self)))
                pending.removeSubrange(...end)
            }
        }
        if !pending.isEmpty { continuation.yield(.line(String(decoding: pending, as: UTF8.self))) }
        continuation.finish()
    }
}

/// The terminal's input settings: as found, or raw for the line editor.
nonisolated enum TerminalInput {
    /// As kuri found them; read before anything changes them.
    static let original: termios? = {
        var settings = termios()
        return tcgetattr(STDIN_FILENO, &settings) == 0 ? settings : nil
    }()

    /// Every key as it's typed, unechoed: Ctrl-C and Ctrl-D become keys
    /// like the others, and Return stays a carriage return, apart from
    /// Ctrl-J's newline.
    static func keys() {
        guard var settings = original else { return }
        settings.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG | IEXTEN)
        settings.c_iflag &= ~tcflag_t(ICRNL | IXON)
        withUnsafeMutablePointer(to: &settings.c_cc) {
            $0.withMemoryRebound(to: cc_t.self, capacity: Int(NCCS)) { characters in
                characters[Int(VMIN)] = 1
                characters[Int(VTIME)] = 0
            }
        }
        tcsetattr(STDIN_FILENO, TCSANOW, &settings)
    }

    static func lines() {
        guard var settings = original else { return }
        tcsetattr(STDIN_FILENO, TCSANOW, &settings)
    }

}

/// A command run on the terminal itself, as a shell runs a foreground job.
/// Foundation's `Process` won't do: it puts the child in a process group of
/// its own, which the terminal treats as a background job, so the
/// command's first read of a key stops it (SIGTTIN) and Ctrl-C never
/// reaches it.
nonisolated enum ForegroundCommand {
    enum Ending: Equatable {
        case exited(Int32)
        case signalled(Int32)
    }

    /// Runs `arguments` (the first is the program) in `directory`, sharing
    /// this process's group, terminal and environment. `nil` if it couldn't
    /// start.
    static func run(_ arguments: [String], in directory: String) async -> Ending? {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // kuri ignores SIGINT, SIGTERM and SIGHUP to handle them itself, and
        // an ignored signal stays ignored across exec: give them back their
        // defaults, and an empty mask, so Ctrl-C stops the command.
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for number in [SIGINT, SIGTERM, SIGHUP, SIGQUIT] { sigaddset(&defaults, number) }
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attributes, &mask)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addchdir(&actions, directory)

        let argv = arguments.map { strdup($0) } + [nil]
        defer { for argument in argv { free(argument) } }
        var pid: pid_t = 0
        guard posix_spawn(&pid, arguments[0], &actions, &attributes, argv, environ) == 0 else {
            return nil
        }
        let child = pid
        return await withCheckedContinuation { continuation in
            Thread {
                var status: Int32 = 0
                while waitpid(child, &status, 0) < 0, errno == EINTR {}
                // The wait status: the low 7 bits are the signal that ended it, if any.
                let signal = status & 0x7F
                continuation.resume(returning: signal == 0 ? .exited((status >> 8) & 0xFF) : .signalled(signal))
            }.start()
        }
    }
}

/// The controlling terminal, for questions when stdin and stdout are
/// taken: `kuri -p` asks its approvals here (decision 0028).
enum TTY {
    nonisolated static var isAvailable: Bool {
        let fd = open("/dev/tty", O_RDWR)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }

    /// Writes `prompt` to the terminal and waits for a line; `nil` without
    /// a terminal, or at end of file.
    nonisolated static func ask(_ prompt: String) async -> String? {
        await withCheckedContinuation { continuation in
            let thread = Thread {
                guard let file = fopen("/dev/tty", "r+") else {
                    continuation.resume(returning: nil)
                    return
                }
                defer { fclose(file) }
                fputs(prompt, file)
                fflush(file)
                var buffer: UnsafeMutablePointer<CChar>?
                var capacity = 0
                defer { free(buffer) }
                guard getline(&buffer, &capacity, file) > 0, let buffer else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: String(cString: buffer).trimmingCharacters(in: .newlines))
            }
            thread.start()
        }
    }
}

/// Signals as main-actor callbacks. Ignoring a signal's default action and
/// watching it with a dispatch source is what lets Ctrl-C stop a turn
/// instead of killing the process mid-write.
final class Signals {
    private var sources: [DispatchSourceSignal] = []

    func on(_ number: Int32, _ handler: @escaping @MainActor @Sendable () -> Void) {
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
        source.setEventHandler { MainActor.assumeIsolated { handler() } }
        source.resume()
        sources.append(source)
    }
}
