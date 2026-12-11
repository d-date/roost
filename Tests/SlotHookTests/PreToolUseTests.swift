import Testing
import SlotCore
import SlotJSON
@testable import SlotHook

private func input(_ cmd: String, tool: String = "Bash", cwd: String = "/r/.claude/worktrees/a") -> [UInt8] {
    JSON.serialize(.object(["hook_event_name": .string("PreToolUse"), "tool_name": .string(tool), "cwd": .string(cwd),
        "tool_input": .object(["command": .string(cmd), "description": .string("d"), "timeout": .number(600000)])]))
}

@Test func rewritesInSourceTreeKeepingOtherFields() async throws {
    let out = try #require(await PreToolUse.respond(to: input("swift test"), isSourceTree: { _ in true }, routed: Config.defaults.routedCommands, roost: "/u/roost"))
    let v = try JSON.parse(out)
    #expect(v["hookSpecificOutput"]?["updatedInput"] == .object(["command": .string("/u/roost run -- swift test"), "description": .string("d"), "timeout": .number(600000)]))
    #expect(v["hookSpecificOutput"]?["permissionDecision"] == nil)
}

@Test func silentOutsideSourceTree() async { #expect(await PreToolUse.respond(to: input("swift test"), isSourceTree: { _ in false }, routed: Config.defaults.routedCommands, roost: "/u/roost") == nil) }

@Test(arguments: [Array("not json".utf8), Array("{}".utf8), Array(#"{"tool_name":"Bash","tool_input":{}}"#.utf8)])
func silentOnMalformed(_ bytes: [UInt8]) async { #expect(await PreToolUse.respond(to: bytes, isSourceTree: { _ in true }, routed: Config.defaults.routedCommands, roost: "/u/roost") == nil) }

@Test func silentForOtherTools() async { #expect(await PreToolUse.respond(to: input("swift test", tool: "Read"), isSourceTree: { _ in true }, routed: Config.defaults.routedCommands, roost: "/u/roost") == nil) }
