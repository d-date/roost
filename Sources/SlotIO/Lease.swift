import Darwin
import SystemPackage

/// An exclusive `flock` on `<slot>/lock`, released when the lease is destroyed.
struct SlotLease: ~Copyable {
  let slot: SlotPaths
  private let fd: CInt

  /// Nil when another open file description holds the lock, or when the slot was removed (by `gc`) after the
  /// caller found it: a lock on a removed `lock` file would not exclude a holder of the new one.
  /// The descriptor is close-on-exec so build processes never inherit the lock.
  /// `afterOpen` runs between opening and locking; tests use it to replace the lock file in that window.
  init?(tryLocking slot: SlotPaths, afterOpen: () -> Void = {}) throws(Errno) {
    let root: Dir
    do {
      root = try slot.openRoot()
    } catch .noSuchFileOrDirectory {
      return nil
    }
    let fd: CInt = openat(root.fd.rawValue, "lock", O_RDONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    if fd < 0 {
      if errno == ENOENT { return nil }
      throw Errno(rawValue: errno)
    }
    afterOpen()
    if flock(fd, LOCK_EX | LOCK_NB) != 0 {
      let error: Int32 = errno
      _ = Darwin.close(fd)
      if error == EWOULDBLOCK { return nil }
      throw Errno(rawValue: error)
    }
    var held: stat = stat()
    var current: stat = stat()
    guard fstat(fd, &held) == 0, fstatat(root.fd.rawValue, "lock", &current, AT_SYMLINK_NOFOLLOW) == 0,
      held.st_dev == current.st_dev, held.st_ino == current.st_ino
    else {
      _ = Darwin.close(fd)
      return nil
    }
    self.slot = slot
    self.fd = fd
  }

  deinit { _ = Darwin.close(fd) }
}

enum BusyState: Equatable {
  case free
  case busy(OwnerRecord?)
}

/// Rule (b) of the slot lease: whether a slot whose lock we hold is still in use by a build.
enum Busy {
  /// The caller must hold the slot's lock.
  static func check(_ slot: SlotPaths) -> BusyState {
    // A clean release deletes owner.json, so absent means no build was left behind.
    // ponytail: an unreadable owner.json is treated as absent; writes are atomic, so only a foreign edit gets here.
    guard let record: OwnerRecord = (try? OwnerRecord.read(from: slot.owner)) ?? nil else { return .free }
    if record.escaped { return scanCwd(slot, record: record, killStopped: false) }
    if let group: ProcessIdentity = record.group {
      // A SIGKILLed `roost run` never marked escaped descendants, so look for them before freeing.
      guard groupIsAlive(group) else { return scanCwd(slot, record: record, killStopped: false) }
      if !record.runner.isAlive && group.isStopped {
        // `roost run` died between spawn and SIGCONT, or after the build was stopped: the group is reclaimed,
        // but a descendant that left it before the stop may still work in the slot.
        _ = kill(-group.pid, SIGKILL)
        return waitForGroupToEnd(group) ? scanCwd(slot, record: record, killStopped: false) : .busy(record)
      }
      return .busy(record)
    }
    if record.runner.isAlive { return .busy(record) }
    return scanCwd(slot, record: record, killStopped: true)
  }

  /// A group is alive while the leader passes the identity check or, after the leader exited, while any
  /// member remains (the kernel keeps a pid unused while it is a live pgid). A different process now
  /// holding the leader's pid means the group is gone.
  static func groupIsAlive(_ group: ProcessIdentity) -> Bool {
    if group.isAlive { return true }
    if let current: ProcessIdentity = ProcessIdentity.of(group.pid), current != group { return false }
    return ProcessProbe.groupHasMembers(group.pid)
  }

  /// Waits up to 5 s.
  static func waitForGroupToEnd(_ group: ProcessIdentity) -> Bool {
    for _ in 0..<100 {
      if !groupIsAlive(group) { return true }
      usleep(50_000)
    }
    return !groupIsAlive(group)
  }

  /// SIGTERM (and SIGCONT) to what is left of the group, SIGKILL after 5 s, then waits until it is empty.
  /// Live processes other than this one whose cwd is under `tree` (resolved).
  static func processes(under tree: FilePath) -> [pid_t] {
    ProcessProbe.pids(withCwdUnder: tree.string).filter { (pid: pid_t) -> Bool in
      pid != getpid() && ProcessIdentity.of(pid)?.isAlive == true
    }
  }

  static func terminate(_ group: ProcessIdentity) {
    guard groupIsAlive(group) else { return }
    _ = kill(-group.pid, SIGTERM)
    // A stopped group (Ctrl-Z, or `roost run` failing before SIGCONT) only acts on SIGTERM once continued.
    _ = kill(-group.pid, SIGCONT)
    if waitForGroupToEnd(group) { return }
    while groupIsAlive(group) {
      _ = kill(-group.pid, SIGKILL)
      usleep(50_000)
    }
  }

  /// Covers `roost run` dying before it recorded its child: stopped processes under the tree never ran
  /// and are killed; any running one keeps the slot busy. With `killStopped` false (processes that escaped
  /// a finished build or a recorded group that is gone), every live one keeps the slot busy and none is
  /// signalled. The calling process never counts, so its own cwd cannot pin a slot.
  /// A `tree` that is not a real directory holds no build, and following a symlink would scan elsewhere.
  private static func scanCwd(_ slot: SlotPaths, record: OwnerRecord?, killStopped: Bool) -> BusyState {
    guard (try? Dir.open(slot.root).entry("tree")) == .directory else { return .free }
    var busy: Bool = false
    for pid in processes(under: realPath(slot.root).appending("tree")) {
      guard let id: ProcessIdentity = ProcessIdentity.of(pid) else { continue }
      if killStopped && id.isStopped {
        _ = kill(pid, SIGKILL)
      } else {
        busy = true
      }
    }
    return busy ? .busy(record) : .free
  }
}
