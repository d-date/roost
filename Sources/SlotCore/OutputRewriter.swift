public struct OutputRewriter: Sendable {
    private let slotBytes: [UInt8]
    private let sourceBytes: [UInt8]
    private let maxLineBytes: Int
    // Buffer of bytes held back (at most slotBytes.count - 1 bytes from tail that could start a match)
    private var held: [UInt8] = []

    public init(slotRoot: String, sourceRoot: String, maxLineBytes: Int = 65_536) {
        self.slotBytes = Array(slotRoot.utf8)
        self.sourceBytes = Array(sourceRoot.utf8)
        self.maxLineBytes = maxLineBytes
    }

    public mutating func feed(_ chunk: some Collection<UInt8>) -> [UInt8] {
        held.append(contentsOf: chunk)
        return flush(final: false)
    }

    public mutating func finish() -> [UInt8] {
        let result = flush(final: true)
        held.removeAll()
        return result
    }

    private mutating func flush(final: Bool) -> [UInt8] {
        var out: [UInt8] = []
        let tailRoom = slotBytes.count - 1  // max bytes that could be a partial prefix

        while true {
            // Find safe flush boundary: last \n in held, or force-flush if held exceeds maxLineBytes
            let safeEnd: Int
            if final {
                safeEnd = held.count
            } else if let lastNL = held.lastIndex(of: UInt8(ascii: "\n")) {
                safeEnd = lastNL + 1
            } else if held.count > maxLineBytes + tailRoom {
                // Force flush, keeping only tailRoom bytes and any match that crosses or ends at the cut,
                // so the byte after it is still seen by the boundary check
                safeEnd = cutBefore(held.count - tailRoom)
            } else {
                break
            }

            if safeEnd == 0 { break }

            let chunk = Array(held[0..<safeEnd])
            held.removeFirst(safeEnd)
            out.append(contentsOf: rewrite(chunk))
        }
        return out
    }

    /// Moves `end` back to the start of the earliest (possibly partial) match that does not end before it.
    private func cutBefore(_ end: Int) -> Int {
        for p in max(0, end - slotBytes.count)..<end {
            let n: Int = min(slotBytes.count, held.count - p)
            if held[p..<(p + n)].elementsEqual(slotBytes[0..<n]) { return p }
        }
        return end
    }

    // Rewrite all occurrences of slotBytes in buf where the next byte is a valid boundary.
    private func rewrite(_ buf: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(buf.count)
        var i = buf.startIndex

        while i < buf.endIndex {
            // Try to match slotBytes at position i
            if buf[i...].starts(with: slotBytes) {
                let after = i + slotBytes.count
                if after == buf.endIndex || isBoundary(buf[after]) {
                    // Replace with sourceBytes
                    out.append(contentsOf: sourceBytes)
                    i = after
                    continue
                }
            }
            out.append(buf[i])
            i += 1
        }
        return out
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
