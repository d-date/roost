import Testing
@testable import SlotCore

struct CommandRouterTests {
    let routed: [String] = Config.defaults.routedCommands

    @Test(arguments: [
        ("xcodebuild -scheme A build", "roost run -- xcodebuild -scheme A build"),
        ("cd ios/app && xcodebuild test | xcbeautify", "cd ios/app && roost run -- xcodebuild test | xcbeautify"),
        ("FOO=1 xcodebuild", "FOO=1 roost run -- xcodebuild"),
        ("xcrun xcodebuild -version", "roost run -- xcrun xcodebuild -version"),
        ("env A=b swift test --filter X", "roost run -- env A=b swift test --filter X"),
        ("/usr/bin/xcodebuild build", "roost run -- /usr/bin/xcodebuild build"),
        ("swift build; swift test", "roost run -- swift build; roost run -- swift test"),
        ("echo 'a && b' && swift build -c release", "echo 'a && b' && roost run -- swift build -c release"),
        ("cd a\nxcodebuild build", "cd a\nroost run -- xcodebuild build"),
        ("env\nxcodebuild", "env\nroost run -- xcodebuild"),
        ("swift \\\nbuild", "roost run -- swift \\\nbuild"),
        ("swift \\\n  build", "roost run -- swift \\\n  build"),
        ("swift bu\\\nild", "roost run -- swift bu\\\nild"),
        ("cd a && \\\nswift test", "cd a && \\\nroost run -- swift test"),
    ])
    func rewrites(_ input: String, _ expected: String) {
        #expect(CommandRouter.route(input, routed: routed) == expected)
    }

    @Test(arguments: [
        "swift package resolve",
        "git status",
        "roost run -- xcodebuild",
        "make test",
        "xcodebuild $(cat args)",
        "xcodebuild `x`",
        "cat <<EOF\nxcodebuild\nEOF",
        "(cd a && xcodebuild)",
        "{ xcodebuild; }",
        "xcodebuild 'unterminated",
        "swiftbuild",
        "echo xcodebuild",
        "xcodebuild -scheme \"$(cat s)\"",
        "xcodebuild \"`x`\"",
        "echo \"$(x \" ; xcodebuild \"x)\"",
    ])
    func leavesUnchanged(_ input: String) {
        #expect(CommandRouter.route(input, routed: routed) == nil)
    }
}
