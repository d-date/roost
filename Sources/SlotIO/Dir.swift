import Darwin
import SystemPackage

enum EntryType: Equatable {
  case file(size: Int64, executable: Bool)
  case symlink
  case directory
  case other
}

/// A directory handle whose operations never follow symlinks, so nothing done
/// through it can reach outside the directory it was opened on.
/// Names passed to its methods must be single path components.
struct Dir: ~Copyable {
  let fd: FileDescriptor

  private init(fd: CInt) { self.fd = FileDescriptor(rawValue: fd) }

  deinit { _ = Darwin.close(fd.rawValue) }

  static func open(_ path: FilePath) throws(Errno) -> Dir {
    let fd: CInt = try check(
      path.withPlatformString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) })
    return Dir(fd: fd)
  }

  func descend(_ relative: FilePath, create: Bool) throws(Errno) -> Dir {
    if relative.isAbsolute { throw Errno.invalidArgument }
    var current: Dir = Dir(fd: try check(openat(fd.rawValue, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)))
    for component in relative.components {
      guard component.kind == .regular else { throw Errno.invalidArgument }
      current = try current.child(component.string, create: create)
    }
    return current
  }

  private func child(_ name: String, create: Bool) throws(Errno) -> Dir {
    let flags: CInt = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    let first: CInt = openat(fd.rawValue, name, flags)
    if first >= 0 { return Dir(fd: first) }
    let error: Errno = Errno(rawValue: errno)
    switch error {
    case .noSuchFileOrDirectory where create:
      break
    case .tooManySymbolicLinkLevels, .notDirectory:
      guard create else { throw Errno.notDirectory }
      try check(unlinkat(fd.rawValue, name, 0))
    default:
      throw error
    }
    try check(mkdirat(fd.rawValue, name, 0o755))
    return Dir(fd: try check(openat(fd.rawValue, name, flags)))
  }

  func entry(_ name: String) throws(Errno) -> EntryType? {
    try validate(name)
    let stat: Stat
    do {
      stat = try Stat(FilePath(name), relativeTo: fd, flags: .symlinkNoFollow)
    } catch .noSuchFileOrDirectory {
      return nil
    }
    switch stat.type {
    case .regular: return .file(size: stat.size, executable: stat.permissions.contains(.ownerExecute))
    case .symbolicLink: return .symlink
    case .directory: return .directory
    default: return .other
    }
  }

  /// Opens the regular file `name` read-only; the caller owns the returned descriptor. Non-blocking, so a
  /// FIFO swapped in after `entry` cannot hang the open; anything but a regular file throws `invalidArgument`.
  func openFile(_ name: String) throws(Errno) -> FileDescriptor {
    try validate(name)
    let file: CInt = try check(openat(fd.rawValue, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC))
    var st: stat = stat()
    guard fstat(file, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
      _ = Darwin.close(file)
      throw Errno.invalidArgument
    }
    return FileDescriptor(rawValue: file)
  }

  /// Atomically replaces `name` with a copy of `source` (read from offset 0).
  func replaceFile(_ name: String, from source: borrowing FileDescriptor, executable: Bool) throws(Errno) {
    try clearDirectory(name)
    var tmp: String = ""
    let out: CInt = try createUnique(name, as: &tmp) { (t: String) -> CInt in
      openat(fd.rawValue, t, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, executable ? 0o755 : 0o644)
    }
    do {
      defer { _ = Darwin.close(out) }
      // The umask may have narrowed the creation mode.
      try check(fchmod(out, executable ? 0o755 : 0o644))
      try copy(from: source.rawValue, to: out)
      try check(renameat(fd.rawValue, tmp, fd.rawValue, name))
    } catch {
      _ = unlinkat(fd.rawValue, tmp, 0)
      throw error
    }
  }

  /// Replaces `name` with `bytes`: temp file, fsync, rename. Mode 0600.
  func writeAtomically(_ name: String, bytes: [UInt8]) throws(Errno) {
    try validate(name)
    let tmp: String = ".\(name).tmp"
    let out: CInt = try check(openat(fd.rawValue, tmp, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600))
    do throws(Errno) {
      defer { _ = Darwin.close(out) }
      let failure: Int32 = bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Int32 in
        var written: Int = 0
        while written < buffer.count {
          let w: Int = write(out, buffer.baseAddress! + written, buffer.count - written)
          if w < 0 { if errno == EINTR { continue }; return errno }
          written += w
        }
        return 0
      }
      if failure != 0 { throw Errno(rawValue: failure) }
      try check(fsync(out))
      try check(renameat(fd.rawValue, tmp, fd.rawValue, name))
    } catch {
      _ = unlinkat(fd.rawValue, tmp, 0)
      throw error
    }
  }

  func replaceSymlink(_ name: String, target: String) throws(Errno) {
    try clearDirectory(name)
    var tmp: String = ""
    _ = try createUnique(name, as: &tmp) { (t: String) -> CInt in symlinkat(target, fd.rawValue, t) }
    do {
      try check(renameat(fd.rawValue, tmp, fd.rawValue, name))
    } catch {
      _ = unlinkat(fd.rawValue, tmp, 0)
      throw error
    }
  }

  func readLink(_ name: String) throws(Errno) -> String {
    try validate(name)
    let capacity: Int = Int(PATH_MAX)
    return try withUnsafeTemporaryAllocation(of: CChar.self, capacity: capacity) { buffer throws(Errno) -> String in
      let count: Int = readlinkat(fd.rawValue, name, buffer.baseAddress!, capacity)
      if count < 0 { throw Errno(rawValue: errno) }
      return String(decoding: UnsafeRawBufferPointer(rebasing: UnsafeRawBufferPointer(buffer)[..<count]), as: UTF8.self)
    }
  }

  func setExecutable(_ name: String, _ on: Bool) throws(Errno) {
    try validate(name)
    try check(fchmodat(fd.rawValue, name, on ? 0o755 : 0o644, AT_SYMLINK_NOFOLLOW))
  }

  /// Removes a file or symlink.
  func remove(_ name: String) throws(Errno) {
    try validate(name)
    try check(unlinkat(fd.rawValue, name, 0))
  }

  /// Removes `name` and, if it is a directory, everything below it, without following symlinks.
  /// A directory on another device (a mount point) throws `improperLink` (EXDEV) instead of being emptied.
  func removeTree(_ name: String) throws(Errno) {
    guard try entry(name) == .directory else { return try remove(name) }
    let sub: Dir = try descend(FilePath(name), create: false)
    // ponytail: untested; a test needs a mounted volume inside the tree.
    var here: stat = stat()
    var there: stat = stat()
    try check(fstat(fd.rawValue, &here))
    try check(fstat(sub.fd.rawValue, &there))
    if here.st_dev != there.st_dev { throw Errno.improperLink }
    for child in try sub.names() { try sub.removeTree(child) }
    try check(unlinkat(fd.rawValue, name, AT_REMOVEDIR))
  }

  /// Entry names in this directory, excluding `.` and `..`.
  func names() throws(Errno) -> [String] {
    let copy: CInt = try check(openat(fd.rawValue, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC))
    guard let stream: UnsafeMutablePointer<DIR> = fdopendir(copy) else {
      let error: Errno = Errno(rawValue: errno)
      _ = Darwin.close(copy)
      throw error
    }
    defer { closedir(stream) }
    var result: [String] = []
    while let ent: UnsafeMutablePointer<dirent> = readdir(stream) {
      let name: String = withUnsafeBytes(of: &ent.pointee.d_name) { (raw: UnsafeRawBufferPointer) -> String in
        String(decoding: raw.prefix(Int(ent.pointee.d_namlen)), as: UTF8.self)
      }
      if name != "." && name != ".." { result.append(name) }
    }
    return result
  }

  /// Removes `name` if it is a directory, so a rename can replace it.
  private func clearDirectory(_ name: String) throws(Errno) {
    if try entry(name) == .directory { try removeTree(name) }
  }

  /// Runs `create` (an exclusive create) on a fresh random temp name in this directory until it does not fail
  /// with EEXIST, so an existing entry is never reused or removed. Sets `tmp` to the name created.
  private func createUnique(_ name: String, as tmp: inout String, _ create: (String) -> CInt) throws(Errno) -> CInt {
    try validate(name)
    while true {
      // Independent of `name`, so a 255-byte name still leaves room within NAME_MAX.
      tmp = ".slot-tmp-\(String(UInt64.random(in: 0...UInt64.max), radix: 16))"
      let result: CInt = create(tmp)
      if result >= 0 { return result }
      if errno != EEXIST { throw Errno(rawValue: errno) }
    }
  }

  private func copy(from source: CInt, to out: CInt) throws(Errno) {
    try withUnsafeTemporaryAllocation(byteCount: 64 * 1024, alignment: 16) { buffer throws(Errno) in
      var offset: off_t = 0
      while true {
        let n: Int = pread(source, buffer.baseAddress, buffer.count, offset)
        if n < 0 { if errno == EINTR { continue }; throw Errno(rawValue: errno) }
        if n == 0 { return }
        var written: Int = 0
        while written < n {
          let w: Int = write(out, buffer.baseAddress! + written, n - written)
          if w < 0 { if errno == EINTR { continue }; throw Errno(rawValue: errno) }
          written += w
        }
        offset += off_t(n)
      }
    }
  }
}

private func validate(_ name: String) throws(Errno) {
  if name.isEmpty || name == "." || name == ".." || name.contains("/") { throw Errno.invalidArgument }
}

@discardableResult
func check(_ result: CInt) throws(Errno) -> CInt {
  if result < 0 { throw Errno(rawValue: errno) }
  return result
}
