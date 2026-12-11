/// Routes build commands by inserting "<roost> run -- " before the program in
/// each simple command that matches a routed entry. `roost` is the absolute path
/// of the roost executable: leading assignments such as PATH=... apply to the
/// lookup of the inserted word, so a bare name might not resolve.
///
/// Returns nil when no insertion is needed (command already routed, no match,
/// or unsupported shell syntax).
public enum CommandRouter {
    public static func route(_ command: String, routed: [String], roost: String) -> String? {
        guard let tokens = ShellLexer.lex(command) else { return nil }

        // Split tokens into simple commands at every operator
        var groups: [[ShellToken]] = [[]]
        for token in tokens {
            if case .op = token {
                groups.append([])
            } else {
                groups[groups.count - 1].append(token)
            }
        }

        // Collect insertion points (applied right-to-left to preserve earlier indices)
        var insertionPoints: [String.Index] = []
        for group in groups {
            if let pt = insertionPoint(for: group, routed: routed) {
                insertionPoints.append(pt)
            }
        }

        guard !insertionPoints.isEmpty else { return nil }

        let prefix: String = shellQuoted(roost) + " run -- "
        var result: String = command
        for pt in insertionPoints.sorted(by: >) {
            result.insert(contentsOf: prefix, at: pt)
        }
        return result
    }

    // Returns the index at which to insert "roost run -- " for the given
    // simple-command token group, or nil if no insertion should be made.
    private static func insertionPoint(for group: [ShellToken], routed: [String]) -> String.Index? {
        guard !group.isEmpty else { return nil }

        var idx: Int = 0

        func wordValue(at i: Int) -> String? {
            guard i < group.count, case .word(let w, _) = group[i] else { return nil }
            return w
        }
        func wordRange(at i: Int) -> Range<String.Index>? {
            guard i < group.count, case .word(_, let r) = group[i] else { return nil }
            return r
        }

        // Skip leading NAME=value shell assignments
        while let w = wordValue(at: idx), isAssignment(w) { idx += 1 }

        guard let firstWord = wordValue(at: idx),
              let firstRange = wordRange(at: idx) else { return nil }

        let insertPt: String.Index = firstRange.lowerBound

        // A command already routed through "roost" is never rewritten
        if basename(firstWord) == "roost" { return nil }

        if firstWord == "env" {
            // Skip "env" itself, then its NAME=value arguments
            idx += 1
            while let w = wordValue(at: idx) {
                if isAssignment(w) {
                    idx += 1
                } else if w.hasPrefix("-") {
                    // env options (e.g. -i) make routing unsupported
                    return nil
                } else {
                    break
                }
            }
            guard let w = wordValue(at: idx) else { return nil }
            let second: String? = wordValue(at: idx + 1)
            return matchesRouted(first: w, second: second, routed: routed) ? insertPt : nil
        }

        if firstWord == "xcrun" {
            idx += 1
            guard let w = wordValue(at: idx) else { return nil }
            let second: String? = wordValue(at: idx + 1)
            return matchesRouted(first: w, second: second, routed: routed) ? insertPt : nil
        }

        let second: String? = wordValue(at: idx + 1)
        return matchesRouted(first: firstWord, second: second, routed: routed) ? insertPt : nil
    }

    // Returns true if the first word (after basename stripping) together with
    // an optional second word matches any entry in `routed`.
    private static func matchesRouted(first: String, second: String?, routed: [String]) -> Bool {
        let base: String = basename(first)
        for r in routed {
            if r == base { return true }
            if let second = second, r == base + " " + second { return true }
        }
        return false
    }

    /// `s` as one shell word: bare when it has only safe characters, else single-quoted.
    private static func shellQuoted(_ s: String) -> String {
        let safe: Bool = !s.isEmpty && s.unicodeScalars.allSatisfy { (c: Unicode.Scalar) -> Bool in
            switch c {
            case "a"..."z", "A"..."Z", "0"..."9", "/", ".", "_", "-", "+": return true
            default: return false
            }
        }
        if safe { return s }
        return "'" + s.split(separator: "'", omittingEmptySubsequences: false).joined(separator: "'\\''") + "'"
    }

    private static func basename(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: slash)...])
    }

    // A word is a NAME=value assignment when it starts with a valid identifier
    // followed by '=' (e.g. FOO=1, _VAR=x).
    private static func isAssignment(_ s: String) -> Bool {
        guard let eq = s.firstIndex(of: "="), eq != s.startIndex else { return false }
        let name: Substring = s[s.startIndex..<eq]
        guard let first = name.first, first.isLetter || first == "_" else { return false }
        return name.dropFirst().allSatisfy { (c: Character) -> Bool in c.isLetter || c.isNumber || c == "_" }
    }
}
