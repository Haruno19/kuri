/// Fenced code blocks in an answer, drawn as the answer streams: the fences
/// go, the language shows above the code, dim, and each line of code is
/// indented behind a bar and coloured by the highlighter the app uses
/// (Shared/Highlighting.swift). Everything else passes through as written.
///
/// Text is held back only where it has to be: the start of a line until
/// it can't be a fence any more (a few characters at most), and a line of
/// code until it ends, since colouring needs the whole line.
struct CodeBlocks {
    /// Before each line of code.
    static let indent = "  "
    static let bar = "▎"

    private let stream: Stream
    /// The open block: its fence, to know the one that closes it, its
    /// language, and its code so far (comments and strings can run across
    /// lines, so a line is coloured with all the lines before it).
    private var block: (fence: String, language: String?, code: [String])?
    /// The current line, while it's held back.
    private var line = ""
    /// Outside a block: whether the current line is still being held, as
    /// the possible start of a fence.
    private var holding = true

    init(stream: Stream) {
        self.stream = stream
    }

    /// What to write now for `text`, the next piece of the answer.
    mutating func feed(_ text: String) -> String {
        var out = ""
        for character in text {
            if block != nil {
                if character == "\n" {
                    out += endCodeLine()
                } else {
                    line.append(character)
                }
            } else if holding {
                line.append(character)
                if character == "\n" {
                    out += endTextLine()
                } else if Self.fence(opening: line) == nil, !Self.mayOpenFence(line) {
                    out += line
                    line = ""
                    holding = false
                }
            } else {
                out.append(character)
                if character == "\n" { holding = true }
            }
        }
        return out
    }

    /// The answer ended: what was held back, and a block left open closed.
    mutating func finish() -> String {
        defer {
            block = nil
            line = ""
            holding = true
        }
        guard let fence = block?.fence else { return line }
        // An answer often ends on its closing fence, with no newline after it.
        return line.isEmpty || Self.closes(line, fence: fence) ? "" : codeLine(line)
    }

    // MARK: Lines

    /// A line held at its start ended: a fence opens a block, anything
    /// else is written as it came.
    private mutating func endTextLine() -> String {
        defer { line = "" }
        guard let fence = Self.fence(opening: line) else { return line }
        let info = line.drop { $0 == " " }.drop { $0 == fence.first }
        let language = info.split(whereSeparator: \.isWhitespace).first.map { $0.lowercased() }
        block = (fence, language, [])
        guard let language else { return "" }
        return Self.indent + stream.style(language, .dim) + "\n"
    }

    /// A line of code ended: the closing fence ends the block, anything
    /// else is drawn.
    private mutating func endCodeLine() -> String {
        defer { line = "" }
        if let fence = block?.fence, Self.closes(line, fence: fence) {
            block = nil
            holding = true
            return ""
        }
        return codeLine(line) + "\n"
    }

    private mutating func codeLine(_ text: String) -> String {
        guard var open = block else { return text }
        open.code.append(text)
        block = open
        let styled = Self.lastLine(of: Highlighter.tokens(open.code.joined(separator: "\n"), language: open.language))
            .map { stream.style($0.0, $0.1.styles) }
            .joined()
        // Unstyled, the language is the only sign of the block: keep the
        // code apart from the text with the bar alone.
        return Self.indent + stream.style(Self.bar, .dim) + " " + styled
    }

    /// The tokens of the code's last line.
    private static func lastLine(of tokens: [(String, CodeToken)]) -> [(String, CodeToken)] {
        var last: [(String, CodeToken)] = []
        for (text, token) in tokens {
            let pieces = text.split(separator: "\n", omittingEmptySubsequences: false)
            if pieces.count > 1 { last = [] }
            if let piece = pieces.last, !piece.isEmpty { last.append((String(piece), token)) }
        }
        return last
    }

    // MARK: Fences

    /// Up to three spaces, then three or more backticks or tildes: the
    /// fence a line opens, if it opens one.
    static func fence(opening line: String) -> String? {
        let text = line.hasSuffix("\n") ? line.dropLast() : Substring(line)
        let spaces = text.prefix { $0 == " " }.count
        guard spaces <= 3, let mark = text.dropFirst(spaces).first, mark == "`" || mark == "~" else { return nil }
        let fence = text.dropFirst(spaces).prefix { $0 == mark }
        // A backtick fence's info string can't hold a backtick: that's
        // inline code instead.
        guard fence.count >= 3, mark == "~" || !text.dropFirst(spaces + fence.count).contains("`") else { return nil }
        return String(fence)
    }

    /// Whether more of the line could still make it a fence: a few spaces,
    /// then fewer than three backticks or tildes, all of one kind.
    private static func mayOpenFence(_ line: String) -> Bool {
        let spaces = line.prefix { $0 == " " }.count
        let rest = line.dropFirst(spaces)
        guard spaces <= 3, rest.count < 3 else { return false }
        return rest.allSatisfy { $0 == "`" } || rest.allSatisfy { $0 == "~" }
    }

    /// The fence that closes `fence`: at least as long, of the same mark,
    /// with nothing after it but spaces.
    private static func closes(_ line: String, fence: String) -> Bool {
        let text = line.drop { $0 == " " }
        guard line.count - text.count <= 3, let mark = fence.first else { return false }
        let run = text.prefix { $0 == mark }
        return run.count >= fence.count && text.dropFirst(run.count).allSatisfy { $0 == " " }
    }
}

extension CodeToken {
    /// The app's code theme, in colours between its light and dark ones,
    /// since a terminal's background may be either; plain code is in the
    /// terminal's own colour.
    var styles: [Style] {
        switch self {
        case .plain: []
        case .keyword, .deleted: [.colour(0xEF, 0x69, 0x69, else: 203)]
        case .declaration, .operator, .tag, .key: [.colour(0xED, 0x8A, 0x4D, else: 209)]
        case .type: [.colour(0x5C, 0xA7, 0xBC, else: 73)]
        case .function, .inserted: [.colour(0x9A, 0xB0, 0x40, else: 107)]
        case .string: [.colour(0xDD, 0xAE, 0x3F, else: 179)]
        case .number, .variable, .section: [.colour(0xDA, 0x81, 0xB8, else: 175)]
        case .comment: [.grey, .italic]
        case .module, .attribute: [.colour(0x5C, 0xB3, 0x87, else: 72)]
        }
    }
}
