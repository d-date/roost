import Testing
@testable import SlotCore

@Test func pickPrefersSameTreeThenClosestThenLRU() {
  let s: [SlotSnapshot] = [
    SlotSnapshot(index: 0, lastSourceRoot: "/b", lastUsed: 5, distance: 2),
    SlotSnapshot(index: 1, lastSourceRoot: "/a", lastUsed: 9, distance: nil),
    SlotSnapshot(index: 2, lastSourceRoot: "/c", lastUsed: 1, distance: nil),
    SlotSnapshot(index: 3, lastSourceRoot: nil, lastUsed: 0, distance: 0),
  ]
  #expect(SlotPick.order(s, sourceRoot: "/a") == [1, 3, 0, 2])
}

@Test func pickBreaksTiesByIndex() {
  let s: [SlotSnapshot] = [
    SlotSnapshot(index: 2, lastSourceRoot: "/b", lastUsed: 1, distance: nil),
    SlotSnapshot(index: 0, lastSourceRoot: "/c", lastUsed: 1, distance: nil),
  ]
  #expect(SlotPick.order(s, sourceRoot: "/a") == [0, 2])
}
