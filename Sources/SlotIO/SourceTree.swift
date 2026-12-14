import Darwin
import SystemPackage

public struct SourceTree: Sendable, Equatable {
    public let root: FilePath
    public let mainRoot: FilePath
    public let callerCwd: FilePath
}

public enum SourceTreeLocator {
    /// Returns the source tree for `cwd`, or nil when:
    /// - `cwd` is not inside a git repository,
    /// - the repository's HEAD is unborn, or
    /// - the worktree root is not under `<mainRoot>/.claude/worktrees/`.
    public static func locate(cwd: FilePath) async -> SourceTree? {
        let git: Git = Git(cwd)

        let head: String?
        do {
            head = try await git.head()
        } catch {
            return nil
        }
        guard head != nil else { return nil }

        guard let rootRaw: FilePath = try? await git.topLevel() else { return nil }
        guard let commonDirRaw: FilePath = try? await git.commonDir() else { return nil }

        let root: FilePath = realPath(rootRaw)
        let mainRoot: FilePath = realPath(commonDirRaw).removingLastComponent()

        let worktreesPrefix: String = mainRoot.appending(".claude/worktrees").string + "/"
        guard root.string.hasPrefix(worktreesPrefix) else { return nil }

        return SourceTree(root: root, mainRoot: mainRoot, callerCwd: realPath(cwd))
    }
}

extension SourceTreeLocator {
    /// The main checkout root of the repository containing `cwd`, or nil outside a repository.
    public static func mainRoot(cwd: FilePath) async -> FilePath? {
        guard let common: FilePath = try? await Git(cwd).commonDir() else { return nil }
        return realPath(common).removingLastComponent()
    }
}

/// Resolves symlinks in `path` using Darwin's `realpath`. Returns `path` unchanged if it fails.
func realPath(_ path: FilePath) -> FilePath {
    path.withPlatformString { (cStr: UnsafePointer<CChar>) -> FilePath in
        withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(PATH_MAX)) { (buf: UnsafeMutableBufferPointer<CChar>) -> FilePath in
            if Darwin.realpath(cStr, buf.baseAddress) != nil {
                return FilePath(platformString: buf.baseAddress!)
            }
            return path
        }
    }
}

/// `realPath` of the longest existing prefix of `path` with the rest appended, so a path the build has yet to
/// create still resolves through the symlinks above it.
@Sendable func physicalPath(_ path: String) -> String {
    var head: FilePath = FilePath(path)
    var rest: [FilePath.Component] = []
    while access(head.string, F_OK) != 0, let last: FilePath.Component = head.lastComponent {
        rest.insert(last, at: 0)
        head.removeLastComponent()
    }
    return realPath(head).appending(rest).string
}
