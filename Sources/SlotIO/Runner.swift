import Darwin
import Dispatch
import SlotCore
import Subprocess
import SystemPackage

// ponytail: `Synchronization.Atomic` needs macOS 15 and the package targets 14; an aligned Int32 store is
// single-copy atomic on arm64 and x86_64, which is all the handlers need. Switch to Atomic when the floor is 15.
/// The build's pgid while it runs, for the signal handlers; 0 before spawn.
nonisolated(unsafe) private var forwardGroup: Int32 = 0
/// Signals that arrived while `forwardGroup` was 0, one byte each, for the run to forward once the pgid is known.
/// A pipe rather than a variable: a handler that read 0 just before the pgid was published may store its signal
/// after the run last looked, and the run reads the pipe for as long as the build runs. Never closed, so a late
/// handler cannot write to a reused descriptor.
nonisolated(unsafe) private var queuedSignals: (read: Int32, write: Int32) = (-1, -1)
private let forwardedSignals: [Int32] = [SIGINT, SIGTERM, SIGHUP]
// ponytail: the globals above serve one slot run at a time, so a process runs at most one; per-run
// forwarding state behind a registry if a host ever needs concurrent runs.
nonisolated(unsafe) private var slotRunActive: Bool = false
private let slotRunQueue: DispatchQueue = DispatchQueue(label: "roost.slot-run")

private struct RunnerError: Error, CustomStringConvertible {
  let description: String
  /// The build could not be started (for example, command not found): exits 127 like a shell.
  var spawnFailed: Bool = false
}

public enum Runner {
  /// The whole of `roost run`. Returns the process exit status.
  public static func run(
    command: [String], cwd: FilePath, config: Config, cacheRoot: FilePath, timeout: Duration?,
    afterRun: (SlotLayout, Config) async -> Void
  ) async -> Int32 {
    await run(
      command: command, cwd: cwd, config: config, cacheRoot: cacheRoot, timeout: timeout, afterRun: afterRun,
      stdout: .standardOutput, stderr: .standardError, mirrored: { (_: MirrorStats) in })
  }

  static func run(
    command: [String], cwd: FilePath, config: Config, cacheRoot: FilePath, timeout: Duration?,
    afterRun: (SlotLayout, Config) async -> Void, stdout: FileDescriptor, stderr: FileDescriptor,
    mirrored: (MirrorStats) -> Void
  ) async -> Int32 {
    guard !command.isEmpty else {
      say("roost: run needs a command after --", to: stderr)
      return 64
    }
    guard (1...64).contains(config.slotCount) else {
      say("roost: the slot count must be from 1 to 64", to: stderr)
      return 64
    }
    guard let tree: SourceTree = await SourceTreeLocator.locate(cwd: cwd),
      let head: String = try? await Git(tree.root).head()
    else { return await runInPlace(command, cwd: cwd, stdout: stdout, stderr: stderr) }
    // ponytail: a slot's artifacts may come from another tree, configuration, or target, so build-skipping runs
    // are refused outright; per-config, per-target provenance if agents ever need them.
    if command.contains("--skip-build") || command.contains("test-without-building") {
      say("roost: build-skipping runs are not supported in a shared slot; run the build and tests together", to: stderr)
      return 69
    }

    let claimed: Bool = slotRunQueue.sync { () -> Bool in
      if slotRunActive { return false }
      slotRunActive = true
      return true
    }
    guard claimed else {
      say("roost: another run is already active in this process", to: stderr)
      return 70
    }
    defer { slotRunQueue.sync { slotRunActive = false } }

    let layout: SlotLayout = SlotLayout(cacheRoot: cacheRoot, repoKey: RepoKey.make(mainRoot: tree.mainRoot.string))
    let status: Int32
    do {
      let lease: SlotLease = try await Acquire.lease(
        layout: layout, config: config, tree: tree, head: head, timeout: timeout,
        log: { (line: String) in say(line, to: stderr) })
      // The wait may be long and HEAD may move meanwhile; the slot follows the HEAD the mirrored files belong to.
      let current: String = try await Git(tree.root).head() ?? head
      status = try await runInSlot(
        lease, tree: tree, head: current, command: command, stdout: stdout, stderr: stderr, mirrored: mirrored)
    } catch AcquireError.timedOut {
      say("roost: timed out waiting for a free slot", to: stderr)
      return 75
    } catch let error as RunnerError where error.spawnFailed {
      say("roost: \(error)", to: stderr)
      return 127
    } catch {
      say("roost: \(error)", to: stderr)
      return 70
    }
    await afterRun(layout, config)
    return status
  }

  private static func runInPlace(_ command: [String], cwd: FilePath, stdout: FileDescriptor, stderr: FileDescriptor)
    async -> Int32
  {
    do {
      let result: ExecutionResult<Void, FileDescriptorOutput, FileDescriptorOutput> = try await Subprocess.run(
        executable(command[0], cwd: cwd.string), arguments: Arguments(Array(command.dropFirst())),
        workingDirectory: .init(cwd.string),
        input: .fileDescriptor(.standardInput, closeAfterSpawningProcess: false),
        output: .fileDescriptor(.init(rawValue: stdout.rawValue), closeAfterSpawningProcess: false),
        error: .fileDescriptor(.init(rawValue: stderr.rawValue), closeAfterSpawningProcess: false))
      return exitStatus(result.terminationStatus)
    } catch {
      say("roost: \(error)", to: stderr)
      return 127
    }
  }

  private static func runInSlot(
    _ lease: borrowing SlotLease, tree: SourceTree, head: String, command: [String], stdout: FileDescriptor,
    stderr: FileDescriptor, mirrored: (MirrorStats) -> Void
  ) async throws -> Int32 {
    let slot: SlotPaths = lease.slot
    let source: Git = Git(tree.root)
    // Recorded before any git runs in the slot: if `roost run` is SIGKILLed while `worktree add` checks out or a
    // reset runs, the dead-runner rule's cwd scan finds that git (its cwd is in the tree) and keeps the slot busy.
    guard let runner: ProcessIdentity = ProcessIdentity.of(getpid()) else { throw RunnerError(description: "no self") }
    var owner: OwnerRecord = OwnerRecord(
      runner: runner, group: nil, sourceRoot: tree.root.string, command: command, startedAt: Int(time(nil)))
    try owner.write(to: slot.owner)
    let slotRoot: FilePath = realPath(slot.root).appending("tree")
    do {
      try await ensureTree(slot, source: source, head: head)
      let slotGit: Git = Git(slotRoot)
      let slotHead: String? = try await slotGit.head()
      let tracked: Set<String> = Set(try await source.trackedAt(slotHead ?? head))
      mirrored(
        try Mirror.sync(
          sourceRoot: tree.root, slotTree: slotRoot, inputs: try await source.inputs(), trackedAtSlotHead: tracked,
          manifest: slot.manifest))
      // After the mirror: until it completes, the old HEAD is the only record of paths only it tracked.
      if slotHead != head {
        // The slot is leased and was free, so no git works in it: a lock here was left by a killed reset.
        let admin: Dir = try Dir.open(try await slotGit.gitDir())
        for lock in ["index.lock", "HEAD.lock"] { try? admin.remove(lock) }
        try await slotGit.resetMixed(to: head)
      }
    } catch {
      // Every git above has exited, but a hook may have left a writer behind.
      releaseOwner(&owner, slot: slot, tree: slotRoot)
      throw error
    }
    let saved: [(Int32, sigaction)] = installForwarding()
    defer { restoreHandlers(saved) }
    // ponytail: release is synchronous, so a cancelled task still completes it without a cancellation shield.
    defer {
      try? LastUse(sourceRoot: tree.root.string, head: head, usedAt: Int(time(nil))).write(to: slot.last)
      // The group is drained by now; a process that left it (setsid) and still works in the slot keeps it busy.
      releaseOwner(&owner, slot: slot, tree: slotRoot)
    }

    let mapper: PathMapper = PathMapper(
      sourceRoot: tree.root.string, slotRoot: slotRoot.string, callerCwd: tree.callerCwd.string,
      physical: physicalPath, exists: { (path: String) -> Bool in access(path, F_OK) == 0 })
    let mapped: [String] = mapper.mapArguments(command)
    let mappedCwd: String = mapper.mapCwd(tree.callerCwd.string)
    // An empty or fully ignored caller directory is not an input, so the mirror never creates it.
    if mappedCwd.hasPrefix(slotRoot.string + "/") {
      _ = try Dir.open(slotRoot).descend(FilePath(String(mappedCwd.dropFirst(slotRoot.string.count + 1))), create: true)
    }
    var options: PlatformOptions = PlatformOptions()
    options.processGroupID = 0
    options.preSpawnProcessConfigurator = { (attr: inout posix_spawnattr_t?, _: inout posix_spawn_file_actions_t?) in
      var flags: Int16 = 0
      posix_spawnattr_getflags(&attr, &flags)
      posix_spawnattr_setflags(&attr, flags | Int16(POSIX_SPAWN_START_SUSPENDED))
    }
    let rewriter: OutputRewriter = OutputRewriter(slotRoot: slotRoot.string, sourceRoot: tree.root.string)

    // Subprocess's `.sequence` output cannot be used: Darwin's waitid reports the START_SUSPENDED child as
    // exited, so Subprocess cancels its reads before the build writes anything. The pipes are ours instead.
    let (out, err, stop): (Pipe, Pipe, Pipe) = try Pipe.three()
    defer {
      out.closeRead()
      err.closeRead()
      stop.closeRead()
      stop.closeWrite()
    }
    // The controlling terminal, which stdin need not be (`</dev/null`, a pipe); -1 when there is none (the hook).
    let tty: CInt = open("/dev/tty", O_RDWR | O_NOCTTY | O_CLOEXEC)
    defer { if tty >= 0 { _ = Darwin.close(tty) } }
    var group: ProcessIdentity? = nil
    var spawned: Bool = false
    var handed: Bool = false
    let status: TerminationStatus
    do {
      status = try await Subprocess.run(
        executable(mapped[0], cwd: mappedCwd), arguments: Arguments(Array(mapped.dropFirst())),
        environment: .inherit.updating(["PWD": mappedCwd]), workingDirectory: .init(mappedCwd),
        platformOptions: options, input: .fileDescriptor(.standardInput, closeAfterSpawningProcess: false),
        output: .fileDescriptor(.init(rawValue: out.write), closeAfterSpawningProcess: true),
        error: .fileDescriptor(.init(rawValue: err.write), closeAfterSpawningProcess: true)
      ) { (execution: Execution<FileDescriptorInput, FileDescriptorOutput, FileDescriptorOutput>) async throws -> Void in
        spawned = true
        let pid: pid_t = execution.processIdentifier.value
        guard let leader: ProcessIdentity = ProcessIdentity.of(pid) else {
          throw RunnerError(description: "spawned build vanished")
        }
        group = leader
        owner.group = leader
        try owner.write(to: slot.owner)
        #if DEBUG
          // ponytail: test-only seam so a test can SIGKILL `roost run` while the build is still suspended.
          if getenv("ROOST_TEST_PAUSE_BEFORE_CONT") != nil { try? await Task.sleep(for: .seconds(60)) }
        #endif
        forwardGroup = pid
        forwardQueuedSignals(to: pid)
        handed = handTerminal(to: pid, tty: tty)
        _ = kill(pid, SIGCONT)
        let sources: [(CInt, FileDescriptor)] = [(out.read, stdout), (err.read, stderr)]
        let stopRead: CInt = stop.read
        async let pumped: Void = withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
          DispatchQueue.global().async {
            // Once the build's group has the terminal, these writes come from the background; with `stty tostop`
            // they would stop roost on SIGTTOU. Dispatch's worker threads happen to start with it blocked.
            withoutTTOU { pump(sources, rewriter: rewriter, stop: stopRead) }
            done.resume()
          }
        }
        // ponytail: 50 ms poll on the leader; a kqueue NOTE_EXIT wait if the latency ever matters.
        while leader.isAlive {
          try? await Task.sleep(for: .milliseconds(50))
          forwardQueuedSignals(to: pid)
          // A build stopped by job control (Ctrl-Z, or SIGTTIN while we lack the terminal): stop with it, as a shell
          // job would, so the shell regains the terminal; on `fg`, hand the terminal back and continue the build.
          guard tty >= 0, leader.isStopped else { continue }
          if handed { takeTerminalBack(tty) }
          _ = kill(getpid(), SIGTSTP)
          handed = handTerminal(to: pid, tty: tty)
          // Orphaned and without the terminal, roost cannot stop with the build, and a build stopped on reading the
          // terminal would stop again at once; end it as the kernel ends an orphaned stopped group.
          if !handed && ProcessProbe.ownGroupIsOrphaned() { _ = kill(-pid, SIGHUP) }
          _ = kill(-pid, SIGCONT)
        }
        Busy.terminate(leader)
        // The pgid may be reused once the leader is reaped; stop forwarding to it first.
        forwardGroup = 0
        _ = Darwin.write(stop.write, "x", 1)
        await pumped
      }.terminationStatus
    } catch {
      drain(group)
      if handed { takeTerminalBack(tty) }
      if !spawned { throw RunnerError(description: "\(error)", spawnFailed: true) }
      throw error
    }
    drain(group)
    if handed { takeTerminalBack(tty) }
    return exitStatus(status)
  }

  /// Creates `<slot>/tree` as a worktree at `head`, replacing whatever is there if it is not this slot's own
  /// detached worktree of this repo. A `tree` that is not a real directory (a symlink) is removed, never followed,
  /// and so is an invalid tree's `.git`.
  private static func ensureTree(_ slot: SlotPaths, source: Git, head: String) async throws {
    let root: Dir = try Dir.open(slot.root)
    switch try root.entry("tree") {
    case .directory?:
      if await isSlotWorktree(slot, source: source) { return }
      try root.removeTree("tree")
    case nil:
      break
    default:
      try root.removeTree("tree")
    }
    try await source.addWorktree(at: slot.tree, commit: head)
  }

  /// Whether `tree`'s git dir is a worktree admin dir of the source's repository (`<common>/worktrees/<id>`),
  /// that admin dir names `<slot>/tree/.git` as its worktree, and HEAD is detached. A `.git` that points at the
  /// main checkout or at another worktree fails, so a later reset cannot rewrite their HEAD or index.
  private static func isSlotWorktree(_ slot: SlotPaths, source: Git) async -> Bool {
    let tree: FilePath = realPath(slot.root).appending("tree")
    guard let common: FilePath = try? await source.commonDir(),
      let gitDir: FilePath = try? await Git(tree).gitDir(),
      realPath(gitDir).removingLastComponent() == realPath(common).appending("worktrees"),
      let link: [UInt8] = try? readAll(Dir.open(gitDir).openFile("gitdir"), limit: Int(PATH_MAX) + 1)
    else { return false }
    var named: String = String(decoding: link, as: UTF8.self)
    while named.last == "\n" { named.removeLast() }
    guard realPath(FilePath(named)) == tree.appending(".git"), (try? await Git(tree).head()) ?? nil != nil
    else { return false }
    return (try? await Git(tree).headIsDetached()) == true
  }

  /// Deletes owner.json, or keeps it marked `escaped` while processes still have their cwd in `tree`.
  private static func releaseOwner(_ owner: inout OwnerRecord, slot: SlotPaths, tree: FilePath) {
    if Busy.processes(under: tree).isEmpty {
      try? Dir.open(slot.root).remove("owner.json")
    } else {
      owner.escaped = true
      try? owner.write(to: slot.owner)
    }
  }

  private static func drain(_ group: ProcessIdentity?) {
    if let group { Busy.terminate(group) }
    forwardGroup = 0
  }

  /// Copies each source to its destination through its own rewriter until every source reaches EOF, or, once
  /// `stop` is readable, until nothing more is buffered: a process that left the group may hold a pipe open.
  /// After `stop`, each source gets at most one more read (up to a pipe's capacity), so a writer that left the
  /// group cannot keep `roost run` alive.
  private static func pump(_ sources: [(CInt, FileDescriptor)], rewriter: OutputRewriter, stop: CInt) {
    var rewriters: [OutputRewriter] = [OutputRewriter](repeating: rewriter, count: sources.count)
    var open: [Bool] = [Bool](repeating: true, count: sources.count)
    var stopping: Bool = false
    var buffer: [UInt8] = [UInt8](repeating: 0, count: 64 * 1024)
    var broken: [Bool] = [Bool](repeating: false, count: sources.count)
    while open.contains(true) {
      var fds: [pollfd] = sources.indices.map { (i: Int) -> pollfd in
        pollfd(fd: open[i] ? sources[i].0 : -1, events: Int16(POLLIN), revents: 0)
      }
      fds.append(pollfd(fd: stopping ? -1 : stop, events: Int16(POLLIN), revents: 0))
      let ready: Int32 = poll(&fds, nfds_t(fds.count), stopping ? 0 : -1)
      if ready < 0 && errno == EINTR { continue }
      if ready <= 0 { break }
      if fds[sources.count].revents != 0 { stopping = true }
      for i in sources.indices where open[i] && fds[i].revents != 0 {
        let n: Int = Darwin.read(sources[i].0, &buffer, buffer.count)
        if n < 0 && errno == EINTR { continue }
        if n <= 0 {
          open[i] = false
          continue
        }
        do {
          let bytes: [UInt8] = rewriters[i].feed(buffer[..<n])
          if !broken[i] { try sources[i].1.writeAll(bytes) }
        } catch let error as Errno where error == .brokenPipe {
          // A closed destination (`| head`): dropping our read end gives the build's next write its own SIGPIPE
          // or EPIPE, as if it wrote to the closed pipe itself. Swapping in /dev/null keeps the descriptor valid
          // for the caller's close. If that fails, the output is read and dropped instead.
          broken[i] = true
          let null: CInt = Darwin.open("/dev/null", O_RDONLY | O_CLOEXEC)
          if null >= 0 {
            if dup2(null, sources[i].0) >= 0 { open[i] = false }
            _ = Darwin.close(null)
          }
        } catch {}
        if stopping { open[i] = false }
      }
    }
    for i in sources.indices where !broken[i] { _ = try? sources[i].1.writeAll(rewriters[i].finish()) }
  }

  private static func executable(_ name: String, cwd: String) -> Executable {
    if name.hasPrefix("/") { return .path(.init(name)) }
    if name.contains("/") { return .path(.init(cwd + "/" + name)) }
    return .name(name)
  }

  private static func exitStatus(_ status: TerminationStatus) -> Int32 {
    switch status {
    case .exited(let code): return code
    case .signaled(let signal): return 128 + signal
    }
  }

  private static func say(_ line: String, to fd: FileDescriptor) {
    _ = try? fd.writeAll((line + "\n").utf8)
  }
}

/// Makes `pgid` the foreground group of the controlling terminal `tty`, if its foreground group is ours (an
/// interactive `roost run`); otherwise changes nothing. A build in its own group would otherwise get SIGTTIN on
/// reading the terminal. Returns whether the terminal was handed over. Ours must also be a job of its own (a
/// job-control shell put roost in a group other than its parent's, as leader or as `echo | roost run`) or have the
/// terminal on stdin: a script without job control runs `roost run … &` in its own foreground group with stdin
/// /dev/null, and keeps the terminal for itself.
private func handTerminal(to pgid: pid_t, tty: CInt) -> Bool {
  guard tty >= 0, tcgetpgrp(tty) == getpgrp(), getpgrp() != getpgid(getppid()) || isatty(0) != 0 else {
    return false
  }
  return withoutTTOU { tcsetpgrp(tty, pgid) == 0 }
}

private func takeTerminalBack(_ tty: CInt) { _ = withoutTTOU { tcsetpgrp(tty, getpgrp()) } }

/// tcsetpgrp, or a write with `tostop` set, from a background group raises SIGTTOU unless it is blocked.
private func withoutTTOU<T>(_ body: () -> T) -> T {
  var block: sigset_t = sigset_t()
  var old: sigset_t = sigset_t()
  sigemptyset(&block)
  sigaddset(&block, SIGTTOU)
  pthread_sigmask(SIG_BLOCK, &block, &old)
  defer { pthread_sigmask(SIG_SETMASK, &old, nil) }
  return body()
}

/// Returns the replaced actions. A signal already ignored (`nohup`) stays ignored.
private func installForwarding() -> [(Int32, sigaction)] {
  // Touching both globals here initializes them before any handler can run; the handlers only read them.
  forwardGroup = 0
  if queuedSignals.read < 0 {
    var fds: [CInt] = [-1, -1]
    if pipe(&fds) == 0 {
      for fd in fds {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
      }
      queuedSignals = (fds[0], fds[1])
    }
  }
  // Left over from an earlier run in this process.
  var byte: UInt8 = 0
  while queuedSignals.read >= 0 && Darwin.read(queuedSignals.read, &byte, 1) == 1 {}
  var saved: [(Int32, sigaction)] = []
  for sig in forwardedSignals {
    var old: sigaction = sigaction()
    guard sigaction(sig, nil, &old) == 0, !isIgnored(old) else { continue }
    var action: sigaction = sigaction()
    action.__sigaction_u.__sa_handler = { (sig: Int32) in
      // kill may set errno under the interrupted code's errno check.
      let savedErrno: Int32 = errno
      let pgid: Int32 = forwardGroup
      if pgid > 0 {
        _ = kill(-pgid, sig)
      } else {
        var byte: UInt8 = UInt8(truncatingIfNeeded: sig)
        _ = write(queuedSignals.write, &byte, 1)
      }
      errno = savedErrno
    }
    sigemptyset(&action.sa_mask)
    action.sa_flags = SA_RESTART
    if sigaction(sig, &action, &old) == 0 { saved.append((sig, old)) }
  }
  // A write to a closed stdout must fail with EPIPE, not kill roost before it drains the build's group. The build
  // is spawned with default dispositions.
  var ignore: sigaction = sigaction()
  ignore.__sigaction_u.__sa_handler = SIG_IGN
  sigemptyset(&ignore.sa_mask)
  var old: sigaction = sigaction()
  if sigaction(SIGPIPE, &ignore, &old) == 0 { saved.append((SIGPIPE, old)) }
  return saved
}

/// Sends `pgid`'s group the signals queued while it was unknown.
private func forwardQueuedSignals(to pgid: pid_t) {
  var byte: UInt8 = 0
  while queuedSignals.read >= 0 && Darwin.read(queuedSignals.read, &byte, 1) == 1 { _ = kill(-pgid, Int32(byte)) }
}

private func isIgnored(_ action: sigaction) -> Bool {
  guard let handler: @convention(c) (Int32) -> Void = action.__sigaction_u.__sa_handler else { return false }
  return unsafeBitCast(handler, to: Int.self) == unsafeBitCast(SIG_IGN, to: Int.self)
}

private func restoreHandlers(_ saved: [(Int32, sigaction)]) {
  for (sig, action) in saved {
    var old: sigaction = action
    sigaction(sig, &old, nil)
  }
}

/// A close-on-exec pipe whose ends are closed explicitly.
private struct Pipe {
  let read: CInt
  let write: CInt

  init() throws(Errno) {
    var fds: [CInt] = [-1, -1]
    if pipe(&fds) != 0 { throw Errno(rawValue: errno) }
    for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
    read = fds[0]
    write = fds[1]
  }

  func closeRead() { _ = Darwin.close(read) }
  func closeWrite() { _ = Darwin.close(write) }

  /// Creates three pipes, closing the ones already made if a later one fails (EMFILE), so none leak.
  static func three() throws -> (Pipe, Pipe, Pipe) {
    var made: [Pipe] = []
    do {
      while made.count < 3 { made.append(try Pipe()) }
    } catch {
      for p in made {
        p.closeRead()
        p.closeWrite()
      }
      throw error
    }
    return (made[0], made[1], made[2])
  }
}
