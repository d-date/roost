import Testing
@testable import SlotCore

private let m = PathMapper(
    sourceRoot: "/r/.claude/worktrees/a",
    slotRoot: "/c/slot-1/tree",
    callerCwd: "/r/.claude/worktrees/a/iOS"
)

@Test func mapsCwdAndInputs() {
    #expect(m.mapCwd("/r/.claude/worktrees/a/iOS") == "/c/slot-1/tree/iOS")
    #expect(m.mapArguments(["-workspace", "/r/.claude/worktrees/a/iOS/M.xcworkspace", "-derivedDataPath=/r/.claude/worktrees/a/dd", "/etc/x"])
            == ["-workspace", "/c/slot-1/tree/iOS/M.xcworkspace", "-derivedDataPath=/c/slot-1/tree/dd", "/etc/x"])
}

@Test func outputFlagsStayAndRelativeBecomesCallerAbsolute() {
    #expect(m.mapArguments(["-resultBundlePath", "out.xcresult", "-archivePath=/r/.claude/worktrees/a/A.xcarchive"])
            == ["-resultBundlePath", "/r/.claude/worktrees/a/iOS/out.xcresult", "-archivePath=/r/.claude/worktrees/a/A.xcarchive"])
}

@Test func doesNotMapPrefixLookalike() {
    #expect(m.mapArguments(["/r/.claude/worktrees/ab/x"]) == ["/r/.claude/worktrees/ab/x"])
}

@Test func nonOutputFlagValuesOutsideSourcePassThrough() {
    let args: [String] = ["-DFOO=1", "--filter=A", "-warn-long-function-bodies=100", "--scratch-path=rel"]
    #expect(m.mapArguments(args) == args)
}

@Test func relativeArgumentLeavingSourceBecomesCallerAbsolute() {
    #expect(m.mapArguments(["--package-path", "../../b", "--package-path=../../../x", "..", "../Pkg", "../b/../.."])
            == ["--package-path", "/r/.claude/worktrees/b", "--package-path=/r/.claude/x", "..", "../Pkg", "/r/.claude/worktrees"])
}
