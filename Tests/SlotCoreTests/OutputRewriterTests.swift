import Testing
@testable import SlotCore

@Test func rewritesAtBoundariesOnly() {
    var r = OutputRewriter(slotRoot: "/c/s/tree", sourceRoot: "/w")
    let out = r.feed(Array("/c/s/tree/A.swift:3: error\n'/c/s/tree' /c/s/treeX\n".utf8)) + r.finish()
    #expect(String(decoding: out, as: UTF8.self) == "/w/A.swift:3: error\n'/w' /c/s/treeX\n")
}

@Test func rewritesAcrossSplitChunksAndFlushesTail() {
    var r = OutputRewriter(slotRoot: "/c/s/tree", sourceRoot: "/w")
    var out: [UInt8] = r.feed(Array("x /c/s/tr".utf8))
    out += r.feed(Array("ee/ä b.swift".utf8)) + r.finish()
    #expect(String(decoding: out, as: UTF8.self) == "x /w/ä b.swift")
}

@Test func longLineWithoutAMatchIsNotHeld() {
    var r = OutputRewriter(slotRoot: "/c/s/tree", sourceRoot: "/w")
    let input: [UInt8] = Array(repeating: UInt8(ascii: "="), count: 40)
    #expect(r.feed(input) == input)
    #expect(r.finish().isEmpty)
}

@Test(arguments: [
    ("==================== /c/s/tree/f", "==================== /w/f"),
    ("==================== /c/s/treeX=======", "==================== /c/s/treeX======="),
])
func forcedFlushDoesNotCutAMatch(_ input: String, _ expected: String) {
    var r = OutputRewriter(slotRoot: "/c/s/tree", sourceRoot: "/w")
    let out: [UInt8] = r.feed(Array(input.utf8)) + r.finish()
    #expect(String(decoding: out, as: UTF8.self) == expected)
    // Fed one byte at a time, every split point is a feed boundary.
    var bytewise = OutputRewriter(slotRoot: "/c/s/tree", sourceRoot: "/w")
    var split: [UInt8] = []
    for b in input.utf8 { split += bytewise.feed([b]) }
    split += bytewise.finish()
    #expect(String(decoding: split, as: UTF8.self) == expected)
}

@Test func promptWithoutNewlineIsEmittedAtOnce() {
    var r = OutputRewriter(slotRoot: "/c/s/tree", sourceRoot: "/w")
    #expect(String(decoding: r.feed(Array("Continue? ".utf8)), as: UTF8.self) == "Continue? ")
    #expect(r.finish().isEmpty)
}

@Test func slotPathSplitAcrossFeedsIsRewritten() {
    var r = OutputRewriter(slotRoot: "/c/s/tree", sourceRoot: "/w")
    #expect(String(decoding: r.feed(Array("at /c/s".utf8)), as: UTF8.self) == "at ")
    #expect(String(decoding: r.feed(Array("/tree".utf8)), as: UTF8.self) == "")
    #expect(String(decoding: r.feed(Array(": ok".utf8)), as: UTF8.self) == "/w: ok")
}

@Test(arguments: [("/c/s/tr", "ap"), ("/c/s/tree", "X")])
func heldPrefixIsReleasedUnchangedWhenNotAMatch(_ first: String, _ second: String) {
    var r = OutputRewriter(slotRoot: "/c/s/tree", sourceRoot: "/w")
    #expect(String(decoding: r.feed(Array(("x " + first).utf8)), as: UTF8.self) == "x ")
    #expect(String(decoding: r.feed(Array(second.utf8)), as: UTF8.self) == first + second)
}
