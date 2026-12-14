import SlotCore
import SystemPackage

enum AcquireError: Error, Equatable {
  case timedOut
}

enum Acquire {
  /// Leases a free slot, preferring warm ones (see `SlotPick`), creating a new slot only when every
  /// existing one is busy. Retries once per second; `timeout` nil waits forever.
  static func lease(
    layout: SlotLayout, config: Config, tree: SourceTree, head: String, timeout: Duration?,
    log: @Sendable (String) -> Void
  ) async throws -> SlotLease {
    let deadline: ContinuousClock.Instant? = timeout.map { (t: Duration) -> ContinuousClock.Instant in
      ContinuousClock.now + t
    }
    let sourceRoot: String = tree.root.string
    var announced: Bool = false
    while true {
      let existing: [Int] = try layout.existingSlots().filter { (k: Int) -> Bool in k < config.slotCount }
      var snapshots: [SlotSnapshot] = []
      for k in existing {
        snapshots.append(await snapshot(layout.slot(k), head: head, git: Git(tree.root)))
      }
      let missing: [Int] = (0..<config.slotCount).filter { (k: Int) -> Bool in !existing.contains(k) }
      for k in SlotPick.order(snapshots, sourceRoot: sourceRoot) + missing {
        if missing.contains(k) { try layout.create(k) }
        guard let lease: SlotLease = try SlotLease(tryLocking: layout.slot(k)) else { continue }
        if Busy.check(lease.slot) == .free { return lease }
      }
      if !announced {
        announced = true
        log(holders(layout, count: config.slotCount))
      }
      let now: ContinuousClock.Instant = ContinuousClock.now
      if let deadline {
        if now >= deadline { throw AcquireError.timedOut }
        try await Task.sleep(for: min(.seconds(1), deadline - now))
      } else {
        try await Task.sleep(for: .seconds(1))
      }
    }
  }

  private static func snapshot(_ slot: SlotPaths, head: String, git: Git) async -> SlotSnapshot {
    guard let last: LastUse = (try? LastUse.read(from: slot.last)) ?? nil else {
      return SlotSnapshot(index: slot.index, lastSourceRoot: nil, lastUsed: 0, distance: nil)
    }
    var distance: Int? = nil
    if (try? await git.isAncestor(last.head, of: head)) == true {
      distance = try? await git.distance(from: last.head, to: head)
    }
    return SlotSnapshot(index: slot.index, lastSourceRoot: last.sourceRoot, lastUsed: last.usedAt, distance: distance)
  }

  private static func holders(_ layout: SlotLayout, count: Int) -> String {
    let names: [String] = (0..<count).map { (k: Int) -> String in
      guard let owner: OwnerRecord = (try? OwnerRecord.read(from: layout.slot(k).owner)) ?? nil else {
        return "slot-\(k)"
      }
      return "slot-\(k) (\(owner.sourceRoot): \(owner.command.joined(separator: " ")))"
    }
    return "roost: all \(count) slots busy, waiting for " + names.joined(separator: ", ")
  }
}
