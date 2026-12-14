import Darwin
import SystemPackage

struct MirrorStats: Equatable {
  var written: Int = 0
  var unchanged: Int = 0
  var deleted: Int = 0
  var modeChanged: Int = 0
}

enum Mirror {
  /// Makes the files and symlinks at `inputs` in `slotTree` match `sourceRoot`, leaving
  /// unchanged files untouched, and removes paths from the previous manifest or the slot
  /// HEAD that the source no longer has. Paths outside those sets (ignored build outputs)
  /// are never touched.
  static func sync(
    sourceRoot: FilePath, slotTree: FilePath, inputs: [String], trackedAtSlotHead: Set<String>,
    manifest: FilePath, readHook: (String) throws -> Void = { (_: String) in }
  ) throws -> MirrorStats {
    let old: Set<String> = try Manifest.read(manifest)
    // Listing every input (present or not) before writing keeps the manifest a superset of
    // what an interrupted run may have written; absent ones are deleted on the next run anyway.
    try Manifest.write(old.union(inputs), to: manifest)

    let source: Dir = try Dir.open(sourceRoot)
    let slot: Dir = try Dir.open(slotTree)
    var stats: MirrorStats = MirrorStats()
    var present: Set<String> = []
    let physicalRoot: String = realPath(sourceRoot).string
    // Paths that are no longer inputs go first: on a case-insensitive volume, `Foo.swift` after a rename to
    // `foo.swift` is the same file, and removing it after the copy would remove the new one.
    let previous: Set<String> = old.union(trackedAtSlotHead)
    try removeStale(previous.subtracting(inputs), in: slot, stats: &stats)

    for path in inputs {
      try readHook(path)
      // ponytail: git lists an untracked nested repository as `dir/`; like submodules, it is out of scope.
      if path.hasSuffix("/") { continue }
      let (parent, name): (String, String) = split(path)
      guard let sourceDir: Dir = try existingDir(source, parent),
        let type: EntryType = try sourceDir.entry(name)
      else { continue }
      switch type {
      case .file(let size, let executable):
        let src: FileDescriptor = try sourceDir.openFile(name)
        defer { try? src.close() }
        let slotDir: Dir = try slot.descend(FilePath(parent), create: true)
        if case .file(size, let slotExecutable)? = try slotDir.entry(name) {
          let dst: FileDescriptor = try slotDir.openFile(name)
          defer { try? dst.close() }
          if try FileCompare.sameBytes(src, dst) {
            present.insert(path)
            if slotExecutable == executable {
              stats.unchanged += 1
            } else {
              try slotDir.setExecutable(name, executable)
              stats.modeChanged += 1
            }
            continue
          }
        }
        try slotDir.replaceFile(name, from: src, executable: executable)
        stats.written += 1
        present.insert(path)
      case .symlink:
        var target: String = try sourceDir.readLink(name)
        // A relative target that leaves the source would resolve beside the slot; aim it where the source's does.
        // One that lands inside but leaves the root on the way (it climbs above the root and back in by the root's
        // own name, or passes through a link that leads outside and back) would not come back into the slot, so it
        // is rewritten relative to the link. Chains that stay inside (`Bar -> Versions/Current/Bar`) are verbatim.
        if !target.hasPrefix("/") {
          let resolved: String = physicalPath(physicalRoot + "/" + parent + "/" + target)
          if resolved != physicalRoot && !resolved.hasPrefix(physicalRoot + "/") {
            target = resolved
          } else {
            let below: String = String(resolved.dropFirst(physicalRoot.count).drop { (c: Character) -> Bool in c == "/" })
            let linkDir: String = parent.isEmpty ? physicalRoot : physicalRoot + "/" + parent
            if leavesRoot(target, from: linkDir, root: physicalRoot) {
              let up: [String] = Array(repeating: "..", count: parent.split(separator: "/").count)
              target = (below.isEmpty ? up : up + [below]).joined(separator: "/")
              if target.isEmpty { target = "." }
            }
          }
        }
        let slotDir: Dir = try slot.descend(FilePath(parent), create: true)
        if try slotDir.entry(name) == .symlink, try slotDir.readLink(name) == target {
          stats.unchanged += 1
        } else {
          try slotDir.replaceSymlink(name, target: target)
          stats.written += 1
        }
        present.insert(path)
      case .directory, .other:
        // ponytail: submodule gitlinks and special files are not mirrored (out of scope).
        continue
      }
    }

    // Inputs the source no longer has.
    try removeStale(previous.intersection(inputs).subtracting(present), in: slot, stats: &stats)

    try Manifest.write(present, to: manifest)
    return stats
  }

  private static func removeStale(_ paths: Set<String>, in slot: borrowing Dir, stats: inout MirrorStats) throws {
    for path in paths where !path.hasSuffix("/") {
      let (parent, name): (String, String) = split(path)
      guard let slotDir: Dir = try existingDir(slot, parent) else { continue }
      // A directory here was not written by the mirror: it is a present input's ancestor
      // or a build output, so it stays.
      switch try slotDir.entry(name) {
      case nil, .directory?:
        continue
      default:
        do {
          try slotDir.remove(name)
          stats.deleted += 1
        } catch .noSuchFileOrDirectory {}
      }
    }
  }

  /// Whether resolving `target` from the physical directory `start`, one component at a time and following symlinks,
  /// steps outside `root` (or through an absolute link, which the slot keeps pointing at the source). A missing
  /// component ends the walk: the rest dangles in the slot as in the source.
  private static func leavesRoot(_ target: String, from start: String, root: String) -> Bool {
    var current: String = start
    var pending: [Substring] = target.split(separator: "/").reversed()
    var hops: Int = 0
    var buffer: [CChar] = [CChar](repeating: 0, count: Int(PATH_MAX))
    while let component: Substring = pending.popLast() {
      if component == "." { continue }
      current = component == ".." ? directory(of: current) : current + "/" + component
      if current != root && !current.hasPrefix(root + "/") { return true }
      let n: Int = readlink(current, &buffer, buffer.count)
      guard n > 0 else {
        if errno == EINVAL { continue }
        return false
      }
      hops += 1
      // ponytail: a loop dangles the same way in the slot, so it is left verbatim.
      if hops > 40 { return false }
      let link: String = String(decoding: buffer[..<n].map { (c: CChar) -> UInt8 in UInt8(bitPattern: c) }, as: UTF8.self)
      if link.hasPrefix("/") { return true }
      current = directory(of: current)
      pending += link.split(separator: "/").reversed()
    }
    return false
  }

  private static func directory(of path: String) -> String {
    String(path[..<(path.lastIndex(of: "/") ?? path.startIndex)])
  }

  private static func split(_ path: String) -> (parent: String, name: String) {
    let parts: [Substring] = path.split(separator: "/", omittingEmptySubsequences: false)
    return (parts.dropLast().joined(separator: "/"), String(parts.last ?? ""))
  }

  /// Opens `parent` under `root` without creating or following anything; nil when absent.
  private static func existingDir(_ root: borrowing Dir, _ parent: String) throws(Errno) -> Dir? {
    do {
      return try root.descend(FilePath(parent), create: false)
    } catch .notDirectory, .noSuchFileOrDirectory {
      return nil
    }
  }
}
