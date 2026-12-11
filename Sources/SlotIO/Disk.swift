import Darwin
import SlotCore
import SystemPackage

public enum Disk {
  /// Bytes allocated to `path` and everything below it, without following symlinks; 0 when it does not exist.
  /// Entries that vanish mid-walk (a build is deleting them) are skipped.
  static func allocatedBytes(_ path: FilePath) throws -> Int64 {
    guard let name: String = path.lastComponent?.string else { throw Errno.invalidArgument }
    return try allocated(name, in: Dir.open(path.removingLastComponent()))
  }

  private static func allocated(_ name: String, in dir: borrowing Dir) throws -> Int64 {
    var st: stat = stat()
    if fstatat(dir.fd.rawValue, name, &st, AT_SYMLINK_NOFOLLOW) != 0 {
      if errno == ENOENT { return 0 }
      throw Errno(rawValue: errno)
    }
    var total: Int64 = Int64(st.st_blocks) * 512
    guard st.st_mode & S_IFMT == S_IFDIR else { return total }
    let sub: Dir
    do {
      sub = try dir.descend(FilePath(name), create: false)
    } catch .noSuchFileOrDirectory, .notDirectory {
      return total
    }
    for child in try sub.names() { total += try allocated(child, in: sub) }
    return total
  }

  /// `enforce`, skipped while `<cacheRoot>/<repoKey>/.last-enforce` is under 10 minutes old (a future mtime counts
  /// as stale, so a clock step back cannot suppress it): one pass walks every slot
  /// (about 0.5 s for three 170 MiB slots in a release build), too slow to add to every `roost run`.
  public static func enforceAfterRun(layout: SlotLayout, config: Config) async {
    await enforceAfterRun(layout: layout, config: config, now: Int(time(nil)))
  }

  static func enforceAfterRun(
    layout: SlotLayout, config: Config, now: Int, derivedDataRoot: FilePath = DerivedData.defaultRoot,
    capBytes: Int64? = nil
  ) async {
    let stamp: String = ".last-enforce"
    guard let repo: Dir = try? Dir.open(layout.repoRoot) else { return }
    var st: stat = stat()
    if fstatat(repo.fd.rawValue, stamp, &st, AT_SYMLINK_NOFOLLOW) == 0, (0..<600).contains(now - st.st_mtimespec.tv_sec) {
      return
    }
    await enforce(layout: layout, config: config, derivedDataRoot: derivedDataRoot, capBytes: capBytes)
    let fd: CInt = openat(repo.fd.rawValue, stamp, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return }
    _ = futimens(fd, nil)
    _ = Darwin.close(fd)
  }

  /// `roost run`'s check after each build: while the slots exceed `maxTotalGiB`, removes idle slots, least
  /// recently used first. Failures are ignored so cleanup never changes the build's exit status.
  static func enforce(
    layout: SlotLayout, config: Config, derivedDataRoot: FilePath = DerivedData.defaultRoot, capBytes: Int64? = nil
  ) async {
    _ = try? await GC.collect(
      layout: layout, config: config, now: Int(time(nil)), dryRun: false, derivedDataRoot: derivedDataRoot,
      capBytes: capBytes, capOnly: true)
  }
}
