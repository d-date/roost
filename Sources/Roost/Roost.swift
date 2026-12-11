import SlotCore
@_exported import struct SlotIO.GCAction
@_exported import struct SlotIO.SlotStatus
import Darwin
import SlotHook
import SlotIO
import SlotJSON
import SystemPackage

public enum Roost {
  /// `roost run`: the process exit status. A config error exits 78 (`EX_CONFIG`). Signal forwarding is
  /// process-wide, so a call made while another slot run is active in this process exits 70.
  public static func run(command: [String], cwd: String, slotCount: Int?, timeout: Duration?) async -> Int32 {
    let path: FilePath = FilePath(cwd)
    var config: Config
    do {
      config = try Config.load(mainRoot: await SourceTreeLocator.mainRoot(cwd: path))
    } catch {
      _ = try? FileDescriptor.standardError.writeAll("roost: \(error)\n".utf8)
      return 78
    }
    if let slotCount { config.slotCount = slotCount }
    return await Runner.run(
      command: command, cwd: path, config: config, cacheRoot: SlotLayout.defaultCacheRoot, timeout: timeout,
      afterRun: { (layout: SlotLayout, config: Config) async -> Void in
        await Disk.enforceAfterRun(layout: layout, config: config)
      })
  }

  /// `roost status`: every slot of the repository containing `cwd`.
  public static func status(cwd: String) async throws -> [SlotStatus] {
    let (layout, _): (SlotLayout, Config) = try await repository(cwd)
    return try await layout.status(derivedDataRoot: DerivedData.defaultRoot)
  }

  /// `roost status --json`: an array of objects with keys `slot`, `state`, `bytes`, `sourceRoot`, `usedAt`.
  public static func json(_ slots: [SlotStatus]) -> String {
    let rows: [JSONValue] = slots.map { (s: SlotStatus) -> JSONValue in
      .object([
        "slot": .number(Double(s.slot)), "state": .string(s.busy ? "busy" : "free"), "bytes": .number(Double(s.bytes)),
        "sourceRoot": s.sourceRoot.map { (r: String) -> JSONValue in .string(r) } ?? .null,
        "usedAt": s.usedAt.map { (t: Int) -> JSONValue in .number(Double(t)) } ?? .null,
      ])
    }
    return String(decoding: JSON.serialize(.array(rows)), as: UTF8.self)
  }

  /// `roost gc`: what was (or, with `dryRun`, would be) removed.
  public static func gc(cwd: String, dryRun: Bool) async throws -> [GCAction] {
    let (layout, config): (SlotLayout, Config) = try await repository(cwd)
    return try await GC.collect(
      layout: layout, config: config, now: Int(time(nil)), dryRun: dryRun, derivedDataRoot: DerivedData.defaultRoot,
      onFailure: { (slot: Int, error: any Error) in
        _ = try? FileDescriptor.standardError.writeAll("roost: could not remove slot-\(slot): \(error)\n".utf8)
      })
  }

  /// `roost hook pre-tool-use`: the hook's stdout for `input`, or nil to leave the command unchanged.
  /// `executable` is the absolute path the rewritten command runs roost from.
  public static func hook(input: [UInt8], executable: String) async throws -> [UInt8]? {
    guard let cwd: String = (try? JSON.parse(input))?["cwd"]?.string else { return nil }
    let config: Config = try Config.load(mainRoot: await SourceTreeLocator.mainRoot(cwd: FilePath(cwd)))
    return await PreToolUse.respond(
      to: input, isSourceTree: { (cwd: String) async -> Bool in await SourceTreeLocator.locate(cwd: FilePath(cwd)) != nil },
      routed: config.routedCommands, roost: executable)
  }

  private static func repository(_ cwd: String) async throws -> (SlotLayout, Config) {
    guard let mainRoot: FilePath = await SourceTreeLocator.mainRoot(cwd: FilePath(cwd)) else {
      throw NotInRepository(description: "roost: \(cwd) is not in a git repository")
    }
    let layout: SlotLayout = SlotLayout(cacheRoot: SlotLayout.defaultCacheRoot, repoKey: RepoKey.make(mainRoot: mainRoot.string))
    return (layout, try Config.load(mainRoot: mainRoot))
  }
}

private struct NotInRepository: Error, CustomStringConvertible {
  let description: String
}
