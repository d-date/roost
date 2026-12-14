import Darwin

/// A process named by pid plus start time, so a reused pid is never mistaken for it.
struct ProcessIdentity: Sendable, Equatable {
  let pid: pid_t
  let startSeconds: Int
  let startMicros: Int32

  static func of(_ pid: pid_t) -> ProcessIdentity? {
    kinfo(pid).map { (info: kinfo_proc) -> ProcessIdentity in
      ProcessIdentity(
        pid: pid, startSeconds: info.kp_proc.p_starttime.tv_sec, startMicros: info.kp_proc.p_starttime.tv_usec)
    }
  }

  /// The process exists with the recorded start time and has not exited.
  /// A zombie counts as gone: it can no longer touch the slot.
  var isAlive: Bool { state.map { (s: CChar) -> Bool in Int32(s) != SZOMB } ?? false }

  var isStopped: Bool { state.map { (s: CChar) -> Bool in Int32(s) == SSTOP } ?? false }

  /// `p_stat` of the process, or nil when no process with this identity exists.
  private var state: CChar? {
    guard let info: kinfo_proc = kinfo(pid),
      info.kp_proc.p_starttime.tv_sec == startSeconds, info.kp_proc.p_starttime.tv_usec == startMicros
    else { return nil }
    return info.kp_proc.p_stat
  }
}

enum ProcessProbe {
  /// Whether any live (non-zombie) process has process group `pgid`.
  /// A failed query answers true, so an error never frees a slot.
  static func groupHasMembers(_ pgid: pid_t) -> Bool {
    members(ofGroup: pgid).map { (m: [kinfo_proc]) -> Bool in !m.isEmpty } ?? true
  }

  /// Whether every other live member of this process's group is one of its ancestors (a shell or `make` waiting
  /// on it), so no pipeline sibling shares the group. A failed query answers false.
  static func groupHoldsOnlyAncestors() -> Bool {
    guard let members: [kinfo_proc] = members(ofGroup: getpgrp()) else { return false }
    var ancestors: Set<pid_t> = [getpid()]
    var pid: pid_t = getpid()
    while pid > 1, let info: kinfo_proc = kinfo(pid) {
      pid = info.kp_eproc.e_ppid
      ancestors.insert(pid)
    }
    return members.allSatisfy { (p: kinfo_proc) -> Bool in ancestors.contains(p.kp_proc.p_pid) }
  }

  /// Whether this process's group is orphaned: no member has a parent in another group of the same session, so
  /// the kernel discards a stop signal sent to it. A failed query answers false.
  static func ownGroupIsOrphaned() -> Bool {
    let pgid: pid_t = getpgrp()
    let session: pid_t = getsid(0)
    guard let members: [kinfo_proc] = members(ofGroup: pgid) else { return false }
    return !members.contains { (p: kinfo_proc) -> Bool in
      getpgid(p.kp_eproc.e_ppid) != pgid && getsid(p.kp_eproc.e_ppid) == session
    }
  }

  /// Live (non-zombie) members of process group `pgid`, or nil when the query fails.
  private static func members(ofGroup pgid: pid_t) -> [kinfo_proc]? {
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PGRP, pgid]
    let stride: Int = MemoryLayout<kinfo_proc>.stride
    for _ in 0..<4 {
      var size: Int = 0
      guard sysctl(&mib, 4, nil, &size, nil, 0) == 0 else { return nil }
      var procs: [kinfo_proc] = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 8)
      size = procs.count * stride
      if sysctl(&mib, 4, &procs, &size, nil, 0) != 0 {
        if errno == ENOMEM { continue }
        return nil
      }
      return procs.prefix(size / stride).filter { (p: kinfo_proc) -> Bool in Int32(p.kp_proc.p_stat) != SZOMB }
    }
    return nil
  }

  /// Pids whose current directory is `path` or below it. `path` must be resolved (no symlinks).
  /// Processes this user may not inspect are skipped.
  static func pids(withCwdUnder path: String) -> [pid_t] {
    let count: Int32 = proc_listallpids(nil, 0)
    guard count > 0 else { return [] }
    var pids: [pid_t] = [pid_t](repeating: 0, count: Int(count) + 64)
    let found: Int32 = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
    guard found > 0 else { return [] }
    let prefix: String = path + "/"
    var result: [pid_t] = []
    for pid in pids.prefix(Int(found)) where pid > 0 {
      var info: proc_vnodepathinfo = proc_vnodepathinfo()
      let size: Int32 = Int32(MemoryLayout<proc_vnodepathinfo>.size)
      guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { continue }
      let cwd: String = withUnsafeBytes(of: &info.pvi_cdir.vip_path) { (raw: UnsafeRawBufferPointer) -> String in
        String(decoding: raw.prefix { (b: UInt8) -> Bool in b != 0 }, as: UTF8.self)
      }
      if cwd == path || cwd.hasPrefix(prefix) { result.append(pid) }
    }
    return result
  }
}

private func kinfo(_ pid: pid_t) -> kinfo_proc? {
  var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
  var info: kinfo_proc = kinfo_proc()
  var size: Int = MemoryLayout<kinfo_proc>.stride
  guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
  return info
}
