import Darwin
import SlotCore
import SystemPackage
import Testing
@testable import SlotIO

private struct Captured {
  let status: Int32
  let out: String
  let err: String
}

private final class StatsLog: @unchecked Sendable {
  var items: [MirrorStats] = []
}

private func readAll(_ fd: FileDescriptor) throws -> String {
  var bytes: [UInt8] = []
  var chunk: [UInt8] = [UInt8](repeating: 0, count: 4096)
  while true {
    let n: Int = try chunk.withUnsafeMutableBytes { (b: UnsafeMutableRawBufferPointer) throws -> Int in try fd.read(into: b) }
    if n == 0 { return String(decoding: bytes, as: UTF8.self) }
    bytes += chunk[..<n]
  }
}

/// Runs `command` from `cwd` with stdout and stderr captured through pipes (outputs here are small).
private func run(
  _ command: [String], cwd: FilePath, cache: TempDir, stats: StatsLog = StatsLog()
) async throws -> Captured {
  let out: (readEnd: FileDescriptor, writeEnd: FileDescriptor) = try FileDescriptor.pipe()
  let err: (readEnd: FileDescriptor, writeEnd: FileDescriptor) = try FileDescriptor.pipe()
  let status: Int32 = await Runner.run(
    command: command, cwd: cwd, config: Config.defaults, cacheRoot: cache.path, timeout: .seconds(10),
    afterRun: { (_: SlotLayout, _: Config) in }, stdout: out.writeEnd, stderr: err.writeEnd,
    mirrored: { (s: MirrorStats) in stats.items.append(s) })
  try out.writeEnd.close()
  try err.writeEnd.close()
  defer {
    try? out.readEnd.close()
    try? err.readEnd.close()
  }
  return Captured(status: status, out: try readAll(out.readEnd), err: try readAll(err.readEnd))
}

private func slot0(_ repo: TempRepo, _ cache: TempDir) -> SlotPaths {
  SlotLayout(cacheRoot: cache.path, repoKey: RepoKey.make(mainRoot: repo.root.string)).slot(0)
}

/// `Busy.check` while holding the slot's lock; nil when the lock is held elsewhere.
private func leasedCheck(_ slot: SlotPaths) throws -> BusyState? {
  guard let lease: SlotLease = try SlotLease(tryLocking: slot) else { return nil }
  return Busy.check(lease.slot)
}

@Suite(.serialized) struct RunnerTests {
  @Test func runsInSlotAndRewritesOutput() async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    let cache: TempDir = try TempDir()
    let r: Captured = try await run(["/bin/sh", "-c", "pwd; echo $PWD/x.swift:1: error >&2"], cwd: wt, cache: cache)
    #expect(r.status == 0)
    #expect(r.out == wt.string + "\n")
    #expect(r.err == wt.string + "/x.swift:1: error\n")
    let slot: SlotPaths = slot0(repo, cache)
    #expect(try OwnerRecord.read(from: slot.owner) == nil)
    #expect(try LastUse.read(from: slot.last)?.sourceRoot == wt.string)
  }

  @Test func exitStatusAndSignalPassThrough() async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    let cache: TempDir = try TempDir()
    #expect(try await run(["/bin/sh", "-c", "exit 7"], cwd: wt, cache: cache).status == 7)
    #expect(try await run(["/bin/sh", "-c", "kill -TERM $$"], cwd: wt, cache: cache).status == 143)
  }

  @Test func emptyCommandIsUsageError() async throws {
    let cache: TempDir = try TempDir()
    let r: Captured = try await run([], cwd: cache.path, cache: cache)
    #expect(r.status == 64)
    #expect(!r.err.isEmpty)
  }

  @Test func outsideSourceTreeRunsInPlace() async throws {
    let repo: TempRepo = try await TempRepo()
    let cache: TempDir = try TempDir()
    let r: Captured = try await run(["/bin/sh", "-c", "pwd"], cwd: repo.root, cache: cache)
    #expect(r.status == 0)
    #expect(r.out == repo.root.string + "\n")
    #expect(try cache.list().isEmpty)
  }

  @Test func unbornHeadRunsInPlace() async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addOrphanWorktree(name: "unborn")
    let cache: TempDir = try TempDir()
    let r: Captured = try await run(["/bin/sh", "-c", "pwd"], cwd: wt, cache: cache)
    #expect(r.status == 0)
    #expect(r.out == wt.string + "\n")
    #expect(try cache.list().isEmpty)
  }

  @Test func lingeringGroupMemberIsKilledBeforeRelease() async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    let cache: TempDir = try TempDir()
    let start: ContinuousClock.Instant = ContinuousClock.now
    let r: Captured = try await run(["/bin/sh", "-c", "(sleep 30 &) ; exit 0"], cwd: wt, cache: cache)
    #expect(r.status == 0)
    #expect(ContinuousClock.now - start < .seconds(20))
    #expect(ProcessProbe.pids(withCwdUnder: realPath(slot0(repo, cache).tree).string).isEmpty)
  }

  @Test func secondRunAfterUnchangedTreeWritesNothing() async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    let fd: FileDescriptor = try FileDescriptor.open(
      wt.appending("a.swift"), .writeOnly, options: [.create], permissions: [.ownerReadWrite])
    try fd.closeAfter { _ = try fd.writeAll("let a = 1\n".utf8) }
    let cache: TempDir = try TempDir()
    let stats: StatsLog = StatsLog()
    #expect(try await run(["/usr/bin/true"], cwd: wt, cache: cache, stats: stats).status == 0)
    #expect(try await run(["/usr/bin/true"], cwd: wt, cache: cache, stats: stats).status == 0)
    #expect(stats.items.count == 2)
    #expect(stats.items.first?.written == 1)
    #expect(stats.items.last?.written == 0)
    #expect(stats.items.last?.unchanged == 1)
  }

  @Test func invalidSlotTreeIsRecreated() async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    let cache: TempDir = try TempDir()
    let slot: SlotPaths = slot0(repo, cache)
    try SlotLayout(cacheRoot: cache.path, repoKey: RepoKey.make(mainRoot: repo.root.string)).create(0)
    _ = try Dir.open(slot.root).descend(FilePath("tree/junk"), create: true)
    let r: Captured = try await run(["/bin/sh", "-c", "git rev-parse --show-toplevel"], cwd: wt, cache: cache)
    #expect(r.status == 0)
    #expect(r.out == wt.string + "\n")
    #expect(try Dir.open(realPath(slot.tree)).entry("junk") == nil)
  }

  @Test func symlinkedSlotTreeIsReplacedNotFollowed() async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    try await repo.git.run(["-C", wt.string, "commit", "-q", "--allow-empty", "-m", "agent"])
    let mainHead: String = try await repo.git.run(["rev-parse", "HEAD"])
    let mainIndex: String = try await repo.git.run(["ls-files", "--stage"])
    let cache: TempDir = try TempDir()
    let slot: SlotPaths = slot0(repo, cache)
    try SlotLayout(cacheRoot: cache.path, repoKey: RepoKey.make(mainRoot: repo.root.string)).create(0)
    try Dir.open(slot.root).replaceSymlink("tree", target: repo.root.string)
    #expect(try await run(["/usr/bin/true"], cwd: wt, cache: cache).status == 0)
    #expect(try await repo.git.run(["rev-parse", "HEAD"]) == mainHead)
    #expect(try await repo.git.run(["ls-files", "--stage"]) == mainIndex)
    #expect(try Dir.open(slot.root).entry("tree") == .directory)
  }

  /// `tree/.git` aimed at the main checkout's `.git`, as a gitfile or a symlink, passes a common-dir check.
  @Test(arguments: [true, false]) func treeWhoseGitPointsAtMainCheckoutIsRecreated(gitfile: Bool) async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    let fd: FileDescriptor = try FileDescriptor.open(
      wt.appending("a.swift"), .writeOnly, options: [.create], permissions: [.ownerReadWrite])
    try fd.closeAfter { _ = try fd.writeAll("let a = 1\n".utf8) }
    try await repo.git.run(["-C", wt.string, "add", "."])
    try await repo.git.run(["-C", wt.string, "commit", "-q", "-m", "agent"])
    let mainHead: String = try await repo.git.run(["rev-parse", "HEAD"])
    let mainRef: String = try await repo.git.run(["symbolic-ref", "HEAD"])
    let mainIndex: String = try await repo.git.run(["ls-files", "--stage"])
    let cache: TempDir = try TempDir()
    let slot: SlotPaths = slot0(repo, cache)
    try SlotLayout(cacheRoot: cache.path, repoKey: RepoKey.make(mainRoot: repo.root.string)).create(0)
    let tree: Dir = try Dir.open(slot.root).descend(FilePath("tree"), create: true)
    if gitfile {
      let src: FileDescriptor = try cache.file("gitfile", "gitdir: \(repo.root.string)/.git\n")
      defer { try? src.close() }
      try tree.replaceFile(".git", from: src, executable: false)
    } else {
      try tree.replaceSymlink(".git", target: repo.root.appending(".git").string)
    }
    #expect(try await run(["/usr/bin/true"], cwd: wt, cache: cache).status == 0)
    #expect(try await repo.git.run(["rev-parse", "HEAD"]) == mainHead)
    #expect(try await repo.git.run(["symbolic-ref", "HEAD"]) == mainRef)
    #expect(try await repo.git.run(["ls-files", "--stage"]) == mainIndex)
    let slotTree: FilePath = realPath(slot.tree)
    let agentHead: String = try await repo.git.run(["-C", wt.string, "rev-parse", "HEAD"])
    #expect(try await repo.git.run(["-C", slotTree.string, "rev-parse", "HEAD"]) == agentHead)
    let gitDir: String = try await repo.git.run(["-C", slotTree.string, "rev-parse", "--absolute-git-dir"])
    #expect(gitDir.hasPrefix(repo.root.appending(".git/worktrees/").string))
  }

  @Test func treeOnABranchIsRecreatedDetached() async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    let cache: TempDir = try TempDir()
    #expect(try await run(["/usr/bin/true"], cwd: wt, cache: cache).status == 0)
    let slotTree: FilePath = realPath(slot0(repo, cache).tree)
    try await repo.git.run(["-C", slotTree.string, "switch", "-q", "-c", "stray"])
    #expect(try await run(["/usr/bin/true"], cwd: wt, cache: cache).status == 0)
    #expect(try await repo.git.run(["-C", slotTree.string, "rev-parse", "--symbolic-full-name", "HEAD"]) == "HEAD\n")
  }

  /// A slot checked out at an older commit with no manifest (a crash right after `worktree add`) keeps its HEAD
  /// through an interrupted mirror, so the next run still deletes files only that commit had.
  @Test func interruptedMirrorKeepsOldHeadForCleanup() async throws {
    let repo: TempRepo = try await TempRepo()
    try repo.createFile("old.swift", content: "let old = 1\n")
    try await repo.git.run(["add", "old.swift"])
    try await repo.git.run(["commit", "-q", "-m", "old"])
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    try await repo.git.run(["-C", wt.string, "rm", "-q", "old.swift"])
    try await repo.git.run(["-C", wt.string, "commit", "-q", "-m", "drop old"])
    let cache: TempDir = try TempDir()
    let slot: SlotPaths = slot0(repo, cache)
    try SlotLayout(cacheRoot: cache.path, repoKey: RepoKey.make(mainRoot: repo.root.string)).create(0)
    try await repo.git.addWorktree(at: slot.tree, commit: "HEAD")
    let tree: FilePath = realPath(slot.tree)
    let oldHead: String = try await repo.git.run(["-C", tree.string, "rev-parse", "HEAD"])

    let unreadable: FilePath = wt.appending("locked.txt")
    let fd: FileDescriptor = try FileDescriptor.open(
      unreadable, .writeOnly, options: [.create], permissions: [.ownerReadWrite])
    try fd.closeAfter { _ = try fd.writeAll("x".utf8) }
    try check(chmod(unreadable.string, 0))
    #expect(try await run(["/usr/bin/true"], cwd: wt, cache: cache).status == 70)
    #expect(try await repo.git.run(["-C", tree.string, "rev-parse", "HEAD"]) == oldHead)

    try check(chmod(unreadable.string, 0o644))
    #expect(try await run(["/usr/bin/true"], cwd: wt, cache: cache).status == 0)
    #expect(try Dir.open(tree).entry("old.swift") == nil)
    let agentHead: String = try await repo.git.run(["-C", wt.string, "rev-parse", "HEAD"])
    #expect(try await repo.git.run(["-C", tree.string, "rev-parse", "HEAD"]) == agentHead)
  }

  /// The signal forwarding is process-wide, so a second slot run in the same process fails fast.
  @Test func concurrentRunInOneProcessIsRefused() async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    let other: FilePath = try await repo.addWorktree(name: "agent-2")
    let cache: TempDir = try TempDir()
    let otherCache: TempDir = try TempDir()
    async let first: Captured = run(["/bin/sleep", "3"], cwd: wt, cache: cache)
    try await Task.sleep(for: .seconds(1))
    let second: Captured = try await run(["/usr/bin/true"], cwd: other, cache: otherCache)
    #expect(second.status == 70)
    #expect(second.err.contains("already"))
    #expect(try await first.status == 0)
    #expect(try await run(["/usr/bin/true"], cwd: other, cache: otherCache).status == 0)
  }

  /// A descendant that left the build's group with `setsid` and still has its cwd in the slot keeps it busy.
  @Test func escapedProcessInSlotKeepsItBusyAfterRelease() async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    let cache: TempDir = try TempDir()
    let escape: String =
      "use POSIX; if (fork) { sleep 1; exit 0 } POSIX::setsid(); open STDOUT, '>/dev/null'; open STDERR, '>/dev/null'; sleep 30"
    #expect(try await run(["/usr/bin/perl", "-e", escape], cwd: wt, cache: cache).status == 0)
    let slot: SlotPaths = slot0(repo, cache)
    let escaped: [pid_t] = ProcessProbe.pids(withCwdUnder: realPath(slot.tree).string)
    #expect(escaped.count == 1)
    defer { for pid in escaped { kill(pid, SIGKILL) } }
    #expect(try OwnerRecord.read(from: slot.owner) != nil)
    #expect(try leasedCheck(slot) != .free)
    for pid in escaped { kill(pid, SIGKILL) }
    for _ in 0..<100 where !ProcessProbe.pids(withCwdUnder: realPath(slot.tree).string).isEmpty {
      try await Task.sleep(for: .milliseconds(50))
    }
    #expect(try leasedCheck(slot) == .free)
  }

  @Test(.timeLimit(.minutes(1)), arguments: [-1, 0, 65])
  func slotCountOutOfRangeIsUsageError(_ count: Int) async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    let cache: TempDir = try TempDir()
    let devNull: FileDescriptor = try FileDescriptor.open("/dev/null", .writeOnly)
    defer { try? devNull.close() }
    var config: Config = Config.defaults
    config.slotCount = count
    let status: Int32 = await Runner.run(
      command: ["/usr/bin/true"], cwd: wt, config: config, cacheRoot: cache.path, timeout: nil,
      afterRun: { (_: SlotLayout, _: Config) in }, stdout: devNull, stderr: devNull, mirrored: { (_: MirrorStats) in })
    #expect(status == 64)
    #expect(try cache.list().isEmpty)
  }

  @Test func argumentThroughSymlinkedPathIsMappedIntoSlot() async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    let cache: TempDir = try TempDir()
    let links: TempDir = try TempDir()
    try links.symlink("wt", to: wt.string)
    let logical: String = links.path.appending("wt/new.txt").string
    let r: Captured = try await run(["/usr/bin/touch", logical], cwd: wt, cache: cache)
    #expect(r.status == 0)
    #expect(access(wt.appending("new.txt").string, F_OK) != 0)
    #expect(access(slot0(repo, cache).tree.appending("new.txt").string, F_OK) == 0)
  }

  @Test func absoluteArgumentWithDotDotIsMappedByWhereItLands() async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    let cache: TempDir = try TempDir()
    let r: Captured = try await run(
      ["/usr/bin/touch", wt.string + "/../agent-1/in.txt", wt.string + "/../out.txt"], cwd: wt, cache: cache)
    #expect(r.status == 0, "\(r.err)")
    #expect(access(slot0(repo, cache).tree.appending("in.txt").string, F_OK) == 0)
    #expect(access(wt.removingLastComponent().appending("out.txt").string, F_OK) == 0)
  }

  @Test func relativeArgumentThroughSymlinkLeavingSourceGoesWhereTheLinkLeads() async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    let outside: TempDir = try TempDir()
    _ = try Dir.open(outside.path).descend(FilePath("nested"), create: true)
    #expect(symlink(outside.path.appending("nested").string, wt.removingLastComponent().appending("link").string) == 0)
    let cache: TempDir = try TempDir()
    let r: Captured = try await run(["/usr/bin/touch", "../link/../made.txt"], cwd: wt, cache: cache)
    #expect(r.status == 0, "\(r.err)")
    #expect(access(outside.path.appending("made.txt").string, F_OK) == 0)
  }

  @Test func attachedFlagValueWithDotDotPassesThroughAndExistingDirectoryClimbs() async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    _ = try Dir.open(wt).descend(FilePath("sub"), create: true)
    let cache: TempDir = try TempDir()
    let r: Captured = try await run(
      ["/bin/sh", "-c", "printf '%s\\n' \"$@\"", "sh", "-I../inc", "KEY=../inc", "sub/../../b"], cwd: wt, cache: cache)
    #expect(r.status == 0, "\(r.err)")
    #expect(r.out == "-I../inc\nKEY=../inc\n" + realPath(wt.removingLastComponent()).appending("b").string + "\n")
  }

  /// HEAD moving while the run waits for a slot: the slot is reset to the HEAD the build runs with, not the old one.
  @Test func sourceHeadIsReadAfterWaitingForASlot() async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    let cache: TempDir = try TempDir()
    let layout: SlotLayout = SlotLayout(cacheRoot: cache.path, repoKey: RepoKey.make(mainRoot: repo.root.string))
    try layout.create(0)
    var held: SlotLease? = try SlotLease(tryLocking: layout.slot(0))
    let leased: Bool = held != nil
    #expect(leased)
    var config: Config = Config.defaults
    config.slotCount = 1
    let out: (readEnd: FileDescriptor, writeEnd: FileDescriptor) = try FileDescriptor.pipe()
    let devNull: FileDescriptor = try FileDescriptor.open("/dev/null", .writeOnly)
    defer {
      try? out.readEnd.close()
      try? devNull.close()
    }
    async let status: Int32 = Runner.run(
      command: ["/usr/bin/git", "rev-parse", "HEAD"], cwd: wt, config: config, cacheRoot: cache.path,
      timeout: .seconds(20), afterRun: { (_: SlotLayout, _: Config) in }, stdout: out.writeEnd, stderr: devNull,
      mirrored: { (_: MirrorStats) in })
    try await Task.sleep(for: .seconds(1))
    try await repo.git.run(["-C", wt.string, "commit", "--allow-empty", "-m", "moved"])
    let moved: String? = try await Git(wt).head()
    held = nil
    #expect(await status == 0)
    try out.writeEnd.close()
    #expect(try readAll(out.readEnd) == (moved ?? "") + "\n")
  }

  @Test func emptyCallerDirectoryIsCreatedInSlot() async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    _ = try Dir.open(wt).descend(FilePath("build/sub"), create: true)
    let cache: TempDir = try TempDir()
    let r: Captured = try await run(["/bin/sh", "-c", "pwd"], cwd: wt.appending("build/sub"), cache: cache)
    #expect(r.status == 0)
    #expect(r.out == wt.appending("build/sub").string + "\n")
  }

  /// A post-checkout hook's background writer outlives git; a preparation failure must not free the slot under it.
  @Test func backgroundHookWriterKeepsSlotBusyAfterPreparationFails() async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    let hook: FileDescriptor = try FileDescriptor.open(
      repo.root.appending(".git/hooks/post-checkout"), .writeOnly, options: [.create, .truncate],
      permissions: [.ownerReadWriteExecute])
    try hook.closeAfter { _ = try hook.writeAll("#!/bin/sh\n/bin/sleep 30 > /dev/null 2>&1 &\n".utf8) }
    let locked: FilePath = wt.appending("locked.txt")
    let fd: FileDescriptor = try FileDescriptor.open(locked, .writeOnly, options: [.create], permissions: [.ownerReadWrite])
    try fd.closeAfter { _ = try fd.writeAll("x".utf8) }
    try check(chmod(locked.string, 0))
    defer { _ = chmod(locked.string, 0o644) }
    let cache: TempDir = try TempDir()
    #expect(try await run(["/usr/bin/true"], cwd: wt, cache: cache).status == 70)
    let slot: SlotPaths = slot0(repo, cache)
    let writers: [pid_t] = ProcessProbe.pids(withCwdUnder: realPath(slot.tree).string)
    defer { for pid in writers { kill(pid, SIGKILL) } }
    #expect(writers.count == 1)
    #expect(try OwnerRecord.read(from: slot.owner)?.escaped == true)
    #expect(try leasedCheck(slot) != .free)
  }

  /// A slot's artifacts may come from another tree, configuration, or target, so build-skipping runs are refused
  /// before the slot is touched.
  @Test(arguments: [["swift", "test", "--skip-build"], ["xcodebuild", "test-without-building"]])
  func buildSkippingRunIsRefusedWithoutTouchingTheSlot(_ args: [String]) async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    let cache: TempDir = try TempDir()
    let r: Captured = try await run(["/bin/sh", "-c", "echo ran"] + args, cwd: wt, cache: cache)
    #expect(r.status == 69)
    #expect(r.out.isEmpty)
    #expect(r.err == "roost: build-skipping runs are not supported in a shared slot; run the build and tests together\n")
    #expect(try cache.list().isEmpty)
  }

  @Test func untrackedNestedRepositoryIsSkipped() async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    try await repo.git.run(["init", "-q", wt.appending("nested").string])
    let listed: String = try await repo.git.run(["-C", wt.string, "ls-files", "--cached", "--others", "--exclude-standard"])
    #expect(listed == "nested/\n")
    let cache: TempDir = try TempDir()
    #expect(try await run(["/usr/bin/true"], cwd: wt, cache: cache).status == 0)
  }

  @Test func commandNotFoundInSlotExits127() async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    let cache: TempDir = try TempDir()
    #expect(try await run(["/nonexistent"], cwd: wt, cache: cache).status == 127)
  }

  @Test(.timeLimit(.minutes(1))) func escapedWriterDoesNotHoldRunOpen() async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    let cache: TempDir = try TempDir()
    let devNull: FileDescriptor = try FileDescriptor.open("/dev/null", .writeOnly)
    defer { try? devNull.close() }
    // A daemon that leaves the build's group and writes to the inherited stdout for 20 s.
    let daemon: String = "exit 0 if fork; setpgrp(0, 0); my $t = time + 20; print \"x\" x 4096 while time < $t"
    let start: ContinuousClock.Instant = ContinuousClock.now
    let status: Int32 = await Runner.run(
      command: ["/usr/bin/perl", "-e", daemon], cwd: wt, config: Config.defaults, cacheRoot: cache.path,
      timeout: .seconds(10), afterRun: { (_: SlotLayout, _: Config) in }, stdout: devNull, stderr: devNull,
      mirrored: { (_: MirrorStats) in })
    #expect(status == 0)
    #expect(ContinuousClock.now - start < .seconds(10))
  }

  @Test func nonRepositoryCwdRunsInPlace() async throws {
    let dir: TempDir = try TempDir()
    let cwd: FilePath = realPath(dir.path)
    let cache: TempDir = try TempDir()
    let r: Captured = try await run(["/bin/sh", "-c", "pwd"], cwd: cwd, cache: cache)
    #expect(r.status == 0)
    #expect(r.out == cwd.string + "\n")
    #expect(try cache.list().isEmpty)
  }

  /// A reset SIGKILLed in the slot leaves its lock behind; no git can be working there once roost holds the
  /// lease and the slot is free, so the next reset must not fail on it forever.
  @Test(arguments: ["index.lock", "HEAD.lock"]) func staleGitLockInSlotIsCleared(lock: String) async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    let cache: TempDir = try TempDir()
    #expect(try await run(["/usr/bin/true"], cwd: wt, cache: cache).status == 0)
    let gitDir: FilePath = try await Git(realPath(slot0(repo, cache).tree)).gitDir()
    try FileDescriptor.open(gitDir.appending(lock), .writeOnly, options: [.create], permissions: [.ownerReadWrite])
      .close()
    try await repo.git.run(["-C", wt.string, "commit", "-q", "--allow-empty", "-m", "two"])
    let r: Captured = try await run(["/usr/bin/true"], cwd: wt, cache: cache)
    #expect(r.status == 0, "\(r.err)")
  }

  /// `worktree add` SIGKILLed before `update-ref` leaves a null HEAD; killed during the checkout, it leaves the
  /// registration `locked`. Either way the next runs must recreate the tree, not fail on it forever.
  @Test(arguments: [true, false]) func interruptedWorktreeAddIsRecreated(nullHead: Bool) async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    let cache: TempDir = try TempDir()
    #expect(try await run(["/usr/bin/true"], cwd: wt, cache: cache).status == 0)
    let tree: FilePath = realPath(slot0(repo, cache).tree)
    let gitDir: FilePath = try await Git(tree).gitDir()
    let fd: FileDescriptor = try FileDescriptor.open(
      gitDir.appending(nullHead ? "HEAD" : "locked"), .writeOnly, options: [.create, .truncate],
      permissions: [.ownerReadWrite])
    try fd.closeAfter { _ = try fd.writeAll(((nullHead ? String(repeating: "0", count: 40) : "initializing") + "\n").utf8) }
    if !nullHead { try Dir.open(tree).remove(".git") }
    for _ in 0..<2 {
      let r: Captured = try await run(["/usr/bin/true"], cwd: wt, cache: cache)
      #expect(r.status == 0, "\(r.err)")
    }
  }

  @Test func newCommitIsResetIntoSlotWithoutTouchingUnchangedFiles() async throws {
    let repo: TempRepo = try await TempRepo()
    let wt: FilePath = try await repo.addWorktree(name: "agent-1")
    for (name, text) in [("a.swift", "let a = 1\n"), ("b.swift", "let b = 1\n")] {
      let fd: FileDescriptor = try FileDescriptor.open(
        wt.appending(name), .writeOnly, options: [.create, .truncate], permissions: [.ownerReadWrite])
      try fd.closeAfter { _ = try fd.writeAll(text.utf8) }
    }
    try await repo.git.run(["-C", wt.string, "add", "."])
    try await repo.git.run(["-C", wt.string, "commit", "-q", "-m", "one"])
    let cache: TempDir = try TempDir()
    #expect(try await run(["/usr/bin/true"], cwd: wt, cache: cache).status == 0)
    let tree: FilePath = realPath(slot0(repo, cache).tree)
    var before: stat = stat()
    #expect(lstat(tree.appending("a.swift").string, &before) == 0)

    let fd: FileDescriptor = try FileDescriptor.open(wt.appending("b.swift"), .writeOnly, options: [.truncate])
    try fd.closeAfter { _ = try fd.writeAll("let b = 2\n".utf8) }
    try await repo.git.run(["-C", wt.string, "commit", "-q", "-am", "two"])
    #expect(try await run(["/usr/bin/true"], cwd: wt, cache: cache).status == 0)

    let head: String = try await repo.git.run(["-C", wt.string, "rev-parse", "HEAD"])
    #expect(try await repo.git.run(["-C", tree.string, "rev-parse", "HEAD"]) == head)
    var after: stat = stat()
    #expect(lstat(tree.appending("a.swift").string, &after) == 0)
    #expect(after.st_ino == before.st_ino)
    #expect(after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec)
    #expect(after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec)
  }
}
