public struct PathMapper: Sendable {
    let sourceRoot: String
    let slotRoot: String
    let callerCwd: String
    let physical: @Sendable (String) -> String

    static let outputFlags: Set<String> = [
        "-resultBundlePath", "-archivePath", "-exportPath", "-testProductsPath"
    ]

    /// `physical` resolves symlinks in an absolute path; `sourceRoot` and `callerCwd` are already physical, so an
    /// argument written through a symlinked directory (`/tmp`, a linked `~/code`) only matches once resolved.
    public init(
        sourceRoot: String, slotRoot: String, callerCwd: String,
        physical: @escaping @Sendable (String) -> String = { $0 }
    ) {
        self.sourceRoot = sourceRoot
        self.slotRoot = slotRoot
        self.callerCwd = callerCwd
        self.physical = physical
    }

    public func mapCwd(_ cwd: String) -> String {
        mapPath(cwd) ?? cwd
    }

    public func mapArguments(_ arguments: [String]) -> [String] {
        var result: [String] = []
        result.reserveCapacity(arguments.count)
        var skipNext = false

        for arg in arguments {
            if skipNext {
                // This is the value for an output flag — resolve relative to callerCwd but do NOT map to slot
                skipNext = false
                result.append(resolveRelative(arg, against: callerCwd))
                continue
            }

            // Check for -flag=value form with output flag
            if let (flag, value) = splitFlagEquals(arg),
               PathMapper.outputFlags.contains(flag) {
                result.append(flag + "=" + resolveRelative(value, against: callerCwd))
                continue
            }

            // Check for standalone output flag
            if PathMapper.outputFlags.contains(arg) {
                result.append(arg)
                skipNext = true
                continue
            }

            // -flag=value with a value under the source root; anything else passes through
            if let (flag, value) = splitFlagEquals(arg) {
                result.append(mapPath(value).map { (mapped: String) -> String in flag + "=" + mapped } ?? arg)
                continue
            }

            // Bare path or other argument
            if let mapped = mapPath(arg) {
                result.append(mapped)
            } else {
                result.append(arg)
            }
        }
        return result
    }

    // Maps a path that equals sourceRoot or starts with sourceRoot + "/". A relative path with `..` may climb out
    // of the source root, and through symlinks, so it is resolved from the caller's cwd: one that lands outside
    // becomes that absolute path, one inside its slot path.
    func mapPath(_ path: String) -> String? {
        let climbs: Bool = path.split(separator: "/").contains("..")
        if climbs && !path.hasPrefix("/") {
            let resolved: String = physical(callerCwd + "/" + path)
            return mapUnderSource(resolved) ?? resolved
        }
        guard path.hasPrefix("/") else { return mapUnderSource(path) }
        // `<source>/../b` starts with the source root but leaves it; only the resolved path says where it lands.
        // One that stays outside passes through as written, and the kernel resolves it the same way.
        if climbs {
            return mapUnderSource(physical(path))
        }
        if let mapped = mapUnderSource(path) {
            return mapped
        }
        let resolved: String = physical(path)
        return resolved == path ? nil : mapUnderSource(resolved)
    }

    private func mapUnderSource(_ path: String) -> String? {
        if path == sourceRoot {
            return slotRoot
        }
        let prefix = sourceRoot + "/"
        if path.hasPrefix(prefix) {
            return slotRoot + "/" + String(path.dropFirst(prefix.count))
        }
        return nil
    }

    // Resolves a relative path against a base, with lexical normalisation.
    // Absolute paths are returned as-is.
    func resolveRelative(_ path: String, against base: String) -> String {
        guard !path.hasPrefix("/") else { return path }
        return lexicalNormalize(base + "/" + path)
    }

    // Lexically collapses . and .. without touching the filesystem
    func lexicalNormalize(_ path: String) -> String {
        var components: [String] = []
        for segment in path.split(separator: "/", omittingEmptySubsequences: false) {
            let s = String(segment)
            if s == "." || s == "" {
                continue
            } else if s == ".." {
                if !components.isEmpty {
                    components.removeLast()
                }
            } else {
                components.append(s)
            }
        }
        return "/" + components.joined(separator: "/")
    }

    private func splitFlagEquals(_ arg: String) -> (String, String)? {
        guard let eq = arg.firstIndex(of: "="), arg.hasPrefix("-") else { return nil }
        let flag = String(arg[arg.startIndex..<eq])
        let value = String(arg[arg.index(after: eq)...])
        return (flag, value)
    }
}
