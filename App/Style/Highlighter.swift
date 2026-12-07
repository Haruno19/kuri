import SwiftUI

/// Code coloured for SwiftUI with the app's code theme; the tokenizer is
/// shared with kuri (Shared/Highlighting.swift).
extension Highlighter {
    private static let cache: NSCache<NSString, Highlighted> = {
        let cache = NSCache<NSString, Highlighted>()
        cache.countLimit = 120
        return cache
    }()

    private final class Highlighted {
        let string: AttributedString
        init(_ string: AttributedString) { self.string = string }
    }

    static func highlighted(_ code: String, language: String?, theme: CodeTheme) -> AttributedString {
        let key = "\(theme.dark ? 1 : 0)\(language ?? "")\u{0}\(code)" as NSString
        if let hit = cache.object(forKey: key) { return hit.string }
        var out = AttributedString()
        for (text, token) in tokens(code, language: language) {
            var piece = AttributedString(text)
            piece.foregroundColor = theme.color(token)
            if token == .comment { piece.inlinePresentationIntent = .emphasized }
            out.append(piece)
        }
        cache.setObject(Highlighted(out), forKey: key)
        return out
    }
}
