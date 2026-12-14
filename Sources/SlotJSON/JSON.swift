public struct JSONError: Error, Equatable {
    public let offset: Int
    public let reason: String
}

public enum JSON {
    public static func parse(_ bytes: [UInt8]) throws(JSONError) -> JSONValue {
        var p: Parser = Parser(bytes: bytes)
        let v: JSONValue = try p.parseValue()
        p.skipWhitespace()
        guard p.pos == bytes.count else {
            throw JSONError(offset: p.pos, reason: "trailing content")
        }
        return v
    }

    public static func serialize(_ value: JSONValue) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(64)
        serializeInto(value, &out)
        return out
    }
}

// MARK: - Parser

private struct Parser {
    // ponytail: recursive descent; a debug build overflowed a 512 KiB thread stack near 400 levels, so the
    // cap stays well below that. Hook input and config nest a few levels. Go iterative if deeper input matters.
    static let maxDepth: Int = 128

    let bytes: [UInt8]
    var pos: Int = 0
    var depth: Int = 0

    init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    var current: UInt8? { pos < bytes.count ? bytes[pos] : nil }

    mutating func skipWhitespace() {
        while let b: UInt8 = current, b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
            pos += 1
        }
    }

    mutating func parseValue() throws(JSONError) -> JSONValue {
        skipWhitespace()
        guard let b: UInt8 = current else { throw JSONError(offset: pos, reason: "unexpected end of input") }
        switch b {
        case UInt8(ascii: "n"): return try parseLiteral("null", value: .null)
        case UInt8(ascii: "t"): return try parseLiteral("true", value: .bool(true))
        case UInt8(ascii: "f"): return try parseLiteral("false", value: .bool(false))
        case UInt8(ascii: "\""): return .string(try parseString())
        case UInt8(ascii: "["): return .array(try parseArray())
        case UInt8(ascii: "{"): return .object(try parseObject())
        default: return .number(try parseNumber())
        }
    }

    mutating func parseLiteral(_ literal: StaticString, value: JSONValue) throws(JSONError) -> JSONValue {
        let utf8: UnsafeBufferPointer<UInt8> = literal.utf8Start.withMemoryRebound(to: UInt8.self, capacity: literal.utf8CodeUnitCount) {
            UnsafeBufferPointer(start: $0, count: literal.utf8CodeUnitCount)
        }
        for b: UInt8 in utf8 {
            guard pos < bytes.count, bytes[pos] == b else {
                throw JSONError(offset: pos, reason: "invalid literal")
            }
            pos += 1
        }
        return value
    }

    mutating func parseString() throws(JSONError) -> String {
        pos += 1 // consume opening quote
        var result: [UInt8] = []
        result.reserveCapacity(16)
        while let b: UInt8 = current {
            if b < 0x20 {
                throw JSONError(offset: pos, reason: "control character in string")
            }
            if b == UInt8(ascii: "\"") {
                pos += 1
                // ponytail: String(validating:) needs macOS 15; a lossy decode that round-trips was valid UTF-8.
                let string: String = String(decoding: result, as: UTF8.self)
                guard string.utf8.elementsEqual(result) else { throw JSONError(offset: pos, reason: "invalid UTF-8") }
                return string
            }
            if b == UInt8(ascii: "\\") {
                pos += 1
                guard let esc: UInt8 = current else {
                    throw JSONError(offset: pos, reason: "unexpected end after backslash")
                }
                pos += 1
                switch esc {
                case UInt8(ascii: "\""): result.append(UInt8(ascii: "\""))
                case UInt8(ascii: "\\"): result.append(UInt8(ascii: "\\"))
                case UInt8(ascii: "/"): result.append(UInt8(ascii: "/"))
                case UInt8(ascii: "b"): result.append(0x08)
                case UInt8(ascii: "f"): result.append(0x0C)
                case UInt8(ascii: "n"): result.append(0x0A)
                case UInt8(ascii: "r"): result.append(0x0D)
                case UInt8(ascii: "t"): result.append(0x09)
                case UInt8(ascii: "u"):
                    let codeUnit: UInt16 = try parseHex4()
                    // Check for surrogate pair
                    if codeUnit >= 0xD800 && codeUnit <= 0xDFFF {
                        // High surrogate: must be followed by \uXXXX low surrogate
                        guard codeUnit <= 0xDBFF else {
                            throw JSONError(offset: pos, reason: "lone low surrogate")
                        }
                        guard pos + 1 < bytes.count,
                              bytes[pos] == UInt8(ascii: "\\"),
                              bytes[pos + 1] == UInt8(ascii: "u") else {
                            throw JSONError(offset: pos, reason: "lone high surrogate")
                        }
                        pos += 2
                        let low: UInt16 = try parseHex4()
                        guard low >= 0xDC00 && low <= 0xDFFF else {
                            throw JSONError(offset: pos, reason: "invalid surrogate pair")
                        }
                        let scalar: UInt32 = 0x10000 + (UInt32(codeUnit - 0xD800) << 10) + UInt32(low - 0xDC00)
                        guard let us: Unicode.Scalar = Unicode.Scalar(scalar) else {
                            throw JSONError(offset: pos, reason: "invalid code point")
                        }
                        encodeUTF8Scalar(us, into: &result)
                    } else {
                        guard let us: Unicode.Scalar = Unicode.Scalar(codeUnit) else {
                            throw JSONError(offset: pos, reason: "invalid code unit")
                        }
                        encodeUTF8Scalar(us, into: &result)
                    }
                default:
                    throw JSONError(offset: pos, reason: "invalid escape sequence")
                }
            } else {
                result.append(b)
                pos += 1
            }
        }
        throw JSONError(offset: pos, reason: "unterminated string")
    }

    mutating func parseHex4() throws(JSONError) -> UInt16 {
        var value: UInt16 = 0
        for _ in 0..<4 {
            guard let b: UInt8 = current else {
                throw JSONError(offset: pos, reason: "unexpected end in unicode escape")
            }
            pos += 1
            let digit: UInt16
            switch b {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = UInt16(b - UInt8(ascii: "0"))
            case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = UInt16(b - UInt8(ascii: "a")) + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): digit = UInt16(b - UInt8(ascii: "A")) + 10
            default: throw JSONError(offset: pos, reason: "invalid hex digit")
            }
            value = value * 16 + digit
        }
        return value
    }

    mutating func enter() throws(JSONError) {
        depth += 1
        guard depth <= Parser.maxDepth else { throw JSONError(offset: pos, reason: "nesting too deep") }
    }

    mutating func parseArray() throws(JSONError) -> [JSONValue] {
        try enter()
        defer { depth -= 1 }
        pos += 1 // consume '['
        skipWhitespace()
        if current == UInt8(ascii: "]") { pos += 1; return [] }
        var arr: [JSONValue] = []
        while true {
            arr.append(try parseValue())
            skipWhitespace()
            guard let sep: UInt8 = current else { throw JSONError(offset: pos, reason: "unterminated array") }
            if sep == UInt8(ascii: "]") { pos += 1; break }
            guard sep == UInt8(ascii: ",") else { throw JSONError(offset: pos, reason: "expected ',' or ']' in array") }
            pos += 1
        }
        return arr
    }

    mutating func parseObject() throws(JSONError) -> [String: JSONValue] {
        try enter()
        defer { depth -= 1 }
        pos += 1 // consume '{'
        skipWhitespace()
        if current == UInt8(ascii: "}") { pos += 1; return [:] }
        var dict: [String: JSONValue] = [:]
        while true {
            skipWhitespace()
            guard current == UInt8(ascii: "\"") else {
                throw JSONError(offset: pos, reason: "expected string key in object")
            }
            let key: String = try parseString()
            skipWhitespace()
            guard current == UInt8(ascii: ":") else {
                throw JSONError(offset: pos, reason: "expected ':' in object")
            }
            pos += 1
            dict[key] = try parseValue()
            skipWhitespace()
            guard let sep: UInt8 = current else { throw JSONError(offset: pos, reason: "unterminated object") }
            if sep == UInt8(ascii: "}") { pos += 1; break }
            guard sep == UInt8(ascii: ",") else { throw JSONError(offset: pos, reason: "expected ',' or '}' in object") }
            pos += 1
        }
        return dict
    }

    mutating func parseNumber() throws(JSONError) -> Double {
        let start: Int = pos
        // optional minus
        if current == UInt8(ascii: "-") { pos += 1 }
        guard let first: UInt8 = current else { throw JSONError(offset: pos, reason: "expected digit") }
        guard first >= UInt8(ascii: "0") && first <= UInt8(ascii: "9") else {
            throw JSONError(offset: pos, reason: "expected digit")
        }
        if first == UInt8(ascii: "0") {
            pos += 1
            // next must not be a digit (no leading zeros)
            if let next: UInt8 = current, next >= UInt8(ascii: "0") && next <= UInt8(ascii: "9") {
                throw JSONError(offset: pos, reason: "leading zero")
            }
        } else {
            while let b: UInt8 = current, b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9") { pos += 1 }
        }
        // optional fraction
        if current == UInt8(ascii: ".") {
            pos += 1
            guard let b: UInt8 = current, b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9") else {
                throw JSONError(offset: pos, reason: "expected digit after decimal point")
            }
            while let b: UInt8 = current, b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9") { pos += 1 }
        }
        // optional exponent
        if let e: UInt8 = current, e == UInt8(ascii: "e") || e == UInt8(ascii: "E") {
            pos += 1
            if let sign: UInt8 = current, sign == UInt8(ascii: "+") || sign == UInt8(ascii: "-") { pos += 1 }
            guard let b: UInt8 = current, b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9") else {
                throw JSONError(offset: pos, reason: "expected digit in exponent")
            }
            while let b: UInt8 = current, b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9") { pos += 1 }
        }
        let slice: ArraySlice<UInt8> = bytes[start..<pos]
        let str: String = String(decoding: slice, as: UTF8.self)
        guard let d: Double = Double(str) else {
            throw JSONError(offset: start, reason: "invalid number")
        }
        return d
    }
}

// MARK: - Serializer

private func serializeInto(_ value: JSONValue, _ out: inout [UInt8]) {
    switch value {
    case .null:
        out.append(contentsOf: "null".utf8)
    case .bool(let b):
        out.append(contentsOf: (b ? "true" : "false").utf8)
    case .number(let n):
        // Integers without a decimal point; infinities and NaN have no JSON form
        if let i: Int64 = Int64(exactly: n) {
            out.append(contentsOf: String(i).utf8)
        } else if n.isFinite {
            out.append(contentsOf: String(n).utf8)
        } else {
            out.append(contentsOf: "null".utf8)
        }
    case .string(let s):
        serializeStringInto(s, &out)
    case .array(let a):
        out.append(UInt8(ascii: "["))
        for (i, el) in a.enumerated() {
            if i > 0 { out.append(UInt8(ascii: ",")) }
            serializeInto(el, &out)
        }
        out.append(UInt8(ascii: "]"))
    case .object(let d):
        out.append(UInt8(ascii: "{"))
        let sortedKeys: [String] = d.keys.sorted()
        for (i, key) in sortedKeys.enumerated() {
            if i > 0 { out.append(UInt8(ascii: ",")) }
            serializeStringInto(key, &out)
            out.append(UInt8(ascii: ":"))
            serializeInto(d[key]!, &out)
        }
        out.append(UInt8(ascii: "}"))
    }
}

private func serializeStringInto(_ s: String, _ out: inout [UInt8]) {
    out.append(UInt8(ascii: "\""))
    for scalar: Unicode.Scalar in s.unicodeScalars {
        let v: UInt32 = scalar.value
        switch v {
        case 0x22: out.append(contentsOf: "\\\"".utf8)
        case 0x5C: out.append(contentsOf: "\\\\".utf8)
        case 0x08: out.append(contentsOf: "\\b".utf8)
        case 0x0C: out.append(contentsOf: "\\f".utf8)
        case 0x0A: out.append(contentsOf: "\\n".utf8)
        case 0x0D: out.append(contentsOf: "\\r".utf8)
        case 0x09: out.append(contentsOf: "\\t".utf8)
        case 0x00..<0x20:
            // escape other control characters as \uXXXX
            out.append(contentsOf: "\\u00".utf8)
            out.append(hexNibble(UInt8((v >> 4) & 0xF)))
            out.append(hexNibble(UInt8(v & 0xF)))
        default:
            encodeUTF8Scalar(scalar, into: &out)
        }
    }
    out.append(UInt8(ascii: "\""))
}

private func hexNibble(_ n: UInt8) -> UInt8 {
    n < 10 ? UInt8(ascii: "0") + n : UInt8(ascii: "a") + (n - 10)
}

private func encodeUTF8Scalar(_ scalar: Unicode.Scalar, into out: inout [UInt8]) {
    out.append(contentsOf: String(scalar).utf8)
}
