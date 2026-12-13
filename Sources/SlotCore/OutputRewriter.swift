/// Replaces the slot tree path with the source root in streamed output. Each `feed` emits every byte that cannot
/// belong to a pending match, so prompts without a newline show at once; only a possible partial match, or a full
/// match still waiting for the byte that decides its boundary, is held back (at most `slotRoot`'s length).
public struct OutputRewriter: Sendable {
    private let slotBytes: [UInt8]
    private let sourceBytes: [UInt8]
    private var held: [UInt8] = []

    public init(slotRoot: String, sourceRoot: String) {
        self.slotBytes = Array(slotRoot.utf8)
        self.sourceBytes = Array(sourceRoot.utf8)
    }

    public mutating func feed(_ chunk: some Collection<UInt8>) -> [UInt8] {
        held.append(contentsOf: chunk)
        var out: [UInt8] = []
        var i: Int = 0
        while i < held.count {
            let rest: Int = held.count - i
            // A prefix of the slot path, or the whole of it, reaching the end: the next byte decides.
            if rest <= slotBytes.count && held[i...].elementsEqual(slotBytes[0..<rest]) { break }
            if held[i...].starts(with: slotBytes) && isBoundary(held[i + slotBytes.count]) {
                out.append(contentsOf: sourceBytes)
                i += slotBytes.count
                continue
            }
            out.append(held[i])
            i += 1
        }
        held.removeFirst(i)
        return out
    }

    /// The end of the stream is a boundary, so a held full match is replaced.
    public mutating func finish() -> [UInt8] {
        let result: [UInt8] = held == slotBytes ? sourceBytes : held
        held.removeAll()
        return result
    }

    private func isBoundary(_ b: UInt8) -> Bool {
        // /, :, ', ", ), whitespace (space, tab, \n, \r)
        switch b {
        case UInt8(ascii: "/"), UInt8(ascii: ":"),
             UInt8(ascii: "'"), UInt8(ascii: "\""),
             UInt8(ascii: ")"),
             UInt8(ascii: " "), UInt8(ascii: "\t"),
             UInt8(ascii: "\n"), UInt8(ascii: "\r"):
            return true
        default:
            return false
        }
    }
}
