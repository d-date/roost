import Testing
@testable import SlotCore

@Test func repoKeyIsStable() {
    #expect(RepoKey.make(mainRoot: "/u/example-app") == RepoKey.make(mainRoot: "/u/example-app"))
    #expect(RepoKey.make(mainRoot: "/u/example-app").hasPrefix("example-app-"))
}
