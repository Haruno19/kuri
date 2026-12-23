extension String {
    /// With control and formatting characters written out, for a command
    /// the user is asked to approve: a terminal escape code, or a character
    /// that reverses the text after it, could make it read as another one.
    public var showingInvisibles: String {
        unicodeScalars.reduce(into: "") { text, scalar in
            let hidden = switch scalar.properties.generalCategory {
            case .control: scalar != "\n" && scalar != "\t"
            case .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned: true
            default: false
            }
            if hidden {
                text += "\\u{" + String(scalar.value, radix: 16) + "}"
            } else {
                text.unicodeScalars.append(scalar)
            }
        }
    }
}
