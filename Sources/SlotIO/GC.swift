import Darwin
import SlotCore
import SystemPackage

public struct GCAction: Sendable, Equatable {
  public enum Reason: Sendable {
    case beyondCount, aged, overCap
  }

  public let slot: Int
  public let reason: Reason
  /// The slot directory plus its DerivedData folders.
  public let bytes: Int64
}

public enum GC {
  /// Removes idle slots beyond `slotCount`, idle slots unused for more than `gcMaxAgeDays`, and then, while the
  /// slots exceed `maxTotalGiB`, idle slots least recently used first. Busy slots are skipped but still count.
  /// A slot that fails to be removed is passed to `onFailure` and kept; collection goes on with the others.
  public static func collect(
    layout: SlotLayout, config: Config, now: Int, dryRun: Bool, derivedDataRoot: FilePath,
    onFailure: (Int, any Error) -> Void = { (_: Int, _: any Error) in }
  ) async throws -> [GCAction] {
    try await collect(
      layout: layout, config: config, now: now, dryRun: dryRun, derivedDataRoot: derivedDataRoot, capBytes: nil,
      onFailure: onFailure)
  }

  static func collect(
    layout: SlotLayout, config: Config, now: Int, dryRun: Bool, derivedDataRoot: FilePath, capBytes: Int64?,
    capOnly: Bool = false, afterUnlinkingLock: (SlotPaths) -> Void = { (_: SlotPaths) in },
    afterMeasuring: () async throws -> Void = {},
    onFailure: (Int, any Error) -> Void = { (_: Int, _: any Error) in }
  ) async throws -> [GCAction] {
    // Passes over one repo run one at a time: a second pass would count what the first removes and evict more.
    // The after-run enforce (`capOnly`) skips instead of waiting.
    guard let lock: CInt = try lockRepo(layout, wait: !capOnly) else { return [] }
    defer { _ = Darwin.close(lock) }
    let slots: [Candidate] = try await measure(layout: layout, derivedDataRoot: derivedDataRoot)
    try await afterMeasuring()
    var actions: [GCAction] = []
    var kept: [Candidate] = []
    var failed: Set<Int> = []
    func removed(_ slot: Candidate) async -> Bool {
      do {
        return try await remove(
          slot, dryRun: dryRun, derivedDataRoot: derivedDataRoot, afterUnlinkingLock: afterUnlinkingLock)
      } catch {
        onFailure(slot.paths.index, error)
        failed.insert(slot.paths.index)
        return false
      }
    }
    for slot in slots {
      let reason: GCAction.Reason? =
        capOnly ? nil
        : slot.paths.index >= config.slotCount ? .beyondCount
        : now - slot.lastUsed > config.gcMaxAgeDays * 86_400 ? .aged : nil
      if let reason, await removed(slot) {
        actions.append(GCAction(slot: slot.paths.index, reason: reason, bytes: slot.bytes))
      } else {
        kept.append(slot)
      }
    }

    let cap: Int64 = capBytes ?? Int64(config.maxTotalGiB) << 30
    var total: Int64 = kept.reduce(0) { (sum: Int64, c: Candidate) -> Int64 in sum + c.bytes }
    let lru: [Candidate] = kept.sorted { (a: Candidate, b: Candidate) -> Bool in
      (a.lastUsed, a.paths.index) < (b.lastUsed, b.paths.index)
    }
    for slot in lru where total > cap && !failed.contains(slot.paths.index) {
      if await removed(slot) {
        actions.append(GCAction(slot: slot.paths.index, reason: .overCap, bytes: slot.bytes))
        total -= slot.bytes
      }
    }
    return actions
  }

  /// A descriptor holding `flock` on `<repoRoot>/.gc-lock`; nil when there is no repo directory, or when
  /// another pass holds the lock and `wait` is false.
  private static func lockRepo(_ layout: SlotLayout, wait: Bool) throws(Errno) -> CInt? {
    guard let repo: Dir = try layout.openRepoRoot() else { return nil }
    let fd: CInt = openat(repo.fd.rawValue, ".gc-lock", O_RDONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    if fd < 0 { throw Errno(rawValue: errno) }
    while flock(fd, wait ? LOCK_EX : LOCK_EX | LOCK_NB) != 0 {
      let error: Int32 = errno
      if error == EINTR { continue }
      _ = Darwin.close(fd)
      if error == EWOULDBLOCK { return nil }
      throw Errno(rawValue: error)
    }
    return fd
  }

  struct Candidate {
    let paths: SlotPaths
    /// The slot directory plus its DerivedData folders.
    let bytes: Int64
    let lastUsed: Int
  }

  static func measure(layout: SlotLayout, derivedDataRoot: FilePath) async throws -> [Candidate] {
    let derived: [(folder: FilePath, workspace: String)] = await DerivedData.workspaces(root: derivedDataRoot)
    var slots: [Candidate] = []
    for k in try layout.existingSlots() {
      let paths: SlotPaths = layout.slot(k)
      let folders: [FilePath] = DerivedData.owned(by: realPath(paths.root).appending("tree"), in: derived)
      var bytes: Int64 = try Disk.allocatedBytes(paths.root)
      for folder in folders { bytes += try Disk.allocatedBytes(folder) }
      slots.append(Candidate(paths: paths, bytes: bytes, lastUsed: lastUsed(paths)))
    }
    return slots
  }

  /// Whether the slot was (or, in a dry run, would be) removed: only while holding its lease, only if no build
  /// is left in it, and only if no build used it since it was measured.
  private static func remove(
    _ slot: Candidate, dryRun: Bool, derivedDataRoot: FilePath, afterUnlinkingLock: (SlotPaths) -> Void
  ) async throws -> Bool {
    guard let lease: SlotLease = try SlotLease(tryLocking: slot.paths) else { return false }
    guard Busy.check(lease.slot) == .free, lastUsed(slot.paths) == slot.lastUsed else { return false }
    if !dryRun {
      // Listed again under the lease: a build may have added a folder after the slot was measured.
      let folders: [FilePath] = await DerivedData.folders(
        workspaceUnder: realPath(slot.paths.root).appending("tree"), root: derivedDataRoot)
      try await delete(folders: folders, holding: lease, afterUnlinkingLock: afterUnlinkingLock)
    }
    return true
  }

  /// Acquirers that race with this see the lock taken, then the slot gone (see `SlotLease`).
  private static func delete(
    folders: [FilePath], holding lease: borrowing SlotLease, afterUnlinkingLock: (SlotPaths) -> Void
  ) async throws {
    let paths: SlotPaths = lease.slot
    if try Dir.open(paths.root).entry("tree") == .directory {
      // Deleted in-process under the lease: a `git worktree remove` subprocess would keep deleting files after a
      // SIGKILLed gc released the lease. Only this slot's registration goes; `git worktree prune` would also drop
      // the user's other worktrees whose directories are missing.
      let tree: FilePath = realPath(paths.root).appending("tree")
      let common: FilePath? = try? await Git(tree).commonDir()
      let ids: [String] = common.map { (c: FilePath) -> [String] in registrations(of: tree, in: c) } ?? []
      try Dir.open(paths.root).removeTree("tree")
      if let common, !ids.isEmpty {
        let admin: Dir = try Dir.open(common.appending("worktrees"))
        for id in ids { try admin.removeTree(id) }
      }
    }
    for folder in folders {
      try Dir.open(folder.removingLastComponent()).removeTree(folder.lastComponent!.string)
    }
    // `lock` goes last: while it is linked and held, no acquirer can lease the slot. Once it is unlinked, one
    // may create a new lock and take the empty slot; the rmdir then fails and the slot is theirs.
    let root: Dir = try Dir.open(paths.root)
    for name in try root.names() where name != "lock" { try root.removeTree(name) }
    try root.remove("lock")
    afterUnlinkingLock(paths)
    let parent: Dir = try Dir.open(paths.root.removingLastComponent())
    if unlinkat(parent.fd.rawValue, paths.root.lastComponent!.string, AT_REMOVEDIR) != 0 && errno != ENOTEMPTY {
      throw Errno(rawValue: errno)
    }
  }

  /// Entries of `<common>/worktrees` whose `gitdir` file names `tree/.git`, as `ensureTree` checks.
  private static func registrations(of tree: FilePath, in common: FilePath) -> [String] {
    guard let admin: Dir = try? Dir.open(common.appending("worktrees")), let ids: [String] = try? admin.names() else {
      return []
    }
    return ids.filter { (id: String) -> Bool in
      guard let entry: Dir = try? admin.descend(FilePath(id), create: false),
        let link: [UInt8] = try? readAll(entry.openFile("gitdir"), limit: Int(PATH_MAX) + 1)
      else { return false }
      var named: String = String(decoding: link, as: UTF8.self)
      while named.last == "\n" { named.removeLast() }
      return realPath(FilePath(named)) == tree.appending(".git")
    }
  }

  private static func lastUsed(_ paths: SlotPaths) -> Int {
    ((try? LastUse.read(from: paths.last)) ?? nil)?.usedAt ?? 0
  }
}
