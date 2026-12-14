import SystemPackage
import Subprocess

struct GitError: Error, Equatable {
    let arguments: [String]
    let status: Int32
    let stderr: String
}

struct Git: Sendable {
    let directory: FilePath
    private let environment: Subprocess.Environment

    /// Repository-local variables (`git rev-parse --local-env-vars`) are unset: a hook or `rebase -x` exports
    /// GIT_DIR and GIT_INDEX_FILE, which would point roost's `-C` git at the caller's repository and index.
    /// The build itself still inherits them.
    init(_ directory: FilePath, environment: Subprocess.Environment = .inherit) {
        self.directory = directory
        self.environment = environment.updating(Git.localVariables)
    }

    private static let localVariables: [Subprocess.Environment.Key: String?] = [
        "GIT_ALTERNATE_OBJECT_DIRECTORIES": nil, "GIT_CONFIG": nil, "GIT_CONFIG_PARAMETERS": nil,
        "GIT_CONFIG_COUNT": nil, "GIT_OBJECT_DIRECTORY": nil, "GIT_DIR": nil, "GIT_WORK_TREE": nil,
        "GIT_IMPLICIT_WORK_TREE": nil, "GIT_GRAFT_FILE": nil, "GIT_INDEX_FILE": nil, "GIT_NO_REPLACE_OBJECTS": nil,
        "GIT_REPLACE_REF_BASE": nil, "GIT_PREFIX": nil, "GIT_SHALLOW_FILE": nil, "GIT_COMMON_DIR": nil,
    ]

    // MARK: - Run helpers

    @discardableResult
    func run(_ args: [String]) async throws -> String {
        // pont: git -C avoids SystemPackage.FilePath ↔ System.FilePath mismatch in workingDirectory:
        let withDir: [String] = ["-C", directory.string] + args
        let result: ExecutionResult<Void, StringOutput<UTF8>, StringOutput<UTF8>> = try await Subprocess.run(
            .name("git"),
            arguments: Arguments(withDir),
            environment: environment,
            output: .string(limit: 256 << 20),
            error: .string(limit: 1 << 20)
        )
        guard result.terminationStatus.isSuccess else {
            throw GitError(
                arguments: args,
                status: exitCode(result.terminationStatus),
                stderr: result.standardError
            )
        }
        return result.standardOutput
    }

    private func runBytes(_ args: [String]) async throws -> [UInt8] {
        let withDir: [String] = ["-C", directory.string] + args
        let result: ExecutionResult<Void, BytesOutput, StringOutput<UTF8>> = try await Subprocess.run(
            .name("git"),
            arguments: Arguments(withDir),
            environment: environment,
            output: .bytes(limit: 256 << 20),
            error: .string(limit: 1 << 20)
        )
        guard result.terminationStatus.isSuccess else {
            throw GitError(
                arguments: args,
                status: exitCode(result.terminationStatus),
                stderr: result.standardError
            )
        }
        return result.standardOutput
    }

    // MARK: - Interface

    func topLevel() async throws -> FilePath {
        FilePath(try await run(["rev-parse", "--show-toplevel"]).withoutTrailingNewlines)
    }

    func commonDir() async throws -> FilePath {
        FilePath(try await run(["rev-parse", "--path-format=absolute", "--git-common-dir"]).withoutTrailingNewlines)
    }

    func gitDir() async throws -> FilePath {
        FilePath(try await run(["rev-parse", "--absolute-git-dir"]).withoutTrailingNewlines)
    }

    func headIsDetached() async throws -> Bool {
        try await run(["rev-parse", "--symbolic-full-name", "HEAD"]).withoutTrailingNewlines == "HEAD"
    }

    /// Returns the commit SHA of HEAD, or nil when HEAD is unborn or names no commit (the null id that an
    /// interrupted `worktree add` leaves).
    func head() async throws -> String? {
        do {
            return try await run(["rev-parse", "--verify", "--quiet", "HEAD^{commit}"]).withoutTrailingNewlines
        } catch is GitError {
            return nil
        }
    }

    /// Files visible to the working tree: staged + untracked non-ignored.
    func inputs() async throws -> [String] {
        splitNul(try await runBytes(["ls-files", "-z", "--cached", "--others", "--exclude-standard"]))
    }

    /// All file paths recorded in the given commit.
    func trackedAt(_ commit: String) async throws -> [String] {
        splitNul(try await runBytes(["ls-tree", "-r", "-z", "--name-only", commit]))
    }

    func resetMixed(to commit: String) async throws {
        try await run(["reset", "--mixed", commit])
    }

    func addWorktree(at path: FilePath, commit: String) async throws {
        // Twice: also over a registration left `locked` by an interrupted add; roost owns the path.
        try await run(["worktree", "add", "--force", "--force", "--detach", path.string, commit])
    }

    func isAncestor(_ a: String, of b: String) async throws -> Bool {
        let args: [String] = ["merge-base", "--is-ancestor", a, b]
        let result: ExecutionResult<Void, DiscardedOutput, StringOutput<UTF8>> = try await Subprocess.run(
            .name("git"),
            arguments: Arguments(["-C", directory.string] + args),
            environment: environment,
            output: .discarded,
            error: .string(limit: 1 << 20)
        )
        switch result.terminationStatus {
        case .exited(0): return true
        case .exited(1): return false
        default:
            throw GitError(arguments: args, status: exitCode(result.terminationStatus), stderr: result.standardError)
        }
    }

    func distance(from a: String, to b: String) async throws -> Int {
        let s: String = try await run(["rev-list", "--count", "\(a)..\(b)"])
        return Int(s.withoutTrailingNewlines) ?? 0
    }
}

private func exitCode(_ status: TerminationStatus) -> Int32 {
    if case .exited(let c) = status { return c }
    return -1
}

private func splitNul(_ bytes: [UInt8]) -> [String] {
    var result: [String] = []
    var start: Int = 0
    for i in bytes.indices {
        if bytes[i] == 0 {
            if i > start {
                result.append(String(decoding: bytes[start..<i], as: UTF8.self))
            }
            start = i + 1
        }
    }
    if start < bytes.endIndex {
        let tail: ArraySlice<UInt8> = bytes[start...]
        if !tail.isEmpty {
            result.append(String(decoding: tail, as: UTF8.self))
        }
    }
    return result
}

private extension String {
    var withoutTrailingNewlines: String {
        var s: String = self
        while s.last == "\n" || s.last == "\r" { s.removeLast() }
        return s
    }
}
