import Darwin
import SlotCore
import SlotJSON
import Subprocess
import SystemPackage
import Testing
@testable import SlotIO

/// The `roost` product next to this test bundle (`<products>/RoostCLITests.xctest/Contents/MacOS/RoostCLITests`),
/// so `swift test -c release` runs the release product.
private let binary: String = {
  var info: Dl_info = Dl_info()
  guard dladdr(#dsohandle, &info) != 0, let name: UnsafePointer<CChar> = info.dli_fname else { return "roost" }
  var products: FilePath = FilePath(String(cString: name))
  for _ in 0..<4 { products.removeLastComponent() }
  return products.appending("roost").string
}()

#if DEBUG
  private let debugBuild: Bool = true
#else
  private let debugBuild: Bool = false
#endif

private struct Captured {
  let status: Int32
  let out: String
  let err: String
}

/// A temporary main checkout with one agent worktree, and a temporary HOME holding the cache root and config.
private final class Sandbox {
  let home: FilePath
  let main: FilePath
  let worktree: FilePath
  private let dir: TempDirectory

  init() async throws {
    dir = try TempDirectory()
    home = dir.path.appending("home")
    main = dir.path.appending("repo")
    _ = try Dir.open(dir.path).descend(FilePath("home/Library/Caches"), create: true)
    _ = try Dir.open(dir.path).descend(FilePath("repo/.claude/worktrees"), create: true)
    let git: Git = Git(main, environment: Sandbox.environment(home: home))
    try await git.run(["init", "-q"])
    try await git.run(["commit", "-q", "--allow-empty", "-m", "initial"])
    worktree = main.appending(".claude/worktrees/agent-1")
    try await git.addWorktree(at: worktree, commit: "HEAD")
  }

  static func environment(home: FilePath) -> Subprocess.Environment {
    .inherit.updating([
      "HOME": home.string, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_AUTHOR_NAME": "Test",
      "GIT_AUTHOR_EMAIL": "test@test.example", "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@test.example",
    ])
  }

  var environment: Subprocess.Environment { Sandbox.environment(home: home) }

  var layout: SlotLayout {
    SlotLayout(cacheRoot: home.appending("Library/Caches/roost"), repoKey: RepoKey.make(mainRoot: main.string))
  }

  func roost(_ args: [String], cwd: FilePath? = nil, stdin: String = "") async throws -> Captured {
    let result: ExecutionResult<Void, BytesOutput, BytesOutput> = try await Subprocess.run(
      .path(.init(binary)), arguments: Arguments(args),
      environment: environment,
      workingDirectory: .init((cwd ?? worktree).string), input: .array(Array(stdin.utf8)),
      output: .bytes(limit: 1 << 20), error: .bytes(limit: 1 << 20))
    let status: Int32
    switch result.terminationStatus {
    case .exited(let code): status = code
    case .signaled(let signal): status = 128 + signal
    }
    return Captured(
      status: status, out: String(decoding: result.standardOutput, as: UTF8.self),
      err: String(decoding: result.standardError, as: UTF8.self))
  }

  func writeRepoConfig(_ text: String) throws {
    let fd: FileDescriptor = try FileDescriptor.open(
      main.appending(".roost.json"), .writeOnly, options: [.create, .truncate],
      permissions: [.ownerReadWrite])
    try fd.closeAfter { _ = try fd.writeAll(text.utf8) }
  }
}

/// Resolved like the paths `roost` reports, so `/var` vs `/private/var` never differs.
private final class TempDirectory {
  let path: FilePath

  init() throws {
    let base: String = getenv("TMPDIR").map { (p: UnsafeMutablePointer<CChar>) -> String in String(cString: p) } ?? "/tmp"
    var template: [CChar] = Array(FilePath(base).appending("slot-cli-XXXXXX").string.utf8CString)
    guard mkdtemp(&template) != nil else { throw Errno(rawValue: errno) }
    path = realPath(FilePath(platformString: template))
  }

  deinit { try? Dir.open(path.removingLastComponent()).removeTree(path.lastComponent!.string) }
}

private func hookInput(cwd: FilePath, command: String) -> String {
  String(
    decoding: JSON.serialize(
      .object([
        "hook_event_name": .string("PreToolUse"), "tool_name": .string("Bash"), "cwd": .string(cwd.string),
        "tool_input": .object(["command": .string(command), "description": .string("build")]),
      ])), as: UTF8.self)
}

@Suite(.serialized) struct CLITests {
  @Test func hookRewritesRoutedCommandInSourceTree() async throws {
    let box: Sandbox = try await Sandbox()
    let r: Captured = try await box.roost(["hook", "pre-tool-use"], stdin: hookInput(cwd: box.worktree, command: "swift build"))
    #expect(r.status == 0)
    let out: JSONValue = try JSON.parse(Array(r.out.utf8))
    #expect(out["hookSpecificOutput"]?["updatedInput"]?["command"]?.string == "\(realPath(FilePath(binary))) run -- swift build")
    #expect(out["hookSpecificOutput"]?["updatedInput"]?["description"]?.string == "build")
    #expect(out["hookSpecificOutput"]?["permissionDecision"] == nil)
  }

  @Test func hookLeavesOtherInputUnchanged() async throws {
    let box: Sandbox = try await Sandbox()
    for input in [hookInput(cwd: box.main, command: "swift build"), hookInput(cwd: box.worktree, command: "ls"), "{"] {
      let r: Captured = try await box.roost(["hook", "pre-tool-use"], stdin: input)
      #expect(r.status == 0)
      #expect(r.out.isEmpty)
    }
  }

  @Test func hookUsesRepoRoutedCommands() async throws {
    let box: Sandbox = try await Sandbox()
    try box.writeRepoConfig(#"{"routedCommands": ["make"]}"#)
    let r: Captured = try await box.roost(["hook", "pre-tool-use"], stdin: hookInput(cwd: box.worktree, command: "make test"))
    #expect(try JSON.parse(Array(r.out.utf8))["hookSpecificOutput"]?["updatedInput"]?["command"]?.string
      == "\(realPath(FilePath(binary))) run -- make test")
  }

  @Test func runTimesOutWhenEverySlotIsLeased() async throws {
    let box: Sandbox = try await Sandbox()
    try box.layout.create(0)
    guard let held: SlotLease = try SlotLease(tryLocking: box.layout.slot(0)) else {
      Issue.record("slot 0 should be free")
      return
    }
    let r: Captured = try await box.roost(["run", "--slot-count", "1", "--timeout", "1", "--", "/usr/bin/true"])
    #expect(r.status == 75)
    _ = held.slot
  }

  @Test func runPassesExitStatusThrough() async throws {
    let box: Sandbox = try await Sandbox()
    #expect(try await box.roost(["run", "--", "/bin/sh", "-c", "exit 7"]).status == 7)
  }

  @Test func invalidConfigIsRejected() async throws {
    let box: Sandbox = try await Sandbox()
    try box.writeRepoConfig(#"{"gcMaxAgeDays": 0}"#)
    for args in [["run", "--", "/usr/bin/true"], ["gc"], ["status"]] {
      let r: Captured = try await box.roost(args)
      #expect(args[0] == "run" ? r.status == 78 : r.status != 0)
      #expect(r.err.contains("gcMaxAgeDays"))
    }
  }

  @Test func slotCountOptionIsBounded() async throws {
    let box: Sandbox = try await Sandbox()
    for count in ["0", "65"] {
      let r: Captured = try await box.roost(["run", "--slot-count", count, "--", "/usr/bin/true"])
      #expect(r.status == 64)
      #expect(r.err.contains("--slot-count must be from 1 to 64"))
    }
    #expect(try await box.roost(["run", "--slot-count", "64", "--", "/usr/bin/true"]).status == 0)
  }

  @Test func statusReportsLastUser() async throws {
    let box: Sandbox = try await Sandbox()
    #expect(try await box.roost(["run", "--", "/usr/bin/true"]).status == 0)
    let r: Captured = try await box.roost(["status", "--json"])
    #expect(r.status == 0)
    let rows: [JSONValue] = try #require(try JSON.parse(Array(r.out.utf8)).array)
    #expect(rows.count == 1)
    #expect(rows.first?["slot"]?.int == 0)
    #expect(rows.first?["state"]?.string == "free")
    #expect(rows.first?["sourceRoot"]?.string == box.worktree.string)
    #expect((rows.first?["bytes"]?.int ?? 0) > 0)
    #expect(rows.first?["usedAt"]?.int != nil)
    let text: Captured = try await box.roost(["status"])
    #expect(text.out.hasPrefix("slot-0 free "))
    #expect(text.out.contains(box.worktree.string))
  }

  /// Needs the DEBUG-only `ROOST_TEST_PAUSE_BEFORE_CONT` seam in the product.
  @Test(.enabled(if: debugBuild)) func killedBeforeContinueIsReclaimed() async throws {
    let box: Sandbox = try await Sandbox()
    let slot: SlotPaths = box.layout.slot(0)
    let group: ProcessIdentity? = try await Subprocess.run(
      .path(.init(binary)), arguments: ["run", "--slot-count", "1", "--", "/bin/sleep", "300"],
      environment: box.environment.updating(["ROOST_TEST_PAUSE_BEFORE_CONT": "1"]),
      workingDirectory: .init(box.worktree.string), input: .none, output: .discarded, error: .discarded
    ) { (execution: Execution<NoInput, DiscardedOutput, DiscardedOutput>) async throws -> ProcessIdentity? in
      defer { _ = kill(execution.processIdentifier.value, SIGKILL) }
      for _ in 0..<500 {
        if let group: ProcessIdentity = ((try? OwnerRecord.read(from: slot.owner)) ?? nil)?.group {
          #expect(group.isStopped)
          return group
        }
        try await Task.sleep(for: .milliseconds(20))
      }
      return nil
    }.closureResult
    let child: ProcessIdentity = try #require(group)
    defer { if Busy.groupIsAlive(child) { _ = kill(-child.pid, SIGKILL) } }

    let r: Captured = try await box.roost(["run", "--slot-count", "1", "--timeout", "10", "--", "/usr/bin/true"])
    #expect(r.status == 0)
    #expect(!child.isAlive)
    #expect(ProcessProbe.pids(withCwdUnder: realPath(slot.tree).string).isEmpty)
  }

  /// A `roost run` SIGKILLed while `git worktree add` still checks out the slot leaves git running there; the slot
  /// must stay busy until it finishes. The post-checkout hook stands in for a slow checkout.
  @Test func killedDuringWorktreeAddKeepsSlotBusy() async throws {
    let box: Sandbox = try await Sandbox()
    let slot: SlotPaths = box.layout.slot(0)
    let marker: FilePath = box.home.appending("hook-started")
    let hook: FilePath = box.main.appending(".git/hooks/post-checkout")
    let fd: FileDescriptor = try FileDescriptor.open(
      hook, .writeOnly, options: [.create, .truncate], permissions: [.ownerReadWriteExecute])
    try fd.closeAfter { _ = try fd.writeAll("#!/bin/sh\ntouch '\(marker.string)'\nexec /bin/sleep 30\n".utf8) }
    let started: Bool = try await Subprocess.run(
      .path(.init(binary)), arguments: ["run", "--slot-count", "1", "--", "/usr/bin/true"],
      environment: box.environment, workingDirectory: .init(box.worktree.string), input: .none, output: .discarded,
      error: .discarded
    ) { (execution: Execution<NoInput, DiscardedOutput, DiscardedOutput>) async throws -> Bool in
      defer { _ = kill(execution.processIdentifier.value, SIGKILL) }
      for _ in 0..<500 {
        if (try? Dir.open(box.home).entry("hook-started")) != nil { return true }
        try await Task.sleep(for: .milliseconds(20))
      }
      return false
    }.closureResult
    defer { for pid in ProcessProbe.pids(withCwdUnder: realPath(slot.tree).string) { kill(pid, SIGKILL) } }
    #expect(started)
    let r: Captured = try await box.roost(["run", "--slot-count", "1", "--timeout", "2", "--", "/usr/bin/true"])
    #expect(r.status == 75)
  }

  @Test func interruptIsForwardedToTheBuild() async throws {
    let box: Sandbox = try await Sandbox()
    let slot: SlotPaths = box.layout.slot(0)
    let result: ExecutionResult<ContinuousClock.Duration, DiscardedOutput, DiscardedOutput> = try await Subprocess.run(
      .path(.init(binary)), arguments: ["run", "--", "/bin/sh", "-c", "trap 'exit 9' INT; sleep 30"],
      environment: box.environment, workingDirectory: .init(box.worktree.string), input: .none, output: .discarded,
      error: .discarded
    ) { (execution: Execution<NoInput, DiscardedOutput, DiscardedOutput>) async throws -> ContinuousClock.Duration in
      for _ in 0..<500 {
        if let group: ProcessIdentity = ((try? OwnerRecord.read(from: slot.owner)) ?? nil)?.group, !group.isStopped {
          break
        }
        try await Task.sleep(for: .milliseconds(20))
      }
      // Lets the shell install its trap after SIGCONT.
      try await Task.sleep(for: .milliseconds(300))
      let start: ContinuousClock.Instant = ContinuousClock.now
      _ = kill(execution.processIdentifier.value, SIGINT)
      while ProcessIdentity.of(execution.processIdentifier.value)?.isAlive == true {
        if ContinuousClock.now - start > .seconds(10) { break }
        try await Task.sleep(for: .milliseconds(20))
      }
      return ContinuousClock.now - start
    }
    #expect(result.terminationStatus == .exited(9))
    #expect(result.closureResult < .seconds(5))
  }

  @Test func ignoredHangupStaysIgnored() async throws {
    let box: Sandbox = try await Sandbox()
    let script: String = #"trap '' HUP; exec "$0" run -- /bin/sh -c 'kill -HUP $PPID; sleep 0.3; exit 3'"#
    let result: ExecutionResult<Void, DiscardedOutput, DiscardedOutput> = try await Subprocess.run(
      .path("/bin/sh"), arguments: ["-c", script, binary], environment: box.environment,
      workingDirectory: .init(box.worktree.string), input: .none, output: .discarded, error: .discarded)
    #expect(result.terminationStatus == .exited(3))
  }
}

/// Runs `roost <args>` under `/bin/sh` as the leader of a new session whose stdin, stdout and stderr are the pty
/// slave `slave`. The pty becomes the session's controlling terminal and roost runs in its foreground group, as a
/// command typed at an interactive shell does.
/// `script` is the sh script that runs roost as `"$0" "$@"`.
private func spawnOnTerminal(
  _ args: [String], slave: String, cwd: FilePath, home: FilePath, script: String = "\"$0\" \"$@\"; exit $?"
) throws -> pid_t {
  var attr: posix_spawnattr_t? = nil
  posix_spawnattr_init(&attr)
  defer { posix_spawnattr_destroy(&attr) }
  // The test runner blocks signals and the mask is inherited; a terminal session starts with none blocked.
  var none: sigset_t = sigset_t()
  sigemptyset(&none)
  posix_spawnattr_setsigmask(&attr, &none)
  posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGMASK))
  var actions: posix_spawn_file_actions_t? = nil
  posix_spawn_file_actions_init(&actions)
  defer { posix_spawn_file_actions_destroy(&actions) }
  posix_spawn_file_actions_addopen(&actions, 0, slave, O_RDWR, 0)
  posix_spawn_file_actions_adddup2(&actions, 0, 1)
  posix_spawn_file_actions_adddup2(&actions, 0, 2)
  posix_spawn_file_actions_addchdir_np(&actions, cwd.string)
  let overrides: [String: String] = [
    "HOME": home.string, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_AUTHOR_NAME": "Test",
    "GIT_AUTHOR_EMAIL": "test@test.example", "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@test.example",
  ]
  var env: [String] = []
  var p: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?> = environ
  while let entry: UnsafeMutablePointer<CChar> = p.pointee {
    let s: String = String(cString: entry)
    if let eq: String.Index = s.firstIndex(of: "="), overrides[String(s[..<eq])] == nil { env.append(s) }
    p += 1
  }
  env += overrides.map { (k: String, v: String) -> String in "\(k)=\(v)" }
  // `; exit` keeps sh from exec'ing roost, so sh stays the session leader.
  let argv: [String] = ["sh", "-c", script, binary] + args
  var cenv: [UnsafeMutablePointer<CChar>?] = env.map { (s: String) -> UnsafeMutablePointer<CChar>? in strdup(s) } + [nil]
  var cargs: [UnsafeMutablePointer<CChar>?] = argv.map { (a: String) -> UnsafeMutablePointer<CChar>? in strdup(a) } + [nil]
  defer { for q in cargs + cenv { free(q) } }
  var pid: pid_t = 0
  let rc: Int32 = posix_spawn(&pid, "/bin/sh", &actions, &attr, &cargs, &cenv)
  guard rc == 0 else { throw Errno(rawValue: rc) }
  return pid
}

extension CLITests {
  /// A build that reads its terminal must get the terminal, not stop on SIGTTIN and hang `roost run`. With
  /// `suspend`, Ctrl-Z first stops the build; sh does no job control here, so roost's group is orphaned, its own
  /// SIGTSTP is discarded, and it must hand the terminal back and continue the build instead of waiting forever.
  @Test(arguments: [false, true]) func buildReadingTheTerminalRuns(suspend: Bool) async throws {
    let box: Sandbox = try await Sandbox()
    let master: Int32 = posix_openpt(O_RDWR | O_NOCTTY)
    #expect(master >= 0)
    defer { _ = close(master) }
    #expect(grantpt(master) == 0 && unlockpt(master) == 0)
    let slave: String = String(cString: ptsname(master))

    let pid: pid_t = try spawnOnTerminal(
      ["run", "--slot-count", "1", "--", "/usr/bin/tr", "a-z", "A-Z"], slave: slave, cwd: box.worktree, home: box.home)
    if suspend {
      let slot: SlotPaths = box.layout.slot(0)
      for _ in 0..<500 {
        if let g: ProcessIdentity = ((try? OwnerRecord.read(from: slot.owner)) ?? nil)?.group, !g.isStopped { break }
        try await Task.sleep(for: .milliseconds(20))
      }
      try await Task.sleep(for: .milliseconds(300))
      var ctrlZ: UInt8 = 0x1a
      _ = write(master, &ctrlZ, 1)
      try await Task.sleep(for: .milliseconds(300))
    }
    _ = "hello\n".withCString { (s: UnsafePointer<CChar>) -> Int in write(master, s, 6) }
    var eof: UInt8 = 4
    _ = write(master, &eof, 1)

    var output: [UInt8] = []
    var status: Int32 = 0
    var exited: Bool = false
    let deadline: ContinuousClock.Instant = ContinuousClock.now + .seconds(15)
    var chunk: [UInt8] = [UInt8](repeating: 0, count: 4096)
    while ContinuousClock.now < deadline {
      var fds: [pollfd] = [pollfd(fd: master, events: Int16(POLLIN), revents: 0)]
      if poll(&fds, 1, 100) > 0 {
        let n: Int = read(master, &chunk, chunk.count)
        if n > 0 { output += chunk[..<n] }
      }
      if waitpid(pid, &status, WNOHANG) == pid {
        exited = true
        break
      }
    }
    if !exited {
      _ = kill(-pid, SIGKILL)
      _ = waitpid(pid, &status, 0)
      for left in ProcessProbe.pids(withCwdUnder: realPath(box.layout.slot(0).tree).string) { kill(left, SIGKILL) }
    }
    #expect(exited)
    // After Ctrl-Z and the continue, macOS `tr` reports EINTR from its read and exits 1: it was continued, not left
    // stopped, which is what this case checks.
    if suspend { return }
    #expect(exited && status == 0)
    // `tr` upper-cases what it read; the terminal's own echo is lower case.
    #expect(String(decoding: output, as: UTF8.self).contains("HELLO"))
  }

  /// A prompt without a newline reaches the terminal while the build waits for input.
  @Test func promptShowsBeforeInput() async throws {
    let box: Sandbox = try await Sandbox()
    let master: Int32 = posix_openpt(O_RDWR | O_NOCTTY)
    #expect(master >= 0)
    defer { _ = close(master) }
    #expect(grantpt(master) == 0 && unlockpt(master) == 0)
    let pid: pid_t = try spawnOnTerminal(
      ["run", "--slot-count", "1", "--", "/bin/sh", "-c", "printf 'Continue? '; read a; echo \"got $a\""],
      slave: String(cString: ptsname(master)), cwd: box.worktree, home: box.home)
    defer {
      _ = kill(-pid, SIGKILL)
      var status: Int32 = 0
      _ = waitpid(pid, &status, 0)
      for left in ProcessProbe.pids(withCwdUnder: realPath(box.layout.slot(0).tree).string) { kill(left, SIGKILL) }
    }
    var output: [UInt8] = []
    var chunk: [UInt8] = [UInt8](repeating: 0, count: 4096)
    let deadline: ContinuousClock.Instant = ContinuousClock.now + .seconds(15)
    while ContinuousClock.now < deadline && !String(decoding: output, as: UTF8.self).contains("Continue? ") {
      var fds: [pollfd] = [pollfd(fd: master, events: Int16(POLLIN), revents: 0)]
      if poll(&fds, 1, 100) > 0 {
        let n: Int = read(master, &chunk, chunk.count)
        if n > 0 { output += chunk[..<n] }
      }
    }
    #expect(String(decoding: output, as: UTF8.self).contains("Continue? "))
  }
}

/// Reads the pty until `pid` exits or `seconds` pass; on timeout kills the session's processes and the slot's.
private func readUntilExit(
  _ master: Int32, pid: pid_t, box: Sandbox, seconds: Int = 15
) -> (output: String, status: Int32, exited: Bool) {
  var output: [UInt8] = []
  var status: Int32 = 0
  var chunk: [UInt8] = [UInt8](repeating: 0, count: 4096)
  let deadline: ContinuousClock.Instant = ContinuousClock.now + .seconds(seconds)
  while ContinuousClock.now < deadline {
    var fds: [pollfd] = [pollfd(fd: master, events: Int16(POLLIN), revents: 0)]
    if poll(&fds, 1, 100) > 0 {
      let n: Int = read(master, &chunk, chunk.count)
      if n > 0 { output += chunk[..<n] }
    }
    if waitpid(pid, &status, WNOHANG) == pid { return (String(decoding: output, as: UTF8.self), status, true) }
  }
  _ = kill(-pid, SIGKILL)
  _ = waitpid(pid, &status, 0)
  for left in ProcessProbe.pids(withCwdUnder: realPath(box.layout.slot(0).tree).string) { kill(left, SIGKILL) }
  return (String(decoding: output, as: UTF8.self), status, false)
}

extension CLITests {
  /// The terminal is decided by the controlling terminal, not stdin: a build that opens /dev/tty while roost's
  /// stdin is /dev/null (typed at a job-control shell) must get the terminal instead of stopping on SIGTTIN unseen.
  @Test func buildOpeningTheTerminalRunsWithStdinRedirected() async throws {
    let box: Sandbox = try await Sandbox()
    let master: Int32 = posix_openpt(O_RDWR | O_NOCTTY)
    defer { _ = close(master) }
    #expect(master >= 0 && grantpt(master) == 0 && unlockpt(master) == 0)
    let pid: pid_t = try spawnOnTerminal(
      ["run", "--slot-count", "1", "--", "/bin/sh", "-c", "read x </dev/tty; echo \"got $x\""],
      slave: String(cString: ptsname(master)), cwd: box.worktree, home: box.home,
      script: "set -m; \"$0\" \"$@\" </dev/null; exit $?")
    _ = "hi\n".withCString { (s: UnsafePointer<CChar>) -> Int in write(master, s, 3) }
    let r: (output: String, status: Int32, exited: Bool) = readUntilExit(master, pid: pid, box: box)
    #expect(r.exited && r.status == 0)
    #expect(r.output.contains("got hi"))
  }

  /// roost left in the background by a shell that exited (its group orphaned, not foreground) can neither stop
  /// itself nor hand the terminal over; a build stopped on reading it gets SIGHUP, as the kernel treats an orphaned
  /// stopped group, instead of being continued into the same stop forever.
  @Test func orphanedBackgroundRunEndsABuildStoppedOnTheTerminal() async throws {
    let box: Sandbox = try await Sandbox()
    let master: Int32 = posix_openpt(O_RDWR | O_NOCTTY)
    defer { _ = close(master) }
    #expect(master >= 0 && grantpt(master) == 0 && unlockpt(master) == 0)
    // The inner job-control shell puts roost in a background group and exits; the session leader stays.
    let pid: pid_t = try spawnOnTerminal(
      ["run", "--slot-count", "1", "--", "/bin/sh", "-c", "read x </dev/tty"], slave: String(cString: ptsname(master)),
      cwd: box.worktree, home: box.home, script: "sh -c 'set -m; \"$0\" \"$@\" &' \"$0\" \"$@\"; sleep 30")
    let slot: SlotPaths = box.layout.slot(0)
    var record: OwnerRecord? = nil
    for _ in 0..<500 where record?.group == nil {
      record = (try? OwnerRecord.read(from: slot.owner)) ?? nil
      try await Task.sleep(for: .milliseconds(20))
    }
    var ended: Bool = false
    for _ in 0..<100 {
      if let r: OwnerRecord = record, !r.runner.isAlive {
        ended = true
        break
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    if let r: OwnerRecord = record {
      _ = kill(r.runner.pid, SIGKILL)
      if let g: ProcessIdentity = r.group { _ = kill(-g.pid, SIGKILL) }
    }
    _ = kill(-pid, SIGKILL)
    var status: Int32 = 0
    _ = waitpid(pid, &status, 0)
    #expect(record?.group != nil)
    #expect(ended)
  }

  /// A script without job control that starts roost with `&` keeps its terminal: roost shares the script's group
  /// with stdin /dev/null, and handing the terminal to the build would stop or fail the script's own reads.
  @Test func backgroundedRunInAScriptLeavesTheTerminal() async throws {
    let box: Sandbox = try await Sandbox()
    let master: Int32 = posix_openpt(O_RDWR | O_NOCTTY)
    defer { _ = close(master) }
    #expect(master >= 0 && grantpt(master) == 0 && unlockpt(master) == 0)
    let pid: pid_t = try spawnOnTerminal(
      ["run", "--slot-count", "1", "--", "/bin/sleep", "2"], slave: String(cString: ptsname(master)),
      cwd: box.worktree, home: box.home, script: "\"$0\" \"$@\" & read y; echo \"got=$y\"; wait")
    let slot: SlotPaths = box.layout.slot(0)
    for _ in 0..<500 where ((try? OwnerRecord.read(from: slot.owner)) ?? nil)?.group == nil {
      try await Task.sleep(for: .milliseconds(20))
    }
    try await Task.sleep(for: .milliseconds(300))
    _ = "hi\n".withCString { (s: UnsafePointer<CChar>) -> Int in write(master, s, 3) }
    let r: (output: String, status: Int32, exited: Bool) = readUntilExit(master, pid: pid, box: box)
    #expect(r.exited)
    #expect(r.output.contains("got=hi"))
  }

  /// `echo | roost run …` at a job-control shell: roost is a job but not its group's leader (echo is), and its
  /// stdin is a pipe; the build that opens /dev/tty still gets the terminal.
  @Test func laterPipelineMemberOfAJobHandsTheTerminalOver() async throws {
    let box: Sandbox = try await Sandbox()
    let master: Int32 = posix_openpt(O_RDWR | O_NOCTTY)
    defer { _ = close(master) }
    #expect(master >= 0 && grantpt(master) == 0 && unlockpt(master) == 0)
    let pid: pid_t = try spawnOnTerminal(
      ["run", "--slot-count", "1", "--", "/bin/sh", "-c", "read x </dev/tty; echo \"got $x\""],
      slave: String(cString: ptsname(master)), cwd: box.worktree, home: box.home,
      script: "set -m; echo | \"$0\" \"$@\"; exit $?")
    _ = "hi\n".withCString { (s: UnsafePointer<CChar>) -> Int in write(master, s, 3) }
    let r: (output: String, status: Int32, exited: Bool) = readUntilExit(master, pid: pid, box: box)
    #expect(r.exited && r.status == 0)
    #expect(r.output.contains("got hi"))
  }

  /// From a pre-commit hook, git exports GIT_DIR and GIT_INDEX_FILE; roost's own git must ignore them (or it
  /// rejects the warm slot and checks the new one out into the commit's index), while the build still sees them.
  @Test func runFromPreCommitHookKeepsTheCommit() async throws {
    let box: Sandbox = try await Sandbox()
    let hook: FileDescriptor = try FileDescriptor.open(
      box.main.appending(".git/hooks/pre-commit"), .writeOnly, options: [.create, .truncate],
      permissions: [.ownerReadWriteExecute])
    try hook.closeAfter {
      _ = try hook.writeAll(
        "#!/bin/sh\nexec '\(binary)' run --slot-count 1 -- /bin/sh -c 'test -n \"$GIT_INDEX_FILE\"'\n".utf8)
    }
    let git: Git = Git(box.worktree, environment: box.environment)
    for round in ["one", "two"] {
      let fd: FileDescriptor = try FileDescriptor.open(
        box.worktree.appending("\(round).txt"), .writeOnly, options: [.create], permissions: [.ownerReadWrite])
      try fd.close()
      try await git.run(["add", "\(round).txt"])
      try await git.run(["commit", "-q", "-m", round])
      #expect(try await git.run(["show", "--name-only", "--format=", "HEAD"]) == "\(round).txt\n")
      if round == "one" {
        try FileDescriptor.open(
          realPath(box.layout.slot(0).tree).appending("marker"), .writeOnly, options: [.create],
          permissions: [.ownerReadWrite]
        ).close()
      }
    }
    #expect(access(realPath(box.layout.slot(0).tree).appending("marker").string, F_OK) == 0)
  }
}

extension CLITests {
  /// Once the build's group has the terminal, roost writes to it from the background: with `stty tostop` that must
  /// not stop roost on SIGTTOU and leave the build blocked on a full pipe. It fails if the pump's thread has
  /// SIGTTOU unblocked.
  @Test func outputReachesTheTerminalWithTostop() async throws {
    let box: Sandbox = try await Sandbox()
    let master: Int32 = posix_openpt(O_RDWR | O_NOCTTY)
    defer { _ = close(master) }
    #expect(master >= 0 && grantpt(master) == 0 && unlockpt(master) == 0)
    let pid: pid_t = try spawnOnTerminal(
      ["run", "--slot-count", "1", "--", "/bin/sh", "-c", "sleep 0.3; echo mask=$(ps -o blocked= -p $$ | tr -d ' '); i=0; while [ $i -lt 3000 ]; do echo line$i; i=$((i+1)); done; echo DONE"],
      slave: String(cString: ptsname(master)), cwd: box.worktree, home: box.home,
      script: "stty tostop; set -m; \"$0\" \"$@\"; exit $?")
    let r: (output: String, status: Int32, exited: Bool) = readUntilExit(master, pid: pid, box: box)
    #expect(r.exited && r.status == 0)
    #expect(r.output.contains("line2999") && r.output.contains("DONE"))
    // The build still starts with nothing blocked.
    #expect(r.output.contains("mask=0\r\n"))
  }
}

extension CLITests {
  /// `roost run -- … | head`: the reader goes away, so roost must end the build as a broken pipe would and release
  /// the slot, not die of SIGPIPE with the build still running in it.
  /// A build that ignores SIGPIPE gets EPIPE on its next write and ends as it chooses (here exit 9).
  @Test(arguments: [
    ("while :; do echo y; done", 128 + SIGPIPE),
    ("trap '' PIPE; i=0; while [ $i -lt 400 ]; do echo y || exit 9; sleep 0.01; i=$((i+1)); done", 9),
  ] as [(String, Int32)])
  func closedStdoutEndsTheBuildAndReleasesTheSlot(build: String, expected: Int32) async throws {
    let box: Sandbox = try await Sandbox()
    let out: (readEnd: FileDescriptor, writeEnd: FileDescriptor) = try FileDescriptor.pipe()
    let started: ContinuousClock.Instant = ContinuousClock.now
    let status: TerminationStatus = try await Subprocess.run(
      .path(.init(binary)), arguments: ["run", "--slot-count", "1", "--", "/bin/sh", "-c", build],
      environment: box.environment, workingDirectory: .init(box.worktree.string), input: .none,
      output: .fileDescriptor(.init(rawValue: out.writeEnd.rawValue), closeAfterSpawningProcess: true), error: .discarded
    ) { (_: Execution<NoInput, FileDescriptorOutput, DiscardedOutput>) async throws -> Void in
      var byte: UInt8 = 0
      while Darwin.read(out.readEnd.rawValue, &byte, 1) == 1 && byte != UInt8(ascii: "\n") {}
      try out.readEnd.close()
    }.terminationStatus
    #expect(status == .exited(expected))
    #expect(ContinuousClock.now - started < .seconds(3))
    let slot: SlotPaths = box.layout.slot(0)
    #expect(try OwnerRecord.read(from: slot.owner) == nil)
    #expect(ProcessProbe.pids(withCwdUnder: realPath(slot.tree).string).isEmpty)
  }
}
