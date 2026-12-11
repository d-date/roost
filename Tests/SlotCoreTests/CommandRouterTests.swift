import Testing
@testable import SlotCore

struct CommandRouterTests {
    let routed: [String] = Config.defaults.routedCommands

    @Test(arguments: [
        ("xcodebuild -scheme A build", "/u/roost run -- xcodebuild -scheme A build"),
        ("cd ios/app && xcodebuild test | xcbeautify", "cd ios/app && /u/roost run -- xcodebuild test | xcbeautify"),
        ("FOO=1 xcodebuild", "FOO=1 /u/roost run -- xcodebuild"),
        ("xcrun xcodebuild -version", "/u/roost run -- xcrun xcodebuild -version"),
        ("env A=b swift test --filter X", "/u/roost run -- env A=b swift test --filter X"),
        ("/usr/bin/xcodebuild build", "/u/roost run -- /usr/bin/xcodebuild build"),
        ("swift build; swift test", "/u/roost run -- swift build; /u/roost run -- swift test"),
        ("echo 'a && b' && swift build -c release", "echo 'a && b' && /u/roost run -- swift build -c release"),
        ("cd a\nxcodebuild build", "cd a\n/u/roost run -- xcodebuild build"),
        ("env\nxcodebuild", "env\n/u/roost run -- xcodebuild"),
        ("swift \\\nbuild", "/u/roost run -- swift \\\nbuild"),
        ("swift \\\n  build", "/u/roost run -- swift \\\n  build"),
        ("swift bu\\\nild", "/u/roost run -- swift bu\\\nild"),
        ("cd a && \\\nswift test", "cd a && \\\n/u/roost run -- swift test"),
    ])
    func rewrites(_ input: String, _ expected: String) {
        #expect(CommandRouter.route(input, routed: routed, roost: "/u/roost") == expected)
    }

    @Test(arguments: [
        "swift package resolve",
        "git status",
        "roost run -- xcodebuild",
        "/u/roost run -- xcodebuild",
        "PATH=/usr/bin:/bin '/a b/roost' run -- swift build",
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
        "[[\nxcodebuild == \"$tool\"\n]]",
        "[[ $t == x ]] && xcodebuild",
    ])
    func leavesUnchanged(_ input: String) {
        #expect(CommandRouter.route(input, routed: routed, roost: "/u/roost") == nil)
    }

    @Test func quotesTheExecutableForTheShell() {
        #expect(CommandRouter.route("PATH=/usr/bin:/bin swift build", routed: routed, roost: "/a b/it's/roost")
            == "PATH=/usr/bin:/bin '/a b/it'\\''s/roost' run -- swift build")
    }
}
