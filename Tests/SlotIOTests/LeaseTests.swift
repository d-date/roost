import Darwin
import SlotCore
import SystemPackage
import Testing
@testable import SlotIO

private struct Fixture {
  let cache: TempDir = try! TempDir()
  var layout: SlotLayout { SlotLayout(cacheRoot: realPath(cache.path), repoKey: "repo-abc123") }
  var tree: SourceTree {
    let root: FilePath = realPath(cache.path).appending("source")
    return SourceTree(root: root, mainRoot: root, callerCwd: root)
  }

  func config(slots: Int) -> Config {
    var c: Config = Config.defaults
    c.slotCount = slots
    return c
  }

  func lease(slots: Int, timeout: Duration? = nil, log: @escaping @Sendable (String) -> Void = { (_: String) in })
    async throws -> SlotLease
  {
    try await Acquire.lease(layout: layout, config: config(slots: slots), tree: tree, head: "HEAD", timeout: timeout, log: log)
  }

  /// A slot directory with an empty `tree/`, ready for records.
  func slot(_ index: Int) throws -> SlotPaths {
    try layout.create(index)
    let paths: SlotPaths = layout.slot(index)
    _ = try Dir.open(paths.root).descend(FilePath("tree"), create: true)
    return paths
  }
}

/// Spawns `argv` as the leader of a new process group.
private func spawn(_ argv: [String], cwd: String? = nil) throws -> pid_t {
  var attr: posix_spawnattr_t? = nil
  posix_spawnattr_init(&attr)
  defer { posix_spawnattr_destroy(&attr) }
  // Default dispositions and an empty mask, as `roost run` gives a build; the test runner's would be inherited.
  var all: sigset_t = sigset_t()
  sigfillset(&all)
  posix_spawnattr_setsigdefault(&attr, &all)
  var none: sigset_t = sigset_t()
  sigemptyset(&none)
  posix_spawnattr_setsigmask(&attr, &none)
  posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
  posix_spawnattr_setpgroup(&attr, 0)
  var actions: posix_spawn_file_actions_t? = nil
  posix_spawn_file_actions_init(&actions)
  defer { posix_spawn_file_actions_destroy(&actions) }
  if let cwd { posix_spawn_file_actions_addchdir_np(&actions, cwd) }
  var cargs: [UnsafeMutablePointer<CChar>?] = argv.map { (a: String) -> UnsafeMutablePointer<CChar>? in strdup(a) } + [nil]
  defer { for p in cargs { free(p) } }
  var pid: pid_t = 0
  let rc: Int32 = posix_spawn(&pid, argv[0], &actions, &attr, &cargs, environ)
  guard rc == 0 else { throw Errno(rawValue: rc) }
  return pid
}

/// Kills what is left of the group and reaps the leader if it is still our child. `spawned` is taken at spawn,
/// so a pid or pgid reused after a test reaped the leader is never signalled or reaped.
private func cleanUp(_ spawned: ProcessIdentity) {
  if Busy.groupIsAlive(spawned) { _ = kill(-spawned.pid, SIGKILL) }
  guard ProcessIdentity.of(spawned.pid) == spawned else { return }
  var status: Int32 = 0
  _ = waitpid(spawned.pid, &status, 0)
}

/// The identity of a process that has exited and been reaped.
private func deadIdentity() throws -> ProcessIdentity {
  let pid: pid_t = try spawn(["/usr/bin/true"])
  let id: ProcessIdentity? = ProcessIdentity.of(pid)
  var status: Int32 = 0
  _ = waitpid(pid, &status, 0)
  let identity: ProcessIdentity = try #require(id)
  #expect(!identity.isAlive)
  return identity
}

private func waitUntil(_ condition: () -> Bool) async throws {
  for _ in 0..<100 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
  #expect(condition())
}

// ponytail: unsynchronized; Acquire calls `log` from its own task only, never concurrently.
private final class Lines: @unchecked Sendable {
  var items: [String] = []
}

private func owner(runner: ProcessIdentity, group: ProcessIdentity?) -> OwnerRecord {
  OwnerRecord(runner: runner, group: group, sourceRoot: "/src", command: ["xcodebuild", "build"], startedAt: 1)
}

@Test func recordsRoundTrip() throws {
  let f: Fixture = Fixture()
  let paths: SlotPaths = try f.slot(0)
  #expect(try OwnerRecord.read(from: paths.owner) == nil)
  let record: OwnerRecord = owner(runner: ProcessIdentity.of(getpid())!, group: nil)
  try record.write(to: paths.owner)
  #expect(try OwnerRecord.read(from: paths.owner) == record)
  let last: LastUse = LastUse(sourceRoot: "/src", head: "abc", usedAt: 7)
  try last.write(to: paths.last)
  #expect(try LastUse.read(from: paths.last) == last)
}

@Test func twoLeasesFromSameTreeGetDifferentSlots() async throws {
  let f: Fixture = Fixture()
  let first: SlotLease = try await f.lease(slots: 3)
  let second: SlotLease = try await f.lease(slots: 3)
  #expect(first.slot.index != second.slot.index)
  #expect(try f.layout.existingSlots() == [0, 1])
}

@Test func thirdWaitsAndTimesOut() async throws {
  let f: Fixture = Fixture()
  let a: SlotLease = try await f.lease(slots: 2)
  let b: SlotLease = try await f.lease(slots: 2)
  let logged: Lines = Lines()
  let start: ContinuousClock.Instant = ContinuousClock.now
  await #expect(throws: AcquireError.timedOut) {
    _ = try await f.lease(slots: 2, timeout: .seconds(1), log: { (line: String) in logged.items.append(line) })
  }
  let elapsed: Duration = ContinuousClock.now - start
  #expect(elapsed >= .seconds(1) && elapsed < .seconds(3))
  #expect(logged.items.count == 1)
  _ = (a.slot.index, b.slot.index)
}

@Test func releasedSlotIsReused() async throws {
  let f: Fixture = Fixture()
  do { _ = try await f.lease(slots: 2) }
  let again: SlotLease = try await f.lease(slots: 2)
  #expect(again.slot.index == 0)
  #expect(try f.layout.existingSlots() == [0])
}

@Test func killedRunnerWithLiveGroupKeepsSlotBusy() async throws {
  let f: Fixture = Fixture()
  let paths: SlotPaths = try f.slot(0)
  let pid: pid_t = try spawn(["/bin/sleep", "30"])
  let spawned: ProcessIdentity = try #require(ProcessIdentity.of(pid))
  defer { cleanUp(spawned) }
  let group: ProcessIdentity = try #require(ProcessIdentity.of(pid))
  let record: OwnerRecord = owner(runner: try deadIdentity(), group: group)
  try record.write(to: paths.owner)
  #expect(Busy.check(paths) == .busy(record))
}

@Test func liveGroupWithLongCommandKeepsSlotBusy() async throws {
  let f: Fixture = Fixture()
  let paths: SlotPaths = try f.slot(0)
  let pid: pid_t = try spawn(["/bin/sleep", "30"])
  let spawned: ProcessIdentity = try #require(ProcessIdentity.of(pid))
  defer { cleanUp(spawned) }
  var record: OwnerRecord = owner(runner: try deadIdentity(), group: spawned)
  record.command += [String(repeating: "x", count: 200 * 1024)]
  try record.write(to: paths.owner)
  // Compared as a Bool so a failure does not print the 200 KiB command.
  let busy: Bool = Busy.check(paths) == .busy(record)
  #expect(busy)
}

@Test func groupWhoseLeaderExitedStaysBusyWhileMembersRemain() async throws {
  let f: Fixture = Fixture()
  let paths: SlotPaths = try f.slot(0)
  let pid: pid_t = try spawn(["/bin/sh", "-c", "/bin/sleep 30 & exit 0"])
  let spawned: ProcessIdentity = try #require(ProcessIdentity.of(pid))
  defer { cleanUp(spawned) }
  let group: ProcessIdentity = try #require(ProcessIdentity.of(pid))
  var status: Int32 = 0
  _ = waitpid(pid, &status, 0)
  #expect(!group.isAlive)
  #expect(ProcessProbe.groupHasMembers(pid))
  let record: OwnerRecord = owner(runner: try deadIdentity(), group: group)
  try record.write(to: paths.owner)
  #expect(Busy.check(paths) == .busy(record))
  if Busy.groupIsAlive(group) { _ = kill(-pid, SIGKILL) }
  try await waitUntil { !ProcessProbe.groupHasMembers(pid) }
  #expect(Busy.check(paths) == .free)
}

@Test func stoppedOrphanIsReclaimed() async throws {
  let f: Fixture = Fixture()
  let paths: SlotPaths = try f.slot(0)
  let pid: pid_t = try spawn(["/bin/sleep", "30"])
  let spawned: ProcessIdentity = try #require(ProcessIdentity.of(pid))
  defer { cleanUp(spawned) }
  let group: ProcessIdentity = try #require(ProcessIdentity.of(pid))
  kill(pid, SIGSTOP)
  try await waitUntil { group.isStopped }
  try owner(runner: try deadIdentity(), group: group).write(to: paths.owner)
  #expect(Busy.check(paths) == .free)
  var status: Int32 = 0
  #expect(waitpid(pid, &status, WNOHANG) == pid)
  #expect(status & 0x7f == SIGKILL)
}

@Test func stoppedGroupWithLiveRunnerStaysBusy() async throws {
  let f: Fixture = Fixture()
  let paths: SlotPaths = try f.slot(0)
  let pid: pid_t = try spawn(["/bin/sleep", "30"])
  let spawned: ProcessIdentity = try #require(ProcessIdentity.of(pid))
  defer { cleanUp(spawned) }
  let group: ProcessIdentity = try #require(ProcessIdentity.of(pid))
  kill(pid, SIGSTOP)
  try await waitUntil { group.isStopped }
  let record: OwnerRecord = owner(runner: try #require(ProcessIdentity.of(getpid())), group: group)
  try record.write(to: paths.owner)
  #expect(Busy.check(paths) == .busy(record))
  #expect(group.isStopped)
}

@Test func reusedPidIsNotTrusted() async throws {
  let f: Fixture = Fixture()
  let paths: SlotPaths = try f.slot(0)
  let reused: ProcessIdentity = ProcessIdentity(pid: getpid(), startSeconds: 1, startMicros: 0)
  try owner(runner: try deadIdentity(), group: reused).write(to: paths.owner)
  #expect(Busy.check(paths) == .free)
  #expect(ProcessIdentity.of(getpid()) != nil)
}

@Test func runningProcessWithCwdInSlotWithoutRecordIsBusy() async throws {
  let f: Fixture = Fixture()
  let paths: SlotPaths = try f.slot(0)
  let record: OwnerRecord = owner(runner: try deadIdentity(), group: nil)
  try record.write(to: paths.owner)
  #expect(Busy.check(paths) == .free)
  let pid: pid_t = try spawn(["/bin/sleep", "30"], cwd: paths.tree.string)
  let spawned: ProcessIdentity = try #require(ProcessIdentity.of(pid))
  defer { cleanUp(spawned) }
  try await waitUntil { ProcessProbe.pids(withCwdUnder: paths.tree.string).contains(pid) }
  #expect(Busy.check(paths) == .busy(record))
}

@Test func stoppedProcessWithCwdInSlotIsKilled() async throws {
  let f: Fixture = Fixture()
  let paths: SlotPaths = try f.slot(0)
  try owner(runner: try deadIdentity(), group: nil).write(to: paths.owner)
  let pid: pid_t = try spawn(["/bin/sleep", "30"], cwd: paths.tree.string)
  let spawned: ProcessIdentity = try #require(ProcessIdentity.of(pid))
  defer { cleanUp(spawned) }
  let id: ProcessIdentity = try #require(ProcessIdentity.of(pid))
  kill(pid, SIGSTOP)
  try await waitUntil { id.isStopped }
  #expect(Busy.check(paths) == .free)
  var status: Int32 = 0
  #expect(waitpid(pid, &status, 0) == pid)
  #expect(status & 0x7f == SIGKILL)
}

@Test func missingOwnerRecordIsFreeWithoutCwdScan() async throws {
  let f: Fixture = Fixture()
  let paths: SlotPaths = try f.slot(0)
  let pid: pid_t = try spawn(["/bin/sleep", "30"], cwd: paths.tree.string)
  let spawned: ProcessIdentity = try #require(ProcessIdentity.of(pid))
  defer { cleanUp(spawned) }
  try await waitUntil { ProcessProbe.pids(withCwdUnder: paths.tree.string).contains(pid) }
  #expect(Busy.check(paths) == .free)
}

@Test func leasePrefersSlotLastUsedBySameTree() async throws {
  let f: Fixture = Fixture()
  for k in 0..<2 {
    let paths: SlotPaths = try f.slot(k)
    try LastUse(sourceRoot: k == 1 ? f.tree.root.string : "/other", head: "deadbeef", usedAt: 10 - k).write(to: paths.last)
  }
  let lease: SlotLease = try await f.lease(slots: 3)
  #expect(lease.slot.index == 1)
}

/// Whether a lease could be taken; it is released before returning.
private func canLease(_ slot: SlotPaths, afterOpen: () -> Void = {}) throws -> Bool {
  guard let _: SlotLease = try SlotLease(tryLocking: slot, afterOpen: afterOpen) else { return false }
  return true
}

@Test func lockFileReplacedBeforeFlockIsBusy() throws {
  let f: Fixture = Fixture()
  let paths: SlotPaths = try f.slot(0)
  let leased: Bool = try canLease(paths) {
    // gc removed the slot and an acquirer recreated it while this one held the old descriptor.
    try! Dir.open(paths.root).remove("lock")
    try! FileDescriptor.open(paths.lock, .readOnly, options: [.create], permissions: [.ownerReadWrite]).close()
  }
  #expect(!leased)
  #expect(try canLease(paths))
}

@Test func removedSlotIsBusyNotAnError() throws {
  let f: Fixture = Fixture()
  _ = try f.slot(0)
  #expect(try !canLease(f.layout.slot(1)))
  let leased: Bool = try canLease(f.layout.slot(0)) {
    try! Dir.open(f.layout.repoRoot).removeTree("slot-0")
  }
  #expect(!leased)
}

@Test func symlinkedTreeIsNotScanned() async throws {
  let f: Fixture = Fixture()
  try f.layout.create(0)
  let paths: SlotPaths = f.layout.slot(0)
  let elsewhere: TempDir = try TempDir()
  try Dir.open(paths.root).replaceSymlink("tree", target: realPath(elsewhere.path).string)
  try owner(runner: try deadIdentity(), group: nil).write(to: paths.owner)
  let pid: pid_t = try spawn(["/bin/sleep", "30"], cwd: realPath(elsewhere.path).string)
  let spawned: ProcessIdentity = try #require(ProcessIdentity.of(pid))
  defer { cleanUp(spawned) }
  let id: ProcessIdentity = try #require(ProcessIdentity.of(pid))
  kill(pid, SIGSTOP)
  try await waitUntil { id.isStopped }
  #expect(Busy.check(paths) == .free)
  try await Task.sleep(for: .milliseconds(200))
  var status: Int32 = 0
  #expect(waitpid(pid, &status, WNOHANG) == 0)
}

@Test func terminatingStoppedGroupDoesNotWaitForKill() async throws {
  // A build that handles SIGTERM, as xcodebuild does; a default-action SIGTERM kills even a stopped process.
  // perl stops itself only after installing the handler, so no sleep is needed.
  let pid: pid_t = try spawn(["/usr/bin/perl", "-e", "$SIG{TERM} = sub { exit 3 }; kill 'STOP', $$; sleep 30"])
  let spawned: ProcessIdentity = try #require(ProcessIdentity.of(pid))
  defer { cleanUp(spawned) }
  let group: ProcessIdentity = try #require(ProcessIdentity.of(pid))
  try await waitUntil { group.isStopped }
  let start: ContinuousClock.Instant = ContinuousClock.now
  Busy.terminate(group)
  #expect(ContinuousClock.now - start < .seconds(2))
  var status: Int32 = 0
  #expect(waitpid(pid, &status, 0) == pid)
  #expect(status == 3 << 8)
}

@Test(arguments: [0, 1, -1] as [pid_t])
func ownerRecordWithReservedPidIsRejected(_ pid: pid_t) throws {
  let f: Fixture = Fixture()
  let paths: SlotPaths = try f.slot(0)
  let bad: ProcessIdentity = ProcessIdentity(pid: pid, startSeconds: 1, startMicros: 0)
  try owner(runner: bad, group: bad).write(to: paths.owner)
  #expect(throws: RecordError.self) { try OwnerRecord.read(from: paths.owner) }
  #expect(Busy.check(paths) == .free)
}

/// `roost run` was SIGKILLed, so release never marked the record escaped: a descendant that left the recorded
/// group (now gone) and still works in the slot keeps it busy, and is not signalled.
@Test func deadGroupWithProcessInSlotStaysBusy() async throws {
  let f: Fixture = Fixture()
  let paths: SlotPaths = try f.slot(0)
  let record: OwnerRecord = owner(runner: try deadIdentity(), group: try deadIdentity())
  try record.write(to: paths.owner)
  #expect(Busy.check(paths) == .free)
  let pid: pid_t = try spawn(["/bin/sleep", "30"], cwd: paths.tree.string)
  let spawned: ProcessIdentity = try #require(ProcessIdentity.of(pid))
  defer { cleanUp(spawned) }
  try await waitUntil { ProcessProbe.pids(withCwdUnder: paths.tree.string).contains(pid) }
  kill(pid, SIGSTOP)
  try await waitUntil { spawned.isStopped }
  #expect(Busy.check(paths) == .busy(record))
  #expect(spawned.isAlive)
}

/// A build stopped after a descendant left its group, then `roost run` was SIGKILLed: reclaiming the stopped
/// group must not free the slot while the escaped descendant still works in it.
@Test func reclaimedStoppedGroupWithEscapedProcessInSlotStaysBusy() async throws {
  let f: Fixture = Fixture()
  let paths: SlotPaths = try f.slot(0)
  let pid: pid_t = try spawn(["/bin/sleep", "30"])
  let spawned: ProcessIdentity = try #require(ProcessIdentity.of(pid))
  defer { cleanUp(spawned) }
  kill(pid, SIGSTOP)
  try await waitUntil { spawned.isStopped }
  let escapedPid: pid_t = try spawn(["/bin/sleep", "30"], cwd: paths.tree.string)
  let escaped: ProcessIdentity = try #require(ProcessIdentity.of(escapedPid))
  defer { cleanUp(escaped) }
  try await waitUntil { ProcessProbe.pids(withCwdUnder: paths.tree.string).contains(escapedPid) }
  let record: OwnerRecord = owner(runner: try deadIdentity(), group: spawned)
  try record.write(to: paths.owner)
  #expect(Busy.check(paths) == .busy(record))
  #expect(escaped.isAlive)
}
