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

@Test func longLineIsFlushedAtLimit() {
    var r = OutputRewriter(slotRoot: "/c/s/tree", sourceRoot: "/w", maxLineBytes: 16)
    let input: [UInt8] = Array(repeating: UInt8(ascii: "="), count: 40)
    // Holds back slotRoot.count - 1 bytes that could start a match.
    let fed: [UInt8] = r.feed(input)
    let tail: [UInt8] = r.finish()
    #expect(fed.count == 32)
    #expect(tail.count == 8)
    #expect(fed + tail == input)
}

@Test(arguments: [
    ("==================== /c/s/tree/f", "==================== /w/f"),
    ("==================== /c/s/treeX=======", "==================== /c/s/treeX======="),
])
func forcedFlushDoesNotCutAMatch(_ input: String, _ expected: String) {
    var r = OutputRewriter(slotRoot: "/c/s/tree", sourceRoot: "/w", maxLineBytes: 16)
    let out: [UInt8] = r.feed(Array(input.utf8)) + r.finish()
    #expect(String(decoding: out, as: UTF8.self) == expected)
}
