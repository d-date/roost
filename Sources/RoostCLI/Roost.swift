import ArgumentParser
import Roost
import Darwin
import MachO

@main
struct RoostCommand: AsyncParsableCommand {
  static let configuration: CommandConfiguration = CommandConfiguration(
    commandName: "roost", abstract: "Run builds from agent worktrees in a few warm, fixed build directories.",
    subcommands: [Run.self, Status.self, GC.self, Hook.self])
}

private var currentDirectory: String {
  guard let cwd: UnsafeMutablePointer<CChar> = getcwd(nil, 0) else { return "." }
  defer { free(cwd) }
  return String(cString: cwd)
}

struct Run: AsyncParsableCommand {
  static let configuration: CommandConfiguration = CommandConfiguration(
    abstract: "Run a command in a leased slot (in place outside an agent worktree).")

  @Option(help: "Number of slots for this repository.") var slotCount: Int?
  @Option(help: "Seconds to wait for a free slot before exiting 75.") var timeout: Int?
  @Argument(parsing: .postTerminator, help: "The command, after --.") var command: [String] = []

  func validate() throws {
    if let slotCount, !(1...64).contains(slotCount) { throw ValidationError("--slot-count must be from 1 to 64") }
    if let timeout, timeout < 0 { throw ValidationError("--timeout must not be negative") }
  }

  func run() async throws {
    let status: Int32 = await Roost.run(
      command: command, cwd: currentDirectory, slotCount: slotCount,
      timeout: timeout.map { (s: Int) -> Duration in .seconds(s) })
    if status != 0 { throw ExitCode(status) }
  }
}

struct Status: AsyncParsableCommand {
  static let configuration: CommandConfiguration = CommandConfiguration(abstract: "Show each slot of this repository.")

  @Flag(help: "Print a JSON array.") var json: Bool = false

  func run() async throws {
    let slots: [SlotStatus] = try await Roost.status(cwd: currentDirectory)
    if json {
      print(Roost.json(slots))
      return
    }
    for s in slots {
      let used: String = s.usedAt.map(localTime) ?? "never"
      print("slot-\(s.slot) \(s.busy ? "busy" : "free") \(size(s.bytes)) \(s.sourceRoot ?? "-") \(used)")
    }
  }
}

struct GC: AsyncParsableCommand {
  static let configuration: CommandConfiguration = CommandConfiguration(
    commandName: "gc", abstract: "Remove idle slots beyond the slot count, unused too long, or over the size cap.")

  @Flag(help: "Print what would be removed without removing it.") var dryRun: Bool = false

  func run() async throws {
    for action in try await Roost.gc(cwd: currentDirectory, dryRun: dryRun) {
      let reason: String
      switch action.reason {
      case .beyondCount: reason = "beyond slot count"
      case .aged: reason = "unused too long"
      case .overCap: reason = "over size cap"
      }
      print("\(dryRun ? "would remove" : "removed") slot-\(action.slot) (\(reason), \(size(action.bytes)))")
    }
  }
}

struct Hook: AsyncParsableCommand {
  static let configuration: CommandConfiguration = CommandConfiguration(
    abstract: "Claude Code hooks.", subcommands: [PreToolUseHook.self])
}

struct PreToolUseHook: AsyncParsableCommand {
  static let configuration: CommandConfiguration = CommandConfiguration(
    commandName: "pre-tool-use", abstract: "Route build commands in a Bash tool call through `roost run`.")

  /// Always exits 0: a hook failure must never block the command.
  func run() async {
    do {
      if let output: [UInt8] = try await Roost.hook(input: try readStandardInput(), executable: try executablePath()) {
        print(String(decoding: output, as: UTF8.self), terminator: "")
      }
    } catch {
      fputs("roost: \(error)\n", stderr)
    }
  }
}

private struct ReadError: Error, CustomStringConvertible {
  let description: String
}

/// The resolved absolute path of this executable.
private func executablePath() throws -> String {
  var size: UInt32 = 0
  _ = _NSGetExecutablePath(nil, &size)
  var raw: [CChar] = [CChar](repeating: 0, count: Int(size))
  guard _NSGetExecutablePath(&raw, &size) == 0, let resolved: UnsafeMutablePointer<CChar> = realpath(raw, nil) else {
    throw ReadError(description: "cannot resolve the roost executable path")
  }
  defer { free(resolved) }
  return String(cString: resolved)
}

private func readStandardInput() throws -> [UInt8] {
  var result: [UInt8] = []
  var chunk: [UInt8] = [UInt8](repeating: 0, count: 64 * 1024)
  while true {
    let n: Int = read(STDIN_FILENO, &chunk, chunk.count)
    if n < 0 && errno == EINTR { continue }
    if n < 0 { throw ReadError(description: "reading stdin: \(String(cString: strerror(errno)))") }
    if n == 0 { return result }
    result += chunk[..<n]
  }
}

/// Binary units with one decimal, e.g. `3.6G`.
private func size(_ bytes: Int64) -> String {
  var unit: Int = 0
  var tenths: Int64 = bytes * 10
  while tenths >= 10 * 1024 && unit < 4 {
    tenths /= 1024
    unit += 1
  }
  return unit == 0 ? "\(bytes)B" : "\(tenths / 10).\(tenths % 10)\(["B", "K", "M", "G", "T"][unit])"
}

private func localTime(_ seconds: Int) -> String {
  var t: time_t = time_t(seconds)
  var parts: tm = tm()
  localtime_r(&t, &parts)
  var buffer: [CChar] = [CChar](repeating: 0, count: 32)
  let n: Int = strftime(&buffer, buffer.count, "%Y-%m-%dT%H:%M", &parts)
  return String(decoding: buffer.prefix(n).map { (c: CChar) -> UInt8 in UInt8(bitPattern: c) }, as: UTF8.self)
}
