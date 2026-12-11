import Darwin
import SlotJSON
import SystemPackage

struct RecordError: Error, Equatable {
  let reason: String
}

/// `owner.json`: who holds the slot. Display only; liveness of `runner` and `group` decides busy.
struct OwnerRecord: Equatable {
  /// The `roost run` process.
  var runner: ProcessIdentity
  /// The build's process group leader (pgid = its pid); nil until the child is spawned.
  var group: ProcessIdentity?
  var sourceRoot: String
  var command: [String]
  var startedAt: Int
  /// Set on release when processes that left the build's group still had their cwd in the slot tree.
  var escaped: Bool

  init(
    runner: ProcessIdentity, group: ProcessIdentity?, sourceRoot: String, command: [String], startedAt: Int,
    escaped: Bool = false
  ) {
    self.runner = runner
    self.group = group
    self.sourceRoot = sourceRoot
    self.command = command
    self.startedAt = startedAt
    self.escaped = escaped
  }

  init(json: JSONValue) throws {
    guard let runner: JSONValue = json["runner"], let sourceRoot: String = json["sourceRoot"]?.string,
      let command: [JSONValue] = json["command"]?.array, let startedAt: Int = json["startedAt"]?.int
    else { throw RecordError(reason: "owner record fields") }
    self.runner = try ProcessIdentity(json: runner)
    switch json["group"] {
    case nil, .null?: self.group = nil
    case let group?: self.group = try ProcessIdentity(json: group)
    }
    self.sourceRoot = sourceRoot
    self.command = try command.map { (v: JSONValue) throws -> String in
      guard let s: String = v.string else { throw RecordError(reason: "owner record command") }
      return s
    }
    self.startedAt = startedAt
    self.escaped = json["escaped"] == .bool(true)
  }

  var json: JSONValue {
    .object([
      "escaped": .bool(escaped),
      "runner": runner.json,
      "group": group?.json ?? .null,
      "sourceRoot": .string(sourceRoot),
      "command": .array(command.map { (s: String) -> JSONValue in .string(s) }),
      "startedAt": .number(Double(startedAt)),
    ])
  }

  func write(to path: FilePath) throws { try writeJSON(json, to: path) }

  /// Nil when the file does not exist.
  static func read(from path: FilePath) throws -> OwnerRecord? {
    // The command can be as long as ARG_MAX (1 MiB) before JSON escaping; failing to read would free a busy slot.
    try readJSON(from: path, limit: 8 << 20).map { (v: JSONValue) throws -> OwnerRecord in try OwnerRecord(json: v) }
  }
}

/// `last.json`: the last build that ran in the slot.
struct LastUse: Equatable {
  var sourceRoot: String
  var head: String
  var usedAt: Int
  /// The slot holds this tree's sources, but a refused build-skipping run mirrored them without building.
  var unbuilt: Bool

  init(sourceRoot: String, head: String, usedAt: Int, unbuilt: Bool = false) {
    self.sourceRoot = sourceRoot
    self.head = head
    self.usedAt = usedAt
    self.unbuilt = unbuilt
  }

  init(json: JSONValue) throws {
    guard let sourceRoot: String = json["sourceRoot"]?.string, let head: String = json["head"]?.string,
      let usedAt: Int = json["usedAt"]?.int
    else { throw RecordError(reason: "last use fields") }
    self.init(sourceRoot: sourceRoot, head: head, usedAt: usedAt, unbuilt: json["unbuilt"] == .bool(true))
  }

  var json: JSONValue {
    .object([
      "sourceRoot": .string(sourceRoot), "head": .string(head), "usedAt": .number(Double(usedAt)),
      "unbuilt": .bool(unbuilt),
    ])
  }

  func write(to path: FilePath) throws { try writeJSON(json, to: path) }

  /// Nil when the file does not exist.
  static func read(from path: FilePath) throws -> LastUse? {
    try readJSON(from: path, limit: 64 << 10).map { (v: JSONValue) throws -> LastUse in try LastUse(json: v) }
  }
}

extension ProcessIdentity {
  init(json: JSONValue) throws {
    guard let pid: Int = json["pid"]?.int, let seconds: Int = json["startSeconds"]?.int,
      let micros: Int = json["startMicros"]?.int, let p: pid_t = pid_t(exactly: pid), let m: Int32 = Int32(exactly: micros),
      // kill(-0) and kill(-1) would signal our own group and every process.
      p > 1
    else { throw RecordError(reason: "process identity fields") }
    self.init(pid: p, startSeconds: seconds, startMicros: m)
  }

  var json: JSONValue {
    .object([
      "pid": .number(Double(pid)), "startSeconds": .number(Double(startSeconds)),
      "startMicros": .number(Double(startMicros)),
    ])
  }
}

private func writeJSON(_ value: JSONValue, to path: FilePath) throws {
  try Dir.open(path.removingLastComponent()).writeAtomically(path.lastComponent!.string, bytes: JSON.serialize(value))
}

private func readJSON(from path: FilePath, limit: Int) throws -> JSONValue? {
  let fd: FileDescriptor
  do {
    fd = try Dir.open(path.removingLastComponent()).openFile(path.lastComponent!.string)
  } catch .noSuchFileOrDirectory {
    return nil
  }
  return try JSON.parse(try readAll(fd, limit: limit))
}

/// Reads `fd` to EOF and closes it; throws `fileTooLarge` past `limit` bytes.
func readAll(_ fd: FileDescriptor, limit: Int) throws -> [UInt8] {
  try fd.closeAfter { () throws -> [UInt8] in
    var result: [UInt8] = []
    var chunk: [UInt8] = [UInt8](repeating: 0, count: 16 * 1024)
    while true {
      let n: Int = try chunk.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) throws -> Int in
        try fd.read(into: buffer)
      }
      if n == 0 { return result }
      if result.count + n > limit { throw Errno.fileTooLarge }
      result += chunk[..<n]
    }
  }
}

