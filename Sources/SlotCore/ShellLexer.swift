// Shell lexer for routing hook input: words with single/double quotes and
// backslash escapes, plus the four operators &&, ||, ;, | (a newline counts as ;).
// Returns nil on any unsupported syntax so the caller leaves the command unchanged.
enum ShellToken: Equatable {
    case word(String, range: Range<String.Index>)
    case op(String)
}

enum ShellLexer {
    static func lex(_ command: String) -> [ShellToken]? {
        var tokens: [ShellToken] = []
        var i: String.Index = command.startIndex

        while i < command.endIndex {
            let ch: Character = command[i]

            // An unquoted backslash-newline is a line continuation: it vanishes
            if ch == "\\" && isContinuation(command, at: i) {
                i = command.index(i, offsetBy: 2)
                continue
            }

            // A newline separates commands like ';'
            if ch == "\n" {
                tokens.append(.op(";"))
                i = command.index(after: i)
                continue
            }

            // Skip whitespace
            if ch.isWhitespace {
                i = command.index(after: i)
                continue
            }

            // Unsupported: subshell, brace group, backtick
            if ch == "(" || ch == ")" || ch == "{" || ch == "}" || ch == "`" {
                return nil
            }

            // Operators: check multi-char before single-char
            if ch == "&" {
                let next: String.Index = command.index(after: i)
                guard next < command.endIndex, command[next] == "&" else { return nil }
                tokens.append(.op("&&"))
                i = command.index(after: next)
                continue
            }
            if ch == "|" {
                let next: String.Index = command.index(after: i)
                if next < command.endIndex && command[next] == "|" {
                    tokens.append(.op("||"))
                    i = command.index(after: next)
                } else {
                    tokens.append(.op("|"))
                    i = next
                }
                continue
            }
            if ch == ";" {
                tokens.append(.op(";"))
                i = command.index(after: i)
                continue
            }

            // '#' at start of a word is unsupported comment syntax
            if ch == "#" { return nil }

            // '<<' is heredoc - unsupported
            if ch == "<" {
                let next: String.Index = command.index(after: i)
                if next < command.endIndex && command[next] == "<" { return nil }
                // single '<' falls through to word building
            }

            // '$(' is unsupported; bare '$' is a word character
            if ch == "$" {
                let next: String.Index = command.index(after: i)
                if next < command.endIndex && command[next] == "(" { return nil }
                // bare '$' falls through to word building
            }

            // Build a word token starting at i
            guard let token = buildWord(in: command, from: &i) else { return nil }
            // `[[ ... ]]` may span lines that are not separate commands: unsupported
            if case .word(_, let range) = token, command[range] == "[[" { return nil }
            tokens.append(token)
        }

        return tokens
    }

    private static func isContinuation(_ command: String, at i: String.Index) -> Bool {
        let next: String.Index = command.index(after: i)
        return next < command.endIndex && command[next] == "\n"
    }

    // Builds one word token starting at `start`, advancing `i` past the word.
    // Returns nil on unbalanced quotes or other unsupported syntax inside the word.
    private static func buildWord(in command: String, from i: inout String.Index) -> ShellToken? {
        let wordStart: String.Index = i
        var value: String = ""

        while i < command.endIndex {
            let ch: Character = command[i]

            switch ch {
            case " ", "\t", "\n", "\r":
                // Whitespace terminates the word
                return .word(value, range: wordStart..<i)

            case "(", ")", "{", "}", "`":
                return nil

            case ";", "|":
                // Operator terminates the word
                return .word(value, range: wordStart..<i)

            case "&":
                let next: String.Index = command.index(after: i)
                if next < command.endIndex && command[next] == "&" {
                    // '&&' operator terminates the word
                    return .word(value, range: wordStart..<i)
                }
                // Bare '&' inside a word (e.g. 2>&1) is allowed as a word character
                value.append(ch)
                i = command.index(after: i)

            case "$":
                let next: String.Index = command.index(after: i)
                if next < command.endIndex && command[next] == "(" { return nil }
                value.append(ch)
                i = command.index(after: i)

            case "<":
                let next: String.Index = command.index(after: i)
                if next < command.endIndex && command[next] == "<" { return nil }
                value.append(ch)
                i = command.index(after: i)

            case "\\" where isContinuation(command, at: i):
                i = command.index(i, offsetBy: 2)

            case "\\":
                // Backslash escape outside quotes
                i = command.index(after: i)
                guard i < command.endIndex else { return nil }
                value.append(command[i])
                i = command.index(after: i)

            case "'":
                // Single-quoted string: no escapes, no special characters
                i = command.index(after: i)
                while i < command.endIndex && command[i] != "'" {
                    value.append(command[i])
                    i = command.index(after: i)
                }
                guard i < command.endIndex else { return nil } // unbalanced
                i = command.index(after: i) // consume closing '

            case "\"":
                // Double-quoted string: backslash escapes only; command substitution is unsupported
                i = command.index(after: i)
                while i < command.endIndex && command[i] != "\"" {
                    if command[i] == "`" { return nil }
                    if command[i] == "$" {
                        let next: String.Index = command.index(after: i)
                        if next < command.endIndex && command[next] == "(" { return nil }
                    }
                    if command[i] == "\\" {
                        i = command.index(after: i)
                        guard i < command.endIndex else { return nil }
                        value.append(command[i])
                        i = command.index(after: i)
                    } else {
                        value.append(command[i])
                        i = command.index(after: i)
                    }
                }
                guard i < command.endIndex else { return nil } // unbalanced
                i = command.index(after: i) // consume closing "

            default:
                value.append(ch)
                i = command.index(after: i)
            }
        }

        return .word(value, range: wordStart..<i)
    }
}
