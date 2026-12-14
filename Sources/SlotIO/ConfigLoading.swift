import Darwin
import SlotCore
import SlotJSON
import SystemPackage

public struct ConfigError: Error, CustomStringConvertible {
  public let description: String
}

extension Config {
  /// `~/.config/roost/config.json`, then `<mainRoot>/.roost.json`, over `.defaults`.
  /// Missing files are skipped and unknown keys ignored; a wrong type or out-of-range value throws.
  public static func load(mainRoot: FilePath?) throws -> Config {
    let user: FilePath = homeDirectory().appending(".config/roost/config.json")
    return try load(files: [user] + (mainRoot.map { (r: FilePath) -> [FilePath] in [r.appending(".roost.json")] } ?? []))
  }

  static func load(files: [FilePath]) throws -> Config {
    var config: Config = Config.defaults
    for file in files {
      guard let bytes: [UInt8] = try read(file) else { continue }
      try config.merge(bytes, from: file)
    }
    return config
  }

  /// Nil when absent. Symlinks are followed (dotfile managers), but the repo config is untrusted: a FIFO,
  /// device or huge file would hang or exhaust the hook, so only a regular file of at most 64 KiB is read.
  private static func read(_ file: FilePath) throws -> [UInt8]? {
    let limit: Int = 64 * 1024
    do {
      let fd: FileDescriptor
      do {
        fd = try FileDescriptor.open(file, .readOnly, options: [.nonBlocking, .closeOnExec])
      } catch Errno.noSuchFileOrDirectory, Errno.notDirectory {
        return nil
      }
      var st: stat = stat()
      if fstat(fd.rawValue, &st) != 0 {
        let error: Errno = Errno(rawValue: errno)
        try? fd.close()
        throw error
      }
      let reason: String? =
        st.st_mode & S_IFMT != S_IFREG ? "not a regular file" : st.st_size > limit ? "larger than 64 KiB" : nil
      if let reason {
        try? fd.close()
        throw ConfigError(description: "\(file): \(reason)")
      }
      return try readAll(fd, limit: limit)
    } catch let error as Errno {
      throw ConfigError(description: "\(file): \(error)")
    }
  }

  private mutating func merge(_ bytes: [UInt8], from file: FilePath) throws {
    func fail(_ reason: String) -> ConfigError { ConfigError(description: "\(file): \(reason)") }
    let json: [String: JSONValue]
    do {
      guard let object: [String: JSONValue] = try JSON.parse(bytes).object else { throw fail("not a JSON object") }
      json = object
    } catch let error as JSONError {
      throw fail("invalid JSON at byte \(error.offset): \(error.reason)")
    }
    func int(_ key: String, _ range: ClosedRange<Int>) throws -> Int? {
      guard let value: JSONValue = json[key] else { return nil }
      guard let n: Int = value.int, range.contains(n) else {
        throw fail("\(key) must be an integer from \(range.lowerBound) to \(range.upperBound)")
      }
      return n
    }
    if let n: Int = try int("slotCount", 1...64) { slotCount = n }
    if let n: Int = try int("gcMaxAgeDays", 1...36_500) { gcMaxAgeDays = n }
    if let n: Int = try int("maxTotalGiB", 1...(1 << 20)) { maxTotalGiB = n }
    if let value: JSONValue = json["routedCommands"] {
      let items: [JSONValue] = value.array ?? [.null]
      let commands: [String] = items.compactMap { (v: JSONValue) -> String? in v.string }
      guard commands.count == items.count else { throw fail("routedCommands must be an array of strings") }
      routedCommands = commands
    }
  }
}
