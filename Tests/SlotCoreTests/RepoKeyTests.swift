import Testing
@testable import SlotCore

@Test func repoKeyIsStable() {
    #expect(RepoKey.make(mainRoot: "/u/example-app") == RepoKey.make(mainRoot: "/u/example-app"))
    #expect(RepoKey.make(mainRoot: "/u/example-app").hasPrefix("example-app-"))
}

@Test func longBasenameStaysWithinNameMax() {
    for name in [String(repeating: "a", count: 255), String(repeating: "名", count: 85)] {
        let key: String = RepoKey.make(mainRoot: "/u/" + name)
        #expect(key.utf8.count <= 255)
        #expect(name.hasPrefix(String(key.dropLast(7))))
        #expect(key != RepoKey.make(mainRoot: "/v/" + name))
    }
}
