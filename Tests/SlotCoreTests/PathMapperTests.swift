import Testing
@testable import SlotCore

/// Resolves `path` component by component as the kernel does, following the symlinks in `links`.
private func resolver(_ links: [String: String] = [:]) -> @Sendable (String) -> String {
    { (path: String) -> String in
        var parts: [Substring] = []
        for part in path.split(separator: "/") {
            if part == ".." { _ = parts.popLast() } else if part != "." { parts.append(part) }
            if let target: String = links["/" + parts.joined(separator: "/")] { parts = target.split(separator: "/") }
        }
        return "/" + parts.joined(separator: "/")
    }
}

private let m = PathMapper(
    sourceRoot: "/r/.claude/worktrees/a",
    slotRoot: "/c/slot-1/tree",
    callerCwd: "/r/.claude/worktrees/a/iOS",
    physical: resolver(),
    exists: { (path: String) -> Bool in path == "/r/.claude/worktrees/a/iOS/sub" }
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
            == ["--package-path", "/r/.claude/worktrees/b", "--package-path=/r/.claude/x", "/c/slot-1/tree", "/c/slot-1/tree/Pkg", "/r/.claude/worktrees"])
}

@Test func absolutePathIsMatchedOnceResolved() {
    let linked = PathMapper(
        sourceRoot: "/private/t/a", slotRoot: "/c/slot-1/tree", callerCwd: "/private/t/a",
        physical: { $0.hasPrefix("/t/") ? "/private" + $0 : $0 })
    #expect(linked.mapArguments(["/t/a/P.xcodeproj", "--scratch-path=/t/a/.b", "/t/b", "-resultBundlePath", "/t/a/r"])
            == ["/c/slot-1/tree/P.xcodeproj", "--scratch-path=/c/slot-1/tree/.b", "/t/b", "-resultBundlePath", "/t/a/r"])
}

@Test func absolutePathClimbingOutOfSourceIsNotMapped() {
    let resolving = PathMapper(
        sourceRoot: "/r/a", slotRoot: "/c/slot-1/tree", callerCwd: "/r/a",
        physical: resolver())
    #expect(resolving.mapArguments(["/r/a/../b", "--package-path=/r/a/x/../../b", "/r/a/x/../y"])
            == ["/r/a/../b", "--package-path=/r/a/x/../../b", "/c/slot-1/tree/y"])
}

@Test func relativeArgumentWithDotDotAfterItsStartLeavingSourceBecomesCallerAbsolute() {
    #expect(m.mapArguments(["--package-path", "./../../b", "--package-path=sub/../../../b"])
            == ["--package-path", "/r/.claude/worktrees/b", "--package-path=/r/.claude/worktrees/b"])
}

@Test func relativeArgumentThroughSymlinkIsMappedByWhereItResolves() {
    let linked = PathMapper(
        sourceRoot: "/r/.claude/worktrees/a", slotRoot: "/c/slot-1/tree", callerCwd: "/r/.claude/worktrees/a/iOS",
        physical: resolver(["/r/.claude/worktrees/link": "/shared/nested", "/r/.claude/worktrees/in": "/r/.claude/worktrees/a/sub"]))
    #expect(linked.mapArguments(["--package-path", "../../link/../Pkg", "../../in/x"])
            == ["--package-path", "/shared/Pkg", "/c/slot-1/tree/sub/x"])
}

@Test func outputFlagValueKeepsItsComponents() {
    #expect(m.mapArguments(["-resultBundlePath", "link/../r.xcresult", "-archivePath=./x/../A.xcarchive"])
            == ["-resultBundlePath", "/r/.claude/worktrees/a/iOS/link/../r.xcresult",
                "-archivePath=/r/.claude/worktrees/a/iOS/./x/../A.xcarchive"])
}

@Test func argumentWhoseFirstComponentIsNotADirectoryIsNotAClimbingPath() {
    let args: [String] = ["-I../../x", "KEY=../../x", "-Xlinker", "-L../../lib", "missing/../../b"]
    #expect(m.mapArguments(args) == args)
}
