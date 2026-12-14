import Darwin
import SlotCore
import Subprocess
import SystemPackage
import Testing
@testable import SlotIO

private let day: Int = 86_400
private let now: Int = 100 * day

private struct Fixture {
  let cache: TempDir = try! TempDir()
  let derived: TempDir = try! TempDir()
  var layout: SlotLayout { SlotLayout(cacheRoot: realPath(cache.path), repoKey: "repo-abc123") }
  var derivedRoot: FilePath { realPath(derived.path) }

  func config(slots: Int, maxAgeDays: Int = 14) -> Config {
    var c: Config = Config.defaults
    c.slotCount = slots
    c.gcMaxAgeDays = maxAgeDays
    return c
  }

  /// A slot whose `tree/.build` holds `bytes` of data, last used `daysAgo` days before `now`.
  @discardableResult
  func slot(_ index: Int, daysAgo: Int, bytes: Int = 4096) throws -> SlotPaths {
    try layout.create(index)
    let paths: SlotPaths = layout.slot(index)
    let build: Dir = try Dir.open(paths.root).descend(FilePath("tree/.build"), create: true)
    let out: FileDescriptor = FileDescriptor(
      rawValue: openat(build.fd.rawValue, "artifact", O_WRONLY | O_CREAT | O_CLOEXEC, 0o600))
    try out.closeAfter { _ = try out.writeAll([UInt8](repeating: 1, count: bytes)) }
    try LastUse(sourceRoot: "/src", head: "abc", usedAt: now - daysAgo * day).write(to: paths.last)
    return paths
  }

  func collect(_ config: Config, dryRun: Bool = false, capBytes: Int64? = nil) async throws -> [GCAction] {
    try await GC.collect(
      layout: layout, config: config, now: now, dryRun: dryRun, derivedDataRoot: derivedRoot, capBytes: capBytes)
  }

  func exists(_ index: Int) throws -> Bool { try layout.existingSlots().contains(index) }

  /// A DerivedData project folder the way Xcode writes it, including the date that `plutil -convert json` rejects.
  func derivedFolder(_ name: String, workspace: String) async throws {
    _ = try Dir.open(derivedRoot).descend(FilePath(name), create: true)
    let plist: String = derivedRoot.appending("\(name)/info.plist").string
    try await plutil(["-create", "xml1", plist])
    try await plutil(["-insert", "WorkspacePath", "-string", workspace, plist])
    try await plutil(["-insert", "LastAccessedDate", "-date", "2026-12-10T00:00:00Z", plist])
  }
}

private func plutil(_ args: [String]) async throws {
  let result: ExecutionResult<Void, DiscardedOutput, DiscardedOutput> = try await Subprocess.run(
    .path("/usr/bin/plutil"), arguments: Arguments(args), output: .discarded, error: .discarded)
  #expect(result.terminationStatus.isSuccess)
}

@Test func removesSlotsBeyondCountAndAged() async throws {
  let f: Fixture = Fixture()
  for k in 0..<2 { try f.slot(k, daysAgo: 1) }
  try f.slot(2, daysAgo: 30)
  let beyond: [GCAction] = try await f.collect(f.config(slots: 2, maxAgeDays: 60))
  #expect(beyond.map { (a: GCAction) -> Int in a.slot } == [2])
  #expect(beyond.first?.reason == .beyondCount)
  #expect(try f.layout.existingSlots() == [0, 1])

  try f.slot(1, daysAgo: 20)
  let aged: [GCAction] = try await f.collect(f.config(slots: 2))
  #expect(aged.map { (a: GCAction) -> Int in a.slot } == [1])
  #expect(aged.first?.reason == .aged)
  #expect(try f.layout.existingSlots() == [0])
}

@Test func skipsBusySlot() async throws {
  let f: Fixture = Fixture()
  let paths: SlotPaths = try f.slot(0, daysAgo: 30)
  guard let lease: SlotLease = try SlotLease(tryLocking: paths) else {
    Issue.record("slot 0 should be free")
    return
  }
  #expect(try await f.collect(f.config(slots: 2)).isEmpty)
  #expect(try f.exists(0))
  _ = lease.slot
}

@Test func overCapEvictsLRUWholeSlots() async throws {
  let f: Fixture = Fixture()
  try f.slot(0, daysAgo: 2, bytes: 64 * 1024)
  let oldest: SlotPaths = try f.slot(1, daysAgo: 5, bytes: 64 * 1024)
  try f.slot(2, daysAgo: 1, bytes: 64 * 1024)
  var total: Int64 = 0
  for k in 0..<3 { total += try Disk.allocatedBytes(f.layout.slot(k).root) }
  let oldestBytes: Int64 = try Disk.allocatedBytes(oldest.root)
  #expect(oldestBytes >= 64 * 1024)

  let actions: [GCAction] = try await f.collect(f.config(slots: 3), capBytes: total - oldestBytes)
  #expect(actions == [GCAction(slot: 1, reason: .overCap, bytes: oldestBytes)])
  #expect(try f.layout.existingSlots() == [0, 2])
}

@Test func enforceRemovesOnlyWhileOverCap() async throws {
  let f: Fixture = Fixture()
  try f.slot(0, daysAgo: 30)
  try f.slot(1, daysAgo: 1)
  let config: Config = f.config(slots: 1)
  await Disk.enforce(layout: f.layout, config: config, derivedDataRoot: f.derivedRoot)
  #expect(try f.layout.existingSlots() == [0, 1])
  await Disk.enforce(layout: f.layout, config: config, derivedDataRoot: f.derivedRoot, capBytes: 1)
  #expect(try f.layout.existingSlots() == [])
}

/// Over-cap enforce at `time`; the pass itself writes the stamp, wherever it lives.
private func enforceAfterRun(_ f: Fixture, _ layout: SlotLayout, at time: Int) async {
  await Disk.enforceAfterRun(
    layout: layout, config: f.config(slots: 1), now: time, derivedDataRoot: f.derivedRoot, capBytes: 1)
}

private func idleSlot(_ layout: SlotLayout) throws {
  try layout.create(0)
  try LastUse(sourceRoot: "/src", head: "abc", usedAt: now - day).write(to: layout.slot(0).last)
}

@Test func enforceAfterRunSkipsWithinTenMinutesOfTheLastPass() async throws {
  let f: Fixture = Fixture()
  let t: Int = Int(time(nil))
  try idleSlot(f.layout)
  await enforceAfterRun(f, f.layout, at: t)
  #expect(try f.layout.existingSlots() == [])
  try idleSlot(f.layout)
  await enforceAfterRun(f, f.layout, at: t + 590)
  #expect(try f.layout.existingSlots() == [0])
  await enforceAfterRun(f, f.layout, at: t + 610)
  #expect(try f.layout.existingSlots() == [])
}

@Test func enforceAfterRunStampIsPerRepo() async throws {
  let f: Fixture = Fixture()
  let t: Int = Int(time(nil))
  let other: SlotLayout = SlotLayout(cacheRoot: realPath(f.cache.path), repoKey: "other-def456")
  try idleSlot(f.layout)
  try idleSlot(other)
  await enforceAfterRun(f, f.layout, at: t)
  #expect(try f.layout.existingSlots() == [])
  await enforceAfterRun(f, other, at: t + 1)
  #expect(try other.existingSlots() == [])
}

@Test func enforceAfterRunIgnoresFutureStamp() async throws {
  let f: Fixture = Fixture()
  let t: Int = Int(time(nil))
  try idleSlot(f.layout)
  await enforceAfterRun(f, f.layout, at: t)
  try idleSlot(f.layout)
  await enforceAfterRun(f, f.layout, at: t - 1000)
  #expect(try f.layout.existingSlots() == [])
}

@Test func removesWorktreeAndOnlyMatchingDerivedData() async throws {
  let f: Fixture = Fixture()
  let repo: TempRepo = try await TempRepo()
  let paths: SlotPaths = try f.slot(0, daysAgo: 30)
  try Dir.open(paths.root).removeTree("tree")
  try await repo.git.addWorktree(at: paths.tree, commit: "HEAD")
  let tree: String = realPath(paths.tree).string
  try await f.derivedFolder("App-ours", workspace: tree + "/App.xcworkspace")
  try await f.derivedFolder("Pkg-ours", workspace: tree)
  try await f.derivedFolder("App-sibling", workspace: tree + "-other/App.xcworkspace")
  #expect(await DerivedData.folders(workspaceUnder: realPath(paths.tree), root: f.derivedRoot).count == 2)

  let actions: [GCAction] = try await f.collect(f.config(slots: 2))
  #expect(actions.map { (a: GCAction) -> GCAction.Reason in a.reason } == [.aged])
  #expect(try f.derived.list() == ["App-sibling"])
  #expect(try !f.exists(0))
  #expect(!(try await repo.git.run(["worktree", "list", "--porcelain"])).contains(tree))
  #expect((try? Dir.open(repo.root.appending(".git/worktrees")).names()) ?? [] == [])
}

@Test func dryRunRemovesNothing() async throws {
  let f: Fixture = Fixture()
  for k in 0..<3 { try f.slot(k, daysAgo: 30) }
  try await f.derivedFolder("App-ours", workspace: realPath(f.layout.slot(0).tree).string + "/App.xcworkspace")
  let actions: [GCAction] = try await f.collect(f.config(slots: 2), dryRun: true)
  #expect(actions.map { (a: GCAction) -> Int in a.slot } == [0, 1, 2])
  #expect(try f.layout.existingSlots() == [0, 1, 2])
  #expect(try f.derived.list() == ["App-ours"])
}

@Test func acquirerTakingHalfDeletedSlotKeepsItAndCollectContinues() async throws {
  let f: Fixture = Fixture()
  for k in 0..<2 { try f.slot(k, daysAgo: 30) }
  let acquired: LastUse = LastUse(sourceRoot: "/acquirer", head: "def", usedAt: now)
  var leasedMidDelete: Bool = false
  let actions: [GCAction] = try await GC.collect(
    layout: f.layout, config: f.config(slots: 2), now: now, dryRun: false, derivedDataRoot: f.derivedRoot,
    capBytes: nil
  ) { (paths: SlotPaths) in
    guard paths.index == 0, let lease: SlotLease = try! SlotLease(tryLocking: paths) else { return }
    leasedMidDelete = true
    try! acquired.write(to: lease.slot.last)
  }
  #expect(leasedMidDelete)
  #expect(actions.map { (a: GCAction) -> Int in a.slot } == [0, 1])
  #expect(try f.layout.existingSlots() == [0])
  #expect(try LastUse.read(from: f.layout.slot(0).last) == acquired)
  guard let _: SlotLease = try SlotLease(tryLocking: f.layout.slot(0)) else {
    Issue.record("leftover slot should be leasable")
    return
  }
}

private final class Failures: @unchecked Sendable {
  var slots: [Int] = []
}

@Test func failedRemovalIsReportedAndCollectionContinues() async throws {
  let f: Fixture = Fixture()
  let stuck: SlotPaths = try f.slot(0, daysAgo: 30)
  try f.slot(1, daysAgo: 30)
  let artifact: String = stuck.tree.appending(".build/artifact").string
  #expect(chflags(artifact, UInt32(UF_IMMUTABLE)) == 0)
  defer { _ = chflags(artifact, 0) }
  let failures: Failures = Failures()
  let actions: [GCAction] = try await GC.collect(
    layout: f.layout, config: f.config(slots: 2), now: now, dryRun: false, derivedDataRoot: f.derivedRoot,
    capBytes: nil, onFailure: { (slot: Int, _: any Error) in failures.slots.append(slot) })
  #expect(actions.map { (a: GCAction) -> Int in a.slot } == [1])
  #expect(failures.slots == [0])
  #expect(try f.layout.existingSlots() == [0])
}

@Test func derivedDataEscapingTheTreeIsNotRemoved() async throws {
  let f: Fixture = Fixture()
  let paths: SlotPaths = try f.slot(0, daysAgo: 30)
  let tree: String = realPath(paths.tree).string
  try await f.derivedFolder("Other-dotdot", workspace: tree + "/../../../Other/App.xcworkspace")
  try await f.derivedFolder("Other-dot", workspace: tree + "/./App.xcworkspace")
  let actions: [GCAction] = try await f.collect(f.config(slots: 2))
  #expect(actions.map { (a: GCAction) -> Int in a.slot } == [0])
  #expect(try f.derived.list().sorted() == ["Other-dot", "Other-dotdot"])
}

@Test func symlinkedCacheRootIsRefusedNotFollowed() async throws {
  let outside: Fixture = Fixture()
  try outside.slot(0, daysAgo: 30)
  let dir: TempDir = try TempDir()
  try dir.symlink("cache", to: outside.layout.cacheRoot.string)
  let layout: SlotLayout = SlotLayout(cacheRoot: realPath(dir.path).appending("cache"), repoKey: "repo-abc123")
  #expect(throws: Errno.notDirectory) { _ = try layout.existingSlots() }
  #expect(throws: Errno.notDirectory) { _ = try SlotLease(tryLocking: layout.slot(0)) }
  await #expect(throws: Errno.notDirectory) {
    _ = try await GC.collect(
      layout: layout, config: outside.config(slots: 1), now: now, dryRun: false, derivedDataRoot: outside.derivedRoot)
  }
  #expect(try outside.exists(0))
}

@Test func symlinkedRepoDirectoryIsRefusedNotFollowed() throws {
  let outside: Fixture = Fixture()
  try outside.slot(0, daysAgo: 30)
  let cache: TempDir = try TempDir()
  try cache.symlink("repo-abc123", to: outside.layout.repoRoot.string)
  let layout: SlotLayout = SlotLayout(cacheRoot: realPath(cache.path), repoKey: "repo-abc123")
  #expect(throws: Errno.notDirectory) { _ = try layout.existingSlots() }
  #expect(throws: Errno.notDirectory) { _ = try SlotLease(tryLocking: layout.slot(0)) }
}

/// A build can add a DerivedData folder after the slot was measured; removal must take it too.
@Test func derivedDataAddedAfterMeasuringIsRemovedWithTheSlot() async throws {
  let f: Fixture = Fixture()
  let paths: SlotPaths = try f.slot(0, daysAgo: 30)
  let tree: String = realPath(paths.tree).string
  let actions: [GCAction] = try await GC.collect(
    layout: f.layout, config: f.config(slots: 2), now: now, dryRun: false, derivedDataRoot: f.derivedRoot,
    capBytes: nil, afterMeasuring: { () async throws -> Void in
      try await f.derivedFolder("App-late", workspace: tree + "/App.xcworkspace")
    })
  #expect(actions.map { (a: GCAction) -> Int in a.slot } == [0])
  #expect(try f.derived.list().isEmpty)
}

/// Only the slot's own registration is dropped; another prunable worktree of the user's repo is left alone.
@Test func removingASlotLeavesOtherMissingWorktreesRegistered() async throws {
  let f: Fixture = Fixture()
  let repo: TempRepo = try await TempRepo()
  let paths: SlotPaths = try f.slot(0, daysAgo: 30)
  try Dir.open(paths.root).removeTree("tree")
  try await repo.git.addWorktree(at: paths.tree, commit: "HEAD")
  try await repo.git.addWorktree(at: repo.root.appending("other"), commit: "HEAD")
  try Dir.open(repo.root).removeTree("other")
  let admin: FilePath = repo.root.appending(".git/worktrees")
  #expect(try Dir.open(admin).names().sorted() == ["other", "tree"])

  let actions: [GCAction] = try await f.collect(f.config(slots: 2))
  #expect(actions.map { (a: GCAction) -> Int in a.slot } == [0])
  #expect(try !f.exists(0))
  #expect((try? Dir.open(admin).names()) ?? [] == ["other"])
}

/// An after-run enforce that starts while `roost gc` is mid-pass must not evict on top of it: together they would
/// remove two slots where the cap needs one.
@Test func overlappingPassesEvictOnlyWhatTheCapNeeds() async throws {
  let f: Fixture = Fixture()
  for k in 0..<3 { try f.slot(k, daysAgo: 3 - k, bytes: 64 * 1024) }
  var total: Int64 = 0
  for k in 0..<3 { total += try Disk.allocatedBytes(f.layout.slot(k).root) }
  let cap: Int64 = total - 1
  let config: Config = f.config(slots: 3)
  _ = try await GC.collect(
    layout: f.layout, config: config, now: now, dryRun: false, derivedDataRoot: f.derivedRoot, capBytes: cap,
    afterMeasuring: { () async throws -> Void in
      await Disk.enforce(layout: f.layout, config: config, derivedDataRoot: f.derivedRoot, capBytes: cap)
    })
  #expect(try f.layout.existingSlots() == [1, 2])
}
