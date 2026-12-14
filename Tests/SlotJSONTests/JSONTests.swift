import Testing
@testable import SlotJSON

@Test func parsesNestedObject() throws {
    let v = try JSON.parse(Array(#"{"a":[1,true,null,"x"],"b":{"c":-2.5e1}}"#.utf8))
    #expect(v["a"]?.array == [.number(1), .bool(true), .null, .string("x")])
    #expect(v["b"]?["c"] == .number(-25))
}

@Test func decodesEveryEscape() throws {
    let v = try JSON.parse(Array(#""\"\\\/\b\f\n\r\té😀""#.utf8))
    #expect(v.string == "\"\\/\u{08}\u{0C}\n\r\té😀")
}

@Test(arguments: [#"{"a":1,}"#, #"[1 2]"#, #""\ud83d""#, "\"\u{01}\"", "01", "{\"a\"}", "", "[", "nul"])
func rejectsMalformed(_ text: String) {
    #expect(throws: JSONError.self) { try JSON.parse(Array(text.utf8)) }
}

@Test func serializeRoundTripsControlAndNonASCII() throws {
    let v: JSONValue = .object(["p": .string("/tmp/ä b\n\u{1F}"), "n": .number(3)])
    let bytes: [UInt8] = JSON.serialize(v)
    #expect(String(decoding: bytes, as: UTF8.self) == #"{"n":3,"p":"/tmp/ä b\n\u001f"}"#)
    #expect(try JSON.parse(bytes) == v)
}

@Test func rejectsInvalidUTF8() {
    #expect(throws: JSONError.self) { try JSON.parse([0x22, 0xFF, 0x22]) }
}

@Test func rejectsNestingBeyond128() {
    let deep: [UInt8] = Array(String(repeating: "[", count: 129).utf8) + Array(String(repeating: "]", count: 129).utf8)
    #expect(throws: JSONError.self) { try JSON.parse(deep) }
    #expect(throws: JSONError.self) { try JSON.parse(Array(String(repeating: "[", count: 600).utf8)) }
    let ok: [UInt8] = Array(String(repeating: "[", count: 128).utf8) + Array(String(repeating: "]", count: 128).utf8)
    #expect(throws: Never.self) { try JSON.parse(ok) }
}

@Test func serializesNumbersOutsideInt64() throws {
    #expect(String(decoding: JSON.serialize(.number(1e300)), as: UTF8.self) == "1e+300")
    #expect(String(decoding: JSON.serialize(try JSON.parse(Array("1e400".utf8))), as: UTF8.self) == "null")
}
