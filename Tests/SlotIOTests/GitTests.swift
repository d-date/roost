import SystemPackage
import Testing
@testable import SlotIO

@Test func locatesAgentWorktreeFromSubdirectory() async throws {
    let repo = try await TempRepo()
    let wt = try await repo.addWorktree(name: "agent-1")
    let sub = wt.appending("Sources")
    try repo.mkdir(sub)
    let st = try #require(await SourceTreeLocator.locate(cwd: sub))
    #expect(st.root == wt)
    #expect(st.mainRoot == repo.root)
}

@Test func mainCheckoutIsNotASourceTree() async throws {
    let repo = try await TempRepo()
    #expect(await SourceTreeLocator.locate(cwd: repo.root) == nil)
}

@Test func unbornHeadIsNotASourceTree() async throws {
    let repo = try await TempRepo()
    let wt = try await repo.addOrphanWorktree(name: "unborn")
    #expect(await SourceTreeLocator.locate(cwd: wt) == nil)
}

@Test func isAncestorWithInvalidCommitPreservesStderr() async throws {
    let repo = try await TempRepo()
    do {
        _ = try await repo.git.isAncestor("deadbeefdeadbeef", of: "HEAD")
        Issue.record("expected GitError to be thrown")
    } catch let e as GitError {
        #expect(!e.stderr.isEmpty)
    }
}

@Test func inputsAreNulSeparatedWithOddNames() async throws {
    let repo = try await TempRepo()
    try repo.createFile("a b.swift")
    try repo.createFile("ä.swift")
    try repo.createFile("new\nline.swift")
    try repo.createFile("ignored.swift")
    try repo.createFile(".gitignore", content: "ignored.swift\n")
    try await repo.git.run(["add", ".gitignore"])
    let files = try await repo.git.inputs()
    #expect(files.contains("a b.swift"))
    #expect(files.contains("ä.swift"))
    #expect(files.contains("new\nline.swift"))
    #expect(!files.contains("ignored.swift"))
}
