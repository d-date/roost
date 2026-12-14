import Darwin
import SystemPackage
import Testing
@testable import SlotIO

private struct Fixture {
  let source: TempDir = try! TempDir()
  let slot: TempDir = try! TempDir()
  let state: TempDir = try! TempDir()
  var manifest: FilePath { state.path.appending("manifest") }

  func sync(
    _ inputs: [String], tracked: Set<String> = [], readHook: (String) throws -> Void = { (_: String) in }
  ) throws -> MirrorStats {
    try Mirror.sync(
      sourceRoot: source.path, slotTree: slot.path, inputs: inputs, trackedAtSlotHead: tracked,
      manifest: manifest, readHook: readHook)
  }
}

private struct Injected: Error {}

/// Writes `contents` at repo-relative `rel` under `root`, creating parent directories.
private func put(_ root: TempDir, _ rel: String, _ contents: String, executable: Bool = false) throws {
  let path: FilePath = root.path.appending(rel)
  if let parent: String = rel.split(separator: "/").dropLast().joined(separator: "/").nilIfEmpty {
    _ = try Dir.open(root.path).descend(FilePath(parent), create: true)
  }
  let fd: FileDescriptor = try FileDescriptor.open(
    path, .writeOnly, options: [.create, .truncate],
    permissions: executable ? [.ownerReadWriteExecute] : [.ownerReadWrite])
  try fd.closeAfter { _ = try fd.writeAll(contents.utf8) }
  try check(chmod(path.string, executable ? 0o755 : 0o644))
}

private func read(_ root: TempDir, _ rel: String) throws -> String {
  let fd: FileDescriptor = try FileDescriptor.open(root.path.appending(rel), .readOnly)
  return try fd.closeAfter {
    var bytes: [UInt8] = []
    var chunk: [UInt8] = [UInt8](repeating: 0, count: 4096)
    while true {
      let n: Int = try chunk.withUnsafeMutableBytes { (buf: UnsafeMutableRawBufferPointer) in try fd.read(into: buf) }
      if n == 0 { break }
      bytes += chunk[..<n]
    }
    return String(decoding: bytes, as: UTF8.self)
  }
}

private func lstatOf(_ root: TempDir, _ rel: String) -> Darwin.stat? {
  var st: Darwin.stat = Darwin.stat()
  return lstat(root.path.appending(rel).string, &st) == 0 ? st : nil
}

private func check(_ result: CInt) throws {
  if result != 0 { throw Errno(rawValue: errno) }
}

extension String {
  fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
}

@Test func unchangedFileKeepsInodeAndMtime() throws {
  let f = Fixture()
  try put(f.source, "d/a.swift", "same")
  try put(f.slot, "d/a.swift", "same")
  let before = try #require(lstatOf(f.slot, "d/a.swift"))
  let stats = try f.sync(["d/a.swift"])
  let after = try #require(lstatOf(f.slot, "d/a.swift"))
  #expect(after.st_ino == before.st_ino)
  #expect(after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec)
  #expect(after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec)
  #expect(stats == MirrorStats(written: 0, unchanged: 1, deleted: 0, modeChanged: 0))
}

@Test func sameSizeEditIsWrittenWithFreshMtime() throws {
  let f = Fixture()
  try put(f.source, "a.swift", "abce")
  try put(f.slot, "a.swift", "abcd")
  let y2001: timespec = timespec(tv_sec: 978_307_200, tv_nsec: 0)
  let times: [timespec] = [y2001, y2001]
  try check(utimensat(AT_FDCWD, f.slot.path.appending("a.swift").string, times, AT_SYMLINK_NOFOLLOW))
  let stats = try f.sync(["a.swift"])
  #expect(try read(f.slot, "a.swift") == "abce")
  #expect(try #require(lstatOf(f.slot, "a.swift")).st_mtimespec.tv_sec > y2001.tv_sec)
  #expect(stats.written == 1)
}

@Test func deletedUnstagedInputIsRemoved() throws {
  let f = Fixture()
  try put(f.slot, "gone/x.swift", "old")
  let stats = try f.sync(["gone/x.swift"], tracked: ["gone/x.swift"])
  #expect(lstatOf(f.slot, "gone/x.swift") == nil)
  #expect(stats.deleted == 1)
  #expect(try Manifest.read(f.manifest).isEmpty)
}

@Test func pathInOldManifestNotInInputsIsRemoved() throws {
  let f = Fixture()
  try put(f.source, "keep.swift", "k")
  try put(f.slot, "untracked/new.swift", "n")
  try Manifest.write(["untracked/new.swift", "never-existed"], to: f.manifest)
  let stats = try f.sync(["keep.swift"])
  #expect(lstatOf(f.slot, "untracked/new.swift") == nil)
  #expect(stats == MirrorStats(written: 1, unchanged: 0, deleted: 1, modeChanged: 0))
  #expect(try Manifest.read(f.manifest) == ["keep.swift"])
}

@Test func ignoredSlotFilesAreKept() throws {
  let f = Fixture()
  try put(f.source, "a.swift", "a")
  try put(f.slot, ".build/x", "output")
  try Manifest.write(["old.swift"], to: f.manifest)
  _ = try f.sync(["a.swift"], tracked: ["a.swift", "b.swift"])
  #expect(try read(f.slot, ".build/x") == "output")
}

@Test func symlinkTargetChangeIsMirrored() throws {
  let f = Fixture()
  try f.source.symlink("link", to: "new-target")
  try f.slot.symlink("link", to: "old-target")
  try f.source.symlink("same", to: "t")
  try f.slot.symlink("same", to: "t")
  let stats = try f.sync(["link", "same"])
  #expect(try Dir.open(f.slot.path).readLink("link") == "new-target")
  #expect(stats == MirrorStats(written: 1, unchanged: 1, deleted: 0, modeChanged: 0))
}

@Test func execBitOnlyChangeUsesChmod() throws {
  let f = Fixture()
  try put(f.source, "run.sh", "#!/bin/sh", executable: true)
  try put(f.slot, "run.sh", "#!/bin/sh")
  let before = try #require(lstatOf(f.slot, "run.sh"))
  let stats = try f.sync(["run.sh"])
  let after = try #require(lstatOf(f.slot, "run.sh"))
  #expect(stats == MirrorStats(written: 0, unchanged: 0, deleted: 0, modeChanged: 1))
  #expect(after.st_ino == before.st_ino)
  #expect(after.st_mode & 0o100 != 0)
}

@Test func interruptedSyncLeavesUnionManifest() throws {
  let f = Fixture()
  try put(f.source, "a", "a")
  try put(f.source, "b", "b")
  try Manifest.write(["old"], to: f.manifest)
  #expect(throws: Injected.self) {
    _ = try f.sync(["a", "b"]) { (path: String) in if path == "b" { throw Injected() } }
  }
  #expect(try read(f.slot, "a") == "a")
  #expect(try Manifest.read(f.manifest) == ["old", "a", "b"])
}

@Test func fileNamesWithSpacesNewlinesNonASCII() throws {
  let f = Fixture()
  let name: String = "a b/ä\nc.swift"
  try put(f.source, name, "x")
  #expect(try f.sync([name]).written == 1)
  #expect(try read(f.slot, name) == "x")
  #expect(try Manifest.read(f.manifest) == [name])
  #expect(try f.sync([name]).unchanged == 1)
}

@Test func fileReplacedByDirectoryOfSameNameSurvivesDeletion() throws {
  let f = Fixture()
  try put(f.source, "a/b", "new")
  try put(f.slot, "a", "old file")
  try Manifest.write(["a"], to: f.manifest)
  let stats = try f.sync(["a/b"], tracked: ["a"])
  #expect(try read(f.slot, "a/b") == "new")
  // The old file goes before the copy; the directory that replaces it stays.
  #expect(stats.deleted == 1)
}

@Test func inputThatBecameSpecialFileIsRemovedFromSlot() throws {
  let f = Fixture()
  try put(f.source, "x", "x")
  _ = try f.sync(["x"], tracked: ["x"])
  #expect(try read(f.slot, "x") == "x")
  try Dir.open(f.source.path).remove("x")
  try check(mkfifo(f.source.path.appending("x").string, 0o600))
  let stats = try f.sync(["x"], tracked: ["x"])
  #expect(lstatOf(f.slot, "x") == nil)
  #expect(stats.deleted == 1)
}

@Test func staleManifestPathUnderSymlinkedSlotDirectoryLeavesOutsideAlone() throws {
  let f = Fixture()
  let outside: TempDir = try TempDir()
  try put(outside, "f", "outside")
  try f.slot.symlink("d", to: outside.path.string)
  try Manifest.write(["d/f"], to: f.manifest)
  _ = try f.sync([])
  #expect(try read(outside, "f") == "outside")
}

@Test func inputNamedLikeATempFileSurvivesReplacingItsNeighbour() throws {
  let f: Fixture = Fixture()
  try put(f.source, ".a.slot-tmp", "input")
  try put(f.source, "a", "one")
  _ = try f.sync([".a.slot-tmp", "a"])
  try put(f.source, "a", "two")
  _ = try f.sync([".a.slot-tmp", "a"])
  #expect(try read(f.slot, ".a.slot-tmp") == "input")
  #expect(try read(f.slot, "a") == "two")
  try Dir.open(f.slot.path).replaceSymlink("l", target: "x")
  _ = try f.slot.file(".l.slot-tmp", "also input")
  try Dir.open(f.slot.path).replaceSymlink("l", target: "y")
  #expect(try read(f.slot, ".l.slot-tmp") == "also input")
  #expect(try f.slot.list().sorted() == [".a.slot-tmp", ".l.slot-tmp", "a", "l"])
}

@Test func relativeSymlinkLeavingSourceGetsAbsoluteTarget() throws {
  let f = Fixture()
  try put(f.source, "sub/x", "x")
  try Dir.open(f.source.path).descend(FilePath("sub"), create: false).replaceSymlink("up", target: "../../shared")
  try f.source.symlink("in", to: "sub/x")
  #expect(try f.sync(["sub/x", "sub/up", "in"]).written == 3)
  let outside: String = realPath(f.source.path).removingLastComponent().appending("shared").string
  #expect(try Dir.open(f.slot.path).descend(FilePath("sub"), create: false).readLink("up") == outside)
  #expect(try Dir.open(f.slot.path).readLink("in") == "sub/x")
  #expect(try f.sync(["sub/x", "sub/up", "in"]).unchanged == 3)
}

@Test func nestedRepositoryMarkerInManifestIsSkippedByCleanup() throws {
  let f = Fixture()
  try put(f.source, "a", "a")
  try put(f.slot, "nested/x", "kept")
  try Manifest.write(["nested/"], to: f.manifest)
  let stats = try f.sync(["a"])
  #expect(try read(f.slot, "nested/x") == "kept")
  #expect(stats.deleted == 0)
}

/// `../../<source name>/f` climbs above the source and comes back in by the source's own name, which the slot's
/// tree does not share: the slot gets the target relative to the link instead.
@Test func relativeSymlinkReenteringSourceByNameGetsTargetBelowTheRoot() throws {
  let f = Fixture()
  try put(f.source, "f.txt", "hi")
  let name: String = realPath(f.source.path).lastComponent!.string
  let sub: Dir = try Dir.open(f.source.path).descend(FilePath("sub"), create: true)
  try sub.replaceSymlink("reenter", target: "../../\(name)/f.txt")
  try sub.replaceSymlink("root", target: "../../\(name)")
  try sub.replaceSymlink("plain", target: "../f.txt")
  let inputs: [String] = ["f.txt", "sub/reenter", "sub/root", "sub/plain"]
  #expect(try f.sync(inputs).written == 4)
  let slotSub: Dir = try Dir.open(f.slot.path).descend(FilePath("sub"), create: false)
  #expect(try slotSub.readLink("reenter") == "../f.txt")
  #expect(try slotSub.readLink("root") == "..")
  #expect(try slotSub.readLink("plain") == "../f.txt")
  #expect(try f.sync(inputs).unchanged == 4)
}

/// `in -> out/back/f.txt` has no `..`, but `out` leaves the source and `back` (outside) points at the source root:
/// copied verbatim, the slot's `in` would read the live source through the rewritten absolute `out`.
@Test func relativeSymlinkReenteringSourceThroughOutsideLinkGetsTargetBelowTheRoot() throws {
  let f = Fixture()
  let outside: TempDir = try TempDir()
  try put(f.source, "f.txt", "hi")
  try outside.symlink("back", to: realPath(f.source.path).string)
  try f.source.symlink("out", to: "../" + outside.path.lastComponent!.string)
  try f.source.symlink("in", to: "out/back/f.txt")
  let inputs: [String] = ["f.txt", "out", "in"]
  #expect(try f.sync(inputs).written == 3)
  #expect(try Dir.open(f.slot.path).readLink("out") == realPath(outside.path).string)
  #expect(try Dir.open(f.slot.path).readLink("in") == "f.txt")
  #expect(try f.sync(inputs).unchanged == 3)
}

/// On a case-insensitive volume, `Foo.swift` and `foo.swift` are one file: removing the old spelling after the new
/// one was mirrored would delete it.
@Test func caseOnlyRenameKeepsTheFile() throws {
  let f = Fixture()
  try put(f.source, "Probe", "")
  guard access(f.source.path.appending("probe").string, F_OK) == 0 else { return }
  try put(f.source, "foo.swift", "x")
  try put(f.slot, "Foo.swift", "x")
  try Manifest.write(["Foo.swift"], to: f.manifest)
  _ = try f.sync(["foo.swift"], tracked: ["Foo.swift"])
  #expect(try read(f.slot, "foo.swift") == "x")
  #expect(try f.slot.list() == ["foo.swift"])
}

/// A versioned framework's links stay inside it: copied verbatim, they still work after the build copies the
/// framework elsewhere (embedding), which a path rebased from the tree root would not.
@Test func symlinkChainInsideTheSourceIsCopiedVerbatim() throws {
  let f = Fixture()
  try put(f.source, "vendor/Bar.framework/Versions/A/Bar", "bin")
  let framework: Dir = try Dir.open(f.source.path).descend(FilePath("vendor/Bar.framework"), create: false)
  try framework.descend(FilePath("Versions"), create: false).replaceSymlink("Current", target: "A")
  try framework.replaceSymlink("Bar", target: "Versions/Current/Bar")
  let inputs: [String] = ["vendor/Bar.framework/Versions/A/Bar", "vendor/Bar.framework/Versions/Current", "vendor/Bar.framework/Bar"]
  #expect(try f.sync(inputs).written == 3)
  let slotFramework: Dir = try Dir.open(f.slot.path).descend(FilePath("vendor/Bar.framework"), create: false)
  #expect(try slotFramework.readLink("Bar") == "Versions/Current/Bar")
  #expect(try read(f.slot, "vendor/Bar.framework/Bar") == "bin")
}
