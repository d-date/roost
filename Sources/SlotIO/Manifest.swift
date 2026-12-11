import SystemPackage

/// The set of slot paths the last mirror wrote, stored NUL-separated and sorted.
enum Manifest {
  /// A missing manifest reads as empty.
  static func read(_ path: FilePath) throws -> Set<String> {
    let dir: Dir = try Dir.open(path.removingLastComponent())
    let fd: FileDescriptor
    do {
      fd = try dir.openFile(path.lastComponent!.string)
    } catch .noSuchFileOrDirectory {
      return []
    }
    let bytes: [UInt8] = try readAll(fd, limit: 64 << 20)
    let names: [String] = bytes.split(separator: 0).map { (name: ArraySlice<UInt8>) -> String in
      String(decoding: name, as: UTF8.self)
    }
    return Set(names)
  }

  /// Replaces the manifest atomically (temp + fsync + rename).
  static func write(_ paths: Set<String>, to path: FilePath) throws {
    var bytes: [UInt8] = []
    for p in paths.sorted() { bytes += p.utf8; bytes.append(0) }
    try Dir.open(path.removingLastComponent()).writeAtomically(path.lastComponent!.string, bytes: bytes)
  }
}
