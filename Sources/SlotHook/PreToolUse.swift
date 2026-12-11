import SlotCore
import SlotJSON

public enum PreToolUse {
    public static func respond(
        to input: [UInt8],
        isSourceTree: (String) async -> Bool,
        routed: [String],
        roost: String
    ) async -> [UInt8]? {
        guard let v = try? JSON.parse(input),
              v["tool_name"]?.string == "Bash",
              let cwd = v["cwd"]?.string,
              let toolInput = v["tool_input"]?.object,
              let command = toolInput["command"]?.string
        else { return nil }

        guard let rewritten = CommandRouter.route(command, routed: routed, roost: roost) else { return nil }
        guard await isSourceTree(cwd) else { return nil }

        var updated: [String: JSONValue] = toolInput
        updated["command"] = .string(rewritten)

        let output: JSONValue = .object([
            "hookSpecificOutput": .object([
                "hookEventName": .string("PreToolUse"),
                "updatedInput": .object(updated),
            ])
        ])
        return JSON.serialize(output)
    }
}
