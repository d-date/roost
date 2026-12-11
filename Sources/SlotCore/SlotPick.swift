public struct SlotSnapshot: Sendable, Equatable {
  public let index: Int
  public let lastSourceRoot: String?
  public let lastUsed: Int
  /// Commits from the slot's last HEAD to the current HEAD, when the last HEAD is an ancestor.
  public let distance: Int?

  public init(index: Int, lastSourceRoot: String?, lastUsed: Int, distance: Int?) {
    self.index = index
    self.lastSourceRoot = lastSourceRoot
    self.lastUsed = lastUsed
    self.distance = distance
  }
}

public enum SlotPick {
  /// Same source root first, then smallest known distance, then least recently used; ties by index.
  public static func order(_ slots: [SlotSnapshot], sourceRoot: String) -> [Int] {
    func key(_ s: SlotSnapshot) -> (Int, Int, Int, Int) {
      (s.lastSourceRoot == sourceRoot ? 0 : 1, s.distance ?? Int.max, s.lastUsed, s.index)
    }
    return slots.sorted { (a: SlotSnapshot, b: SlotSnapshot) -> Bool in key(a) < key(b) }.map(\.index)
  }
}
