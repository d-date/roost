import Darwin
import SystemPackage

public struct SlotPaths: Sendable {
  public let index: Int
  public let root: FilePath
  public let tree: FilePath
  public let lock: FilePath
  public let owner: FilePath
  public let last: FilePath
  public let manifest: FilePath

  /// Opens `root` from the cache root down without following any symlink at or below the cache root.
  func openRoot() throws(Errno) -> Dir {
    let repo: FilePath = root.removingLastComponent()
    return try Dir.open(repo.removingLastComponent()).descend(
      FilePath(root: nil, [repo.lastComponent!, root.lastComponent!]), create: false)
  }
}

/// `<cacheRoot>/<repoKey>/slot-<k>/`.
public struct SlotLayout: Sendable {
  let cacheRoot: FilePath
  let repoKey: String

  /// `~/Library/Caches/roost`.
  public static var defaultCacheRoot: FilePath { homeDirectory().appending("Library/Caches/roost") }

  public init(cacheRoot: FilePath, repoKey: String) {
    self.cacheRoot = cacheRoot
    self.repoKey = repoKey
  }

  var repoRoot: FilePath { cacheRoot.appending(repoKey) }

  public func slot(_ index: Int) -> SlotPaths {
    let root: FilePath = repoRoot.appending("slot-\(index)")
    return SlotPaths(
      index: index, root: root, tree: root.appending("tree"), lock: root.appending("lock"),
      owner: root.appending("owner.json"), last: root.appending("last.json"), manifest: root.appending("manifest"))
  }

  /// Indices of slot directories present on disk, ascending. A cache root or repo directory that is a symlink
  /// throws instead of being followed, as in `create`.
  public func existingSlots() throws -> [Int] {
    guard let dir: Dir = try openRepoRoot() else { return [] }
    let names: [String] = try dir.names()
    return try names.compactMap { (name: String) -> Int? in
      guard name.hasPrefix("slot-"), let k: Int = Int(name.dropFirst(5)), k >= 0, "slot-\(k)" == name else { return nil }
      return try dir.entry(name) == .directory ? k : nil
    }.sorted()
  }

  /// Nil when the cache root or the repo directory does not exist.
  private func openRepoRoot() throws(Errno) -> Dir? {
    do {
      return try Dir.open(cacheRoot).descend(FilePath(repoKey), create: false)
    } catch .noSuchFileOrDirectory {
      return nil
    }
  }

  /// Creates the slot directory (and the cache and repo directories above it) with mode 0700.
  func create(_ index: Int) throws {
    try ignoreExists(mkdir(cacheRoot.string, 0o700))
    let cache: Dir = try Dir.open(cacheRoot)
    try ignoreExists(mkdirat(cache.fd.rawValue, repoKey, 0o700))
    let repo: Dir = try cache.descend(FilePath(repoKey), create: false)
    try ignoreExists(mkdirat(repo.fd.rawValue, "slot-\(index)", 0o700))
  }
}

/// `$HOME`, or the account's home directory when it is unset.
func homeDirectory() -> FilePath {
  FilePath(
    getenv("HOME").map { (p: UnsafeMutablePointer<CChar>) -> String in String(cString: p) }
      ?? String(cString: getpwuid(getuid()).pointee.pw_dir))
}

private func ignoreExists(_ result: CInt) throws(Errno) {
  if result < 0 && errno != EEXIST { throw Errno(rawValue: errno) }
}
