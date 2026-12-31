import Foundation

enum SearchText {
    /// AppKit may have already replaced CRLF and indentation with spaces.
    /// Collapse these when submitting, without moving the editing caret.
    static func submitted(_ value: String) -> String {
        value.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Only normalize pastes with hard line breaks or tabs. Avoid rewriting
    /// ordinary keystrokes, including partially composed input and spaces.
    static func singleLine(_ value: String) -> String {
        guard value.contains(where: { $0.isNewline || $0 == "\t" }) else { return value }
        return value.split(whereSeparator: { $0.isNewline || $0 == "\t" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
