import Darwin
import SystemPackage
import Subprocess
@testable import SlotIO

final class TempRepo {
    let root: FilePath
    let git: Git
    private let temp: TempDir

    init() async throws {
        temp = try TempDir()
        root = realPath(temp.path)
        let env: Subprocess.Environment = .inherit.updating([
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_AUTHOR_NAME": "Test",
            "GIT_AUTHOR_EMAIL": "test@test.example",
            "GIT_COMMITTER_NAME": "Test",
            "GIT_COMMITTER_EMAIL": "test@test.example",
        ])
        git = Git(root, environment: env)
        try await git.run(["init"])
        try await git.run(["commit", "--allow-empty", "-m", "initial"])
    }

    func addWorktree(name: String) async throws -> FilePath {
        let path: FilePath = root.appending(".claude/worktrees/\(name)")
        _ = try Dir.open(root).descend(FilePath(".claude/worktrees"), create: true)
        try await git.addWorktree(at: path, commit: "HEAD")
        return realPath(path)
    }

    func addOrphanWorktree(name: String) async throws -> FilePath {
        let path: FilePath = root.appending(".claude/worktrees/\(name)")
        _ = try Dir.open(root).descend(FilePath(".claude/worktrees"), create: true)
        try await git.run(["worktree", "add", "--orphan", path.string])
        return realPath(path)
    }

    func createFile(_ name: String, content: String = "") throws {
        let p: FilePath = root.appending(name)
        let fd: FileDescriptor = try FileDescriptor.open(
            p, .writeOnly, options: [.create, .exclusiveCreate], permissions: [.ownerReadWrite])
        try fd.closeAfter { _ = try fd.writeAll(content.utf8) }
    }

    func mkdir(_ path: FilePath) throws {
        try path.withPlatformString { p in
            if Darwin.mkdir(p, 0o755) != 0 { throw Errno(rawValue: errno) }
        }
    }
}
