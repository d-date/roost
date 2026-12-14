import Darwin
import SystemPackage
@testable import SlotIO

final class TempDir {
  let path: FilePath

  init() throws {
    let base: String = getenv("TMPDIR").map { String(cString: $0) } ?? "/tmp"
    var template: [CChar] = Array(FilePath(base).appending("slot-test-XXXXXX").string.utf8CString)
    guard mkdtemp(&template) != nil else { throw Errno(rawValue: errno) }
    path = FilePath(platformString: template)
  }

  /// Creates `name` with `contents` and returns a read-only descriptor for it.
  func file(_ name: String, _ contents: String) throws -> FileDescriptor {
    let p: FilePath = path.appending(name)
    let w: FileDescriptor = try FileDescriptor.open(
      p, .writeOnly, options: [.create, .exclusiveCreate], permissions: [.ownerReadWrite])
    try w.closeAfter { _ = try w.writeAll(contents.utf8) }
    return try FileDescriptor.open(p, .readOnly)
  }

  func symlink(_ name: String, to target: String) throws {
    try Dir.open(path).replaceSymlink(name, target: target)
  }

  func list() throws -> [String] {
    try Dir.open(path).names()
  }

  deinit {
    guard let last: String = path.lastComponent?.string
    else { return }
    try? Dir.open(path.removingLastComponent()).removeTree(last)
  }
}
