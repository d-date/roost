import SlotCore
import SystemPackage

public struct SlotStatus: Sendable, Equatable {
  public let slot: Int
  public let busy: Bool
  /// The slot directory plus its DerivedData folders.
  public let bytes: Int64
  /// The holder's source tree while busy, else the last user's.
  public let sourceRoot: String?
  public let usedAt: Int?
}

extension SlotLayout {
  /// Every slot on disk, busy or free by the same rule `run` and `gc` use.
  public func status(derivedDataRoot: FilePath) async throws -> [SlotStatus] {
    try await GC.measure(layout: self, derivedDataRoot: derivedDataRoot).map { (c: GC.Candidate) -> SlotStatus in
      let last: LastUse? = (try? LastUse.read(from: c.paths.last)) ?? nil
      var holder: OwnerRecord? = nil
      let busy: Bool
      if let lease: SlotLease = try SlotLease(tryLocking: c.paths) {
        if case .busy(let record) = Busy.check(lease.slot) {
          busy = true
          holder = record
        } else {
          busy = false
        }
      } else {
        busy = true
        holder = (try? OwnerRecord.read(from: c.paths.owner)) ?? nil
      }
      return SlotStatus(
        slot: c.paths.index, busy: busy, bytes: c.bytes, sourceRoot: holder?.sourceRoot ?? last?.sourceRoot,
        usedAt: last?.usedAt)
    }
  }
}
