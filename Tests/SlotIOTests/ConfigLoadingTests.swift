import Darwin
import Dispatch
import SlotCore
import SystemPackage
import Testing
@testable import SlotIO

private func write(_ dir: TempDir, _ name: String, _ text: String) throws -> FilePath {
  try dir.file(name, text).close()
  return dir.path.appending(name)
}

@Test func missingFilesGiveDefaults() throws {
  let dir: TempDir = try TempDir()
  let config: Config = try Config.load(files: [dir.path.appending("user.json"), dir.path.appending("repo.json")])
  #expect(config == Config.defaults)
}

@Test func repoOverridesUserAndUnknownKeysAreIgnored() throws {
  let dir: TempDir = try TempDir()
  let user: FilePath = try write(dir, "user.json", #"{"slotCount": 5, "gcMaxAgeDays": 7, "colour": "red"}"#)
  let repo: FilePath = try write(dir, "repo.json", #"{"slotCount": 2, "routedCommands": ["make"]}"#)
  let config: Config = try Config.load(files: [user, repo])
  #expect(config == Config(slotCount: 2, gcMaxAgeDays: 7, maxTotalGiB: 60, routedCommands: ["make"]))
}

@Test(arguments: [
  #"{"slotCount": "3"}"#,
  #"{"routedCommands": ["make", 1]}"#,
  #"{"slotCount": 0}"#,
  #"{"slotCount": 65}"#,
  #"{"slotCount": 1.5}"#,
  #"{"slotCount": 1e300}"#,
  #"{"gcMaxAgeDays": 0}"#,
  #"{"gcMaxAgeDays": 36501}"#,
  #"{"maxTotalGiB": 0}"#,
  #"{"maxTotalGiB": 1048577}"#,
  #"[1]"#,
  #"{"#,
])
func rejectsInvalidValues(_ text: String) throws {
  let dir: TempDir = try TempDir()
  let file: FilePath = try write(dir, "repo.json", text)
  #expect(throws: ConfigError.self) { try Config.load(files: [file]) }
}

@Test func acceptsUpperBounds() throws {
  let dir: TempDir = try TempDir()
  let file: FilePath = try write(dir, "repo.json", #"{"gcMaxAgeDays": 36500, "maxTotalGiB": 1048576, "slotCount": 64}"#)
  let config: Config = try Config.load(files: [file])
  #expect(config.gcMaxAgeDays == 36500 && config.maxTotalGiB == 1 << 20 && config.slotCount == 64)
}

private final class Flag: @unchecked Sendable {
  var value: Bool = false
}

@Test func fifoConfigThrowsWithoutBlocking() throws {
  let dir: TempDir = try TempDir()
  let file: FilePath = dir.path.appending("repo.json")
  #expect(mkfifo(file.string, 0o600) == 0)
  let threw: Flag = Flag()
  let done: DispatchSemaphore = DispatchSemaphore(value: 0)
  // A blocking open never returns, so a generous timeout still catches it; parallel tests on CI
  // can delay this block's start by over a second.
  DispatchQueue.global().async {
    threw.value = (try? Config.load(files: [file])) == nil
    done.signal()
  }
  if done.wait(timeout: .now() + 10) == .timedOut {
    Issue.record("Config.load blocked on a FIFO")
    // Give the blocked open a writer so the thread can finish.
    _ = Darwin.close(open(file.string, O_WRONLY | O_NONBLOCK))
    done.wait()
  }
  #expect(threw.value)
}

@Test func deviceConfigThrows() throws {
  let dir: TempDir = try TempDir()
  try dir.symlink("repo.json", to: "/dev/zero")
  #expect(throws: ConfigError.self) { try Config.load(files: [dir.path.appending("repo.json")]) }
}

@Test func oversizedConfigThrows() throws {
  let dir: TempDir = try TempDir()
  let file: FilePath = try write(dir, "repo.json", "{" + String(repeating: " ", count: 70_000) + "}")
  #expect(throws: ConfigError.self) { try Config.load(files: [file]) }
}
