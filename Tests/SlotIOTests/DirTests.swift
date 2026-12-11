import Darwin
import SystemPackage
import Testing
@testable import SlotIO

@Test func descendReplacesSymlinkAncestorInsteadOfFollowing() throws {
  let t = try TempDir(); let outside = try TempDir()
  try t.symlink("a", to: outside.path.string)  // slot/a -> outside
  let root = try Dir.open(t.path)
  let a = try root.descend("a", create: true)
  let src = try t.file("src.txt", "hi")
  try a.replaceFile("x.swift", from: src, executable: false)
  #expect(try outside.list().isEmpty)
  #expect(try root.entry("a") == .directory)
  #expect(try a.entry("x.swift") == .file(size: 2, executable: false))
}

@Test func descendWithoutCreateRefusesSymlink() throws {
  let t = try TempDir(); let outside = try TempDir()
  try t.symlink("a", to: outside.path.string)
  let root = try Dir.open(t.path)
  #expect(throws: Errno.notDirectory) { _ = try root.descend("a", create: false) }
  #expect(throws: Errno.invalidArgument) { _ = try root.descend("../x", create: true) }
  #expect(try root.entry("a") == .symlink)
}

@Test func replaceFileOverDirectoryRemovesIt() throws {
  let t = try TempDir()
  let root = try Dir.open(t.path)
  let g = try root.descend("g/h", create: true)
  let src = try t.file("src.txt", "abc")
  _ = try t.file(".g.slot-tmp", "input")  // the old fixed temp name, here a legitimate entry
  try g.replaceFile("inner.txt", from: src, executable: false)
  try root.replaceFile("g", from: src, executable: true)
  #expect(try root.entry("g") == .file(size: 3, executable: true))
  #expect(try root.names().sorted() == [".g.slot-tmp", "g", "src.txt"])
  try root.setExecutable("g", false)
  #expect(try root.entry("g") == .file(size: 3, executable: false))
}

@Test func removeTreeDoesNotFollowSymlinks() throws {
  let t = try TempDir(); let outside = try TempDir()
  _ = try outside.file("keep.txt", "keep")
  let root = try Dir.open(t.path)
  let d = try root.descend("d", create: true)
  try d.replaceSymlink("link", target: outside.path.string)
  #expect(try d.readLink("link") == outside.path.string)
  try root.removeTree("d")
  #expect(try root.entry("d") == nil)
  #expect(try outside.list() == ["keep.txt"])
}

@Test func sameBytesDetectsSameSizeEdit() throws {
  let t = try TempDir()
  let a = try t.file("a", "abcd"), b = try t.file("b", "abce")
  #expect(try FileCompare.sameBytes(a, b) == false)
  let big = String(repeating: "x", count: 200 * 1024)
  let c = try t.file("c", big), d = try t.file("d", big)
  #expect(try FileCompare.sameBytes(c, d))
  let e = try t.file("e", big + "y")
  #expect(try FileCompare.sameBytes(c, e) == false)
}

@Test func openFileRefusesFIFOWithoutBlocking() throws {
  let t = try TempDir()
  #expect(mkfifo(t.path.appending("p").string, 0o600) == 0)
  #expect(throws: Errno.invalidArgument) { _ = try Dir.open(t.path).openFile("p") }
}

@Test func replaceFileReplacesSymlinkInsteadOfWritingThroughIt() throws {
  let t = try TempDir(); let outside = try TempDir()
  _ = try outside.file("target", "keep")
  try t.symlink("x", to: outside.path.appending("target").string)
  let src = try t.file("src", "new")
  try Dir.open(t.path).replaceFile("x", from: src, executable: false)
  #expect(try Dir.open(t.path).entry("x") == .file(size: 3, executable: false))
  #expect(try Dir.open(outside.path).entry("target") == .file(size: 4, executable: false))
}

@Test func setExecutableOnSymlinkLeavesTargetMode() throws {
  let t = try TempDir(); let outside = try TempDir()
  _ = try outside.file("target", "keep")
  try t.symlink("x", to: outside.path.appending("target").string)
  try Dir.open(t.path).setExecutable("x", true)
  #expect(try Dir.open(outside.path).entry("target") == .file(size: 4, executable: false))
}

@Test func openFileRefusesSymlink() throws {
  let t = try TempDir()
  _ = try t.file("target", "x")
  try t.symlink("x", to: "target")
  #expect(throws: Errno.tooManySymbolicLinkLevels) { _ = try Dir.open(t.path).openFile("x") }
}

@Test func replacingAMaximumLengthNameWorks() throws {
  let t = try TempDir()
  let root = try Dir.open(t.path)
  let src = try t.file("src.txt", "abc")
  let long: String = String(repeating: "a", count: 255)
  try root.replaceFile(long, from: src, executable: false)
  try root.replaceFile(long, from: src, executable: true)
  #expect(try root.entry(long) == .file(size: 3, executable: true))
  try root.replaceSymlink(long, target: "x")
  #expect(try root.readLink(long) == "x")
}
