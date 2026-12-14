# roost Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A Swift package (library + `roost` CLI + Claude Code plugin) that runs agent-worktree builds inside N fixed-path build slots so build artifacts stop growing with the number of worktrees.

**Architecture:** `roost run` locates the agent worktree, leases a slot (flock + process-group identity), mirrors the worktree's tracked and untracked-not-ignored files into the slot without touching unchanged files, runs the build there in its own process group, and rewrites slot paths in its output. A PreToolUse hook prefixes routed Bash commands with `roost run --`.

**Tech Stack:** Swift 6.4 (tools 6.4, Swift 6 language mode), macOS 14+, swift-system 1.9, swift-subprocess 1.0 (`traits: []`), swift-argument-parser 1.7, Swift Testing.

**Spec:** `docs/superpowers/specs/2026-12-10-build-slots-design.md`

## Global Constraints

- `// swift-tools-version: 6.4`; `platforms: [.macOS(.v14)]`; Swift 6 language mode.
- Dependencies only: `apple/swift-system` from `1.9.0`, `swiftlang/swift-subprocess` from `1.0.0` with `traits: []`, `apple/swift-argument-parser` from `1.7.0` (executable target only).
- No macros, no swift-syntax in the build graph. `SlotCore` imports nothing but the stdlib.
- `public` only on the `Roost` API and on what other targets in this package must see; everything else `internal`/`private`.
- Explicit types on stored properties, closure parameters, collection literals.
- Never write, rename, or delete anything outside `<cacheRoot>` and DerivedData folders proven to belong to a slot. Never write inside a source worktree.
- Cache root: `~/Library/Caches/roost/<repo-key>/slot-<k>/` with `tree/`, `lock`, `owner.json`, `last.json`, `manifest`. Directories created mode `0700`.
- Config defaults: `slotCount` 3, `gcMaxAgeDays` 14, `maxTotalGiB` 60, `routedCommands` `["xcodebuild", "swift build", "swift test"]`. Files: `~/.config/roost/config.json`, overridden by `<main root>/.roost.json`.
- `roost run --timeout` expiry exits 75. Child exit status passes through; death by signal n exits 128+n.
- Source tree = a worktree whose root is under `<main root>/.claude/worktrees/`, where main root = parent of `git rev-parse --path-format=absolute --git-common-dir`.
- The hook never emits `permissionDecision` (that would bypass the user's permission prompts) and never blocks.
- Commit messages say why; no `Co-Authored-By` lines.

## Review Focus

1. File names with spaces, non-ASCII, or newlines: `ls-files -z` parsing and output rewriting must keep them intact → test in Task 7 and Task 2.
2. Build output with very long lines or no trailing newline (progress bars, binary): the rewriter must not buffer unboundedly or drop the tail → test in Task 2.
3. Two `roost run`s from the same worktree at once: affinity must not double-book; the second gets another slot or waits → test in Task 8.
4. A worktree with an unborn HEAD (no commits) or a cwd that is not a git repo: `roost run` runs the command in place, unchanged → test in Task 9.
5. Malformed or unexpected hook stdin (non-JSON, missing `tool_input.command`, non-Bash tool): exit 0, no output → test in Task 4.

---

### Task 1: Package skeleton, JSON decision, `SlotJSON`

The spec makes the Foundation-vs-hand-written JSON choice conditional on a measurement. This task makes it and fixes one interface either way. Deviation from the spec's target table, decided here: JSON lives in its own target `SlotJSON`, which `SlotHook` and `SlotIO` depend on. `SlotCore` never depends on it, so `SlotCore` stays Foundation-free whatever the measurement says.

**Files:**
- Create: `Package.swift`, `.gitignore` (`.build/`, `.swiftpm/`), `LICENSE` (MIT, "d-date")
- Create: `Sources/SlotJSON/JSONValue.swift`, `Sources/SlotJSON/JSON.swift`
- Create: `Sources/SlotCore/SlotCore.swift` (placeholder `enum SlotCore {}` until Task 2), same for `SlotIO`, `SlotHook`, `Roost`, `Sources/slot/main.swift`
- Create: `docs/decisions/json.md`
- Test: `Tests/SlotJSONTests/JSONTests.swift`

**Interfaces:**
- Produces:
  - `public enum JSONValue: Sendable, Equatable { case null; case bool(Bool); case number(Double); case string(String); case array([JSONValue]); case object([String: JSONValue]) }`
  - `extension JSONValue { public subscript(key: String) -> JSONValue? { get }; public var string: String? { get }; public var int: Int? { get }; public var array: [JSONValue]? { get }; public var object: [String: JSONValue]? { get } }`
  - `public struct JSONError: Error, Equatable { public let offset: Int; public let reason: String }`
  - `public enum JSON { public static func parse(_ bytes: [UInt8]) throws(JSONError) -> JSONValue; public static func serialize(_ value: JSONValue) -> [UInt8] }` — `serialize` sorts object keys and emits no whitespace.

- [ ] **Step 1: Write `Package.swift`** with targets `SlotJSON`, `SlotCore`, `SlotIO` (deps `SlotCore`, `SlotJSON`, `SystemPackage`, `Subprocess`), `SlotHook` (deps `SlotCore`, `SlotJSON`), `Roost` (deps the three), executable target `RoostCLI` (deps `Roost`, `ArgumentParser`), test targets `SlotJSONTests`, `SlotCoreTests`, `SlotIOTests`, `SlotHookTests`. Products: library `Roost`, executable `roost`. Run `swift build`; expected: `Build complete!`.

- [ ] **Step 2: Measure.** In a scratch copy (not committed), build `SlotJSON` twice: (a) `JSON.parse` via `Foundation.JSONSerialization` mapped into `JSONValue`; (b) a stub hand-written recursive-descent parser of about 200 lines. For each: `rm -rf .build && /usr/bin/time swift build --target SlotHook` (clean) and touch-one-file-then-build (incremental), 3 runs each, median. Record numbers and the decision in `docs/decisions/json.md`. Rule from the spec: keep hand-written only if it saves ≥ 10% of clean build time.

- [ ] **Step 3: Write the failing tests** in `JSONTests.swift`:

```swift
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
```

- [ ] **Step 4: Run** `swift test --filter SlotJSONTests`; expected: fails to compile (`JSON` undefined).

- [ ] **Step 5: Implement `JSON.parse` / `JSON.serialize`** per the decision. Hand-written: strict RFC 8259 (no trailing commas, no leading zeros, lone surrogates rejected, control characters in strings rejected); integers that fit print without `.0`. Foundation: `JSONSerialization` with `.fragmentsAllowed`, mapping `NSNumber` booleans via `CFGetTypeID == CFBooleanGetTypeID()`; serializer still the small hand-written one (Foundation's escapes `/` and orders keys differently).

- [ ] **Step 6: Run** `swift test --filter SlotJSONTests`; expected: all pass.

- [ ] **Step 7: Commit** `git add -A && git commit -m "Add package skeleton and JSON value type chosen by build-time measurement"`

---

### Task 2: `SlotCore` path mapping, output rewriting, repo key

**Files:**
- Create: `Sources/SlotCore/PathMapper.swift`, `Sources/SlotCore/OutputRewriter.swift`, `Sources/SlotCore/RepoKey.swift`, `Sources/SlotCore/Config.swift`
- Test: `Tests/SlotCoreTests/PathMapperTests.swift`, `OutputRewriterTests.swift`, `RepoKeyTests.swift`

**Interfaces:**
- Produces (paths are absolute `String`s without trailing `/`; `SlotCore` has no `FilePath`):
  - `public struct PathMapper: Sendable { public init(sourceRoot: String, slotRoot: String, callerCwd: String); public func mapCwd(_ cwd: String) -> String; public func mapArguments(_ arguments: [String]) -> [String]; public static let outputFlags: Set<String> /* -resultBundlePath -archivePath -exportPath -testProductsPath */ }`
  - `public struct OutputRewriter: Sendable { public init(slotRoot: String, sourceRoot: String, maxLineBytes: Int = 65_536); public mutating func feed(_ chunk: some Collection<UInt8>) -> [UInt8]; public mutating func finish() -> [UInt8] }`
  - `public enum RepoKey { public static func make(mainRoot: String) -> String }` → `"<basename>-<6 hex of FNV-1a 64 of mainRoot UTF-8>"`. (Stdlib `Hasher` is per-process random; do not use it.)
  - `public struct Config: Sendable, Equatable { public var slotCount: Int; public var gcMaxAgeDays: Int; public var maxTotalGiB: Int; public var routedCommands: [String]; public static let defaults: Config }`

- [ ] **Step 1: Write the failing tests**

```swift
let m = PathMapper(sourceRoot: "/r/.claude/worktrees/a", slotRoot: "/c/slot-1/tree", callerCwd: "/r/.claude/worktrees/a/iOS")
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
@Test func rewritesAtBoundariesOnly() {
  var r = OutputRewriter(slotRoot: "/c/s/tree", sourceRoot: "/w")
  let out = r.feed(Array("/c/s/tree/A.swift:3: error\n'/c/s/tree' /c/s/treeX\n".utf8)) + r.finish()
  #expect(String(decoding: out, as: UTF8.self) == "/w/A.swift:3: error\n'/w' /c/s/treeX\n")
}
@Test func rewritesAcrossSplitChunksAndFlushesTail() {
  var r = OutputRewriter(slotRoot: "/c/s/tree", sourceRoot: "/w")
  var out: [UInt8] = r.feed(Array("x /c/s/tr".utf8))
  out += r.feed(Array("ee/ä b.swift".utf8)) + r.finish()
  #expect(String(decoding: out, as: UTF8.self) == "x /w/ä b.swift")
}
@Test func longLineIsFlushedAtLimit() {
  var r = OutputRewriter(slotRoot: "/c/s/tree", sourceRoot: "/w", maxLineBytes: 16)
  #expect(r.feed(Array(repeating: UInt8(ascii: "="), count: 40)).count >= 24)
}
@Test func repoKeyIsStable() { #expect(RepoKey.make(mainRoot: "/u/example-app") == RepoKey.make(mainRoot: "/u/example-app")); #expect(RepoKey.make(mainRoot: "/u/example-app").hasPrefix("example-app-")) }
```

- [ ] **Step 2: Run** `swift test --filter SlotCoreTests`; expected: compile failure.
- [ ] **Step 3: Implement.** `mapArguments` handles `-flag=value`, `-flag value`, and bare absolute paths; a path maps only when it equals the source root or starts with `sourceRoot + "/"`. Output-flag values are never mapped; relative ones are made absolute against `callerCwd` with their `.`/`..` components kept, so the kernel resolves them as the caller would. `OutputRewriter` works on bytes: emit everything up to the last `\n`; hold back at most `slotRoot.utf8.count` trailing bytes that could start a match; when the held line exceeds `maxLineBytes`, flush it minus that tail. A match counts when the next byte is `/`, `:`, `'`, `"`, `)`, whitespace, or end of stream.
- [ ] **Step 4: Run** `swift test --filter SlotCoreTests`; expected: pass.
- [ ] **Step 5: Commit** `git commit -am "Add path mapping and boundary-aware output rewriting"`

---

### Task 3: `SlotCore` shell lexer and command routing

**Files:**
- Create: `Sources/SlotCore/ShellLexer.swift`, `Sources/SlotCore/CommandRouter.swift`
- Test: `Tests/SlotCoreTests/CommandRouterTests.swift`

**Interfaces:**
- Produces:
  - `enum ShellToken: Equatable { case word(String, range: Range<String.Index>); case op(String) }` and `static func ShellLexer.lex(_ command: String) -> [ShellToken]?` (nil = unsupported syntax). Internal.
  - `public enum CommandRouter { public static func route(_ command: String, routed: [String]) -> String? }` — nil means leave unchanged.

- [ ] **Step 1: Write the failing tests**

```swift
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
])
func rewrites(_ input: String, _ expected: String) { #expect(CommandRouter.route(input, routed: routed) == expected) }

@Test(arguments: [
  "swift package resolve", "git status", "roost run -- xcodebuild", "make test",
  "xcodebuild $(cat args)", "xcodebuild `x`", "cat <<EOF\nxcodebuild\nEOF", "(cd a && xcodebuild)",
  "{ xcodebuild; }", "xcodebuild 'unterminated", "swiftbuild", "echo xcodebuild",
])
func leavesUnchanged(_ input: String) { #expect(CommandRouter.route(input, routed: routed) == nil) }
```

- [ ] **Step 2: Run** `swift test --filter CommandRouterTests`; expected: compile failure.
- [ ] **Step 3: Implement.** Lexer: words with `'…'`, `"…"` (backslash escapes inside double quotes), `\x` outside quotes; operators `&&`, `||`, `;`, `|`; return nil on `$(`, `` ` ``, `<<`, `(`, `)`, `{`, `}`, or an unbalanced quote. Redirections `>`, `2>&1` are ordinary words. Router: split into simple commands at operators; in each, skip `NAME=value` words, then if the next words (after an optional `env` with its own `NAME=value` words, or `xcrun`) match a routed command by basename (`xcodebuild`) or basename + first argument (`swift build`), insert `roost run -- ` in the original string at the start index of the first non-assignment word. Edits are applied right to left on the original string so quoting is preserved byte for byte.
- [ ] **Step 4: Run** `swift test --filter CommandRouterTests`; expected: pass.
- [ ] **Step 5: Commit** `git commit -am "Route build commands in hook input through a strict shell lexer"`

---

### Task 4: `SlotHook` PreToolUse handler

**Files:**
- Create: `Sources/SlotHook/PreToolUse.swift`
- Test: `Tests/SlotHookTests/PreToolUseTests.swift`

**Interfaces:**
- Consumes: `JSON`, `JSONValue` (Task 1); `CommandRouter.route` (Task 3).
- Produces: `public enum PreToolUse { public static func respond(to input: [UInt8], isSourceTree: (String) async -> Bool, routed: [String]) async -> [UInt8]? }` — nil means print nothing. Output object: `{"hookSpecificOutput":{"hookEventName":"PreToolUse","updatedInput":<tool_input with command replaced>}}`.

- [ ] **Step 1: Check the contract.** Read https://code.claude.com/docs/en/hooks (PreToolUse, `updatedInput`). Confirm whether `updatedInput` replaces the whole tool input (this plan copies every original `tool_input` field and replaces `command`) and that it is honoured without `permissionDecision`. Record the confirmed shape as a comment-free fixture in the test below; if the docs require `permissionDecision`, stop and raise it, do not add `"allow"`.

- [ ] **Step 2: Write the failing tests**

```swift
func input(_ cmd: String, tool: String = "Bash", cwd: String = "/r/.claude/worktrees/a") -> [UInt8] {
  JSON.serialize(.object(["hook_event_name": .string("PreToolUse"), "tool_name": .string(tool), "cwd": .string(cwd),
    "tool_input": .object(["command": .string(cmd), "description": .string("d"), "timeout": .number(600000)])]))
}
@Test func rewritesInSourceTreeKeepingOtherFields() async throws {
  let out = try #require(await PreToolUse.respond(to: input("swift test"), isSourceTree: { _ in true }, routed: Config.defaults.routedCommands))
  let v = try JSON.parse(out)
  #expect(v["hookSpecificOutput"]?["updatedInput"] == .object(["command": .string("roost run -- swift test"), "description": .string("d"), "timeout": .number(600000)]))
  #expect(v["hookSpecificOutput"]?["permissionDecision"] == nil)
}
@Test func silentOutsideSourceTree() async { #expect(await PreToolUse.respond(to: input("swift test"), isSourceTree: { _ in false }, routed: Config.defaults.routedCommands) == nil) }
@Test(arguments: [Array("not json".utf8), Array("{}".utf8), Array(#"{"tool_name":"Bash","tool_input":{}}"#.utf8)])
func silentOnMalformed(_ bytes: [UInt8]) async { #expect(await PreToolUse.respond(to: bytes, isSourceTree: { _ in true }, routed: Config.defaults.routedCommands) == nil) }
@Test func silentForOtherTools() async { #expect(await PreToolUse.respond(to: input("swift test", tool: "Read"), isSourceTree: { _ in true }, routed: Config.defaults.routedCommands) == nil) }
```

- [ ] **Step 3: Run** `swift test --filter SlotHookTests`; expected: compile failure.
- [ ] **Step 4: Implement `respond`.** Order: parse (nil on error) → `tool_name == "Bash"` → `tool_input.command` string → `CommandRouter.route` non-nil → `await isSourceTree(cwd)` → build output.
- [ ] **Step 5: Run** `swift test --filter SlotHookTests`; expected: pass.
- [ ] **Step 6: Commit** `git commit -am "Add PreToolUse handler that prefixes routed commands"`

---

### Task 5: `SlotIO` no-follow directory handle and file comparison

**Files:**
- Create: `Sources/SlotIO/Dir.swift`, `Sources/SlotIO/FileCompare.swift`
- Test: `Tests/SlotIOTests/DirTests.swift`, `Tests/SlotIOTests/Support/TempDir.swift`

**Interfaces:**
- Produces:
  - `enum EntryType: Equatable { case file(size: Int64, executable: Bool), symlink, directory, other }`
  - `struct Dir: ~Copyable` owning a directory `FileDescriptor` (closed in `deinit`):
    - `static func open(_ path: FilePath) throws(Errno) -> Dir`
    - `func descend(_ relative: FilePath, create: Bool) throws(Errno) -> Dir` — one component at a time with `openat(O_NOFOLLOW|O_DIRECTORY|O_CLOEXEC)`; with `create`, a symlink or non-directory component is `unlinkat`ed and replaced by `mkdirat(0o755)`.
    - `func entry(_ name: String) throws(Errno) -> EntryType?` — `Stat(name, relativeTo: fd, flags: .symlinkNoFollow)`; nil on `ENOENT`.
    - `func openFile(_ name: String) throws(Errno) -> FileDescriptor` — read-only, `O_NOFOLLOW|O_CLOEXEC`.
    - `func replaceFile(_ name: String, from source: borrowing FileDescriptor, executable: Bool) throws(Errno)` — write `.<name>.slot-tmp` with `O_CREAT|O_EXCL|O_NOFOLLOW`, then `renameat`; if `name` is a directory, `removeTree(name)` first.
    - `func replaceSymlink(_ name: String, target: String) throws(Errno)`, `func readLink(_ name: String) throws(Errno) -> String`, `func setExecutable(_ name: String, _ on: Bool) throws(Errno)`
    - `func remove(_ name: String) throws(Errno)` (file or symlink) and `func removeTree(_ name: String) throws(Errno)` (recursive, no-follow, `AT_REMOVEDIR`)
  - `enum FileCompare { static func sameBytes(_ a: borrowing FileDescriptor, _ b: borrowing FileDescriptor) throws(Errno) -> Bool }` — two 64 KiB `withTemporaryAllocation` buffers, `read(into:)` loops, compare with `elementsEqual`.
- Darwin `openat`/`mkdirat`/`unlinkat`/`renameat`/`symlinkat`/`readlinkat`/`fchmodat` are called directly (swift-system 1.9 has no `*at` wrappers); keep every unsafe pointer inside `Dir.swift`/`FileCompare.swift`.

- [ ] **Step 1: Write the failing tests**

```swift
@Test func descendReplacesSymlinkAncestorInsteadOfFollowing() throws {
  let t = try TempDir(); let outside = try TempDir()
  try t.symlink("a", to: outside.path.string)            // slot/a -> outside
  let root = try Dir.open(t.path)
  let a = try root.descend("a", create: true)
  let src = try t.file("src.txt", "hi")
  try a.replaceFile("x.swift", from: src, executable: false)
  #expect(try outside.list().isEmpty)
  #expect(try root.entry("a") == .directory)
}
@Test func replaceFileOverDirectoryRemovesIt() throws { /* t has dir "g/" with files; replaceFile("g") → entry("g") == .file */ }
@Test func removeTreeDoesNotFollowSymlinks() throws { /* dir d contains link -> outside dir with file; removeTree("d"); outside file still exists */ }
@Test func sameBytesDetectsSameSizeEdit() throws { /* "abcd" vs "abce" → false; identical 200 KiB → true */ }
```
(`TempDir` helper: `init()` makes a unique dir under `FileManager`-free `mkdtemp`; `file(_:_:) -> FileDescriptor`, `symlink(_:to:)`, `list() -> [String]`, `deinit` removes via `removeTree`.)

- [ ] **Step 2: Run** `swift test --filter DirTests`; expected: compile failure.
- [ ] **Step 3: Implement** `Dir` and `FileCompare` with the signatures above.
- [ ] **Step 4: Run** `swift test --filter DirTests`; expected: pass.
- [ ] **Step 5: Commit** `git commit -am "Add no-follow directory handle so slot writes cannot escape the slot"`

---

### Task 6: `SlotIO` git and source-tree location

**Files:**
- Create: `Sources/SlotIO/Git.swift`, `Sources/SlotIO/SourceTree.swift`
- Test: `Tests/SlotIOTests/GitTests.swift`, `Tests/SlotIOTests/Support/TempRepo.swift`

**Interfaces:**
- Produces:
  - `struct Git: Sendable { init(_ directory: FilePath) }` with `async throws` methods: `topLevel() -> FilePath`, `commonDir() -> FilePath`, `head() -> String?` (nil when unborn), `inputs() -> [String]` (`ls-files -z --cached --others --exclude-standard`), `trackedAt(_ commit: String) -> [String]` (`ls-tree -r -z --name-only`), `resetMixed(to commit: String)`, `addWorktree(at: FilePath, commit: String)` (`worktree add --force --detach`), `isAncestor(_ a: String, of b: String) -> Bool`, `distance(from a: String, to b: String) -> Int` (`rev-list --count a..b`). Runs `git` via `Subprocess.run(.name("git"), arguments:…, output: .bytes(limit: 256 << 20))`; non-zero exit throws `GitError(arguments:status:stderr:)`.
  - `public struct SourceTree: Sendable, Equatable { public let root: FilePath; public let mainRoot: FilePath; public let callerCwd: FilePath }` and `public enum SourceTreeLocator { public static func locate(cwd: FilePath) async -> SourceTree? }` — nil when not a git repo, unborn HEAD, or root not under `<mainRoot>/.claude/worktrees/`.

- [ ] **Step 1: Write the failing tests** using `TempRepo` (creates a repo with one commit, `addWorktree(name:) -> FilePath` under `.claude/worktrees/<name>`):

```swift
@Test func locatesAgentWorktreeFromSubdirectory() async throws {
  let repo = try await TempRepo(); let wt = try await repo.addWorktree(name: "agent-1")
  let sub = wt.appending("Sources"); try repo.mkdir(sub)
  let st = try #require(await SourceTreeLocator.locate(cwd: sub))
  #expect(st.root == wt); #expect(st.mainRoot == repo.root)
}
@Test func mainCheckoutIsNotASourceTree() async throws { let repo = try await TempRepo(); #expect(await SourceTreeLocator.locate(cwd: repo.root) == nil) }
@Test func unbornHeadIsNotASourceTree() async throws { /* git init only, worktree dir under .claude/worktrees via `git worktree add --orphan` → nil */ }
@Test func inputsAreNulSeparatedWithOddNames() async throws { /* files "a b.swift", "ä.swift", "new\nline.swift" untracked + one ignored → inputs contains the three, not the ignored */ }
```

- [ ] **Step 2: Run** `swift test --filter GitTests`; expected: compile failure.
- [ ] **Step 3: Implement** `Git` and `SourceTreeLocator`.
- [ ] **Step 4: Run** `swift test --filter GitTests`; expected: pass.
- [ ] **Step 5: Commit** `git commit -am "Locate agent worktrees and wrap the git calls slots need"`

---

### Task 7: `SlotIO` mirror with crash-safe manifest

**Files:**
- Create: `Sources/SlotIO/Mirror.swift`, `Sources/SlotIO/Manifest.swift`
- Test: `Tests/SlotIOTests/MirrorTests.swift`

**Interfaces:**
- Consumes: `Dir`, `FileCompare` (Task 5); `Git.inputs`, `Git.trackedAt` (Task 6).
- Produces:
  - `enum Manifest { static func read(_ path: FilePath) throws -> Set<String>; static func write(_ paths: Set<String>, to path: FilePath) throws }` — NUL-separated, sorted, temp + `rename`. Missing file reads as empty.
  - `struct MirrorStats: Equatable { var written: Int; var unchanged: Int; var deleted: Int; var modeChanged: Int }`
  - `enum Mirror { static func sync(sourceRoot: FilePath, slotTree: FilePath, inputs: [String], trackedAtSlotHead: Set<String>, manifest: FilePath) throws -> MirrorStats }`

- [ ] **Step 1: Write the failing tests** (each builds source and slot dirs with `TempDir`, runs `sync`, then asserts):

```swift
@Test func unchangedFileKeepsInodeAndMtime()      // stat before/after: st_ino and st_mtimespec equal; stats.unchanged == 1
@Test func sameSizeEditIsWrittenWithFreshMtime()  // slot "abcd" (mtime set to 2001) vs source "abce" → bytes "abce", mtime > 2001
@Test func deletedUnstagedInputIsRemoved()        // input listed but missing in source → removed from slot, stats.deleted == 1
@Test func pathInOldManifestNotInInputsIsRemoved()
@Test func ignoredSlotFilesAreKept()              // slot has ".build/x" not in inputs, manifest, or tracked → still exists
@Test func symlinkTargetChangeIsMirrored()
@Test func execBitOnlyChangeUsesChmod()           // stats.modeChanged == 1, inode unchanged
@Test func interruptedSyncLeavesUnionManifest()   // inject a throwing source read after manifest pre-write; Manifest.read == old ∪ new
@Test func fileNamesWithSpacesNewlinesNonASCII()  // "a b/ä\nc.swift" round-trips
```

- [ ] **Step 2: Run** `swift test --filter MirrorTests`; expected: compile failure.
- [ ] **Step 3: Implement `Mirror.sync`.** Order: `old = Manifest.read`; `Manifest.write(old ∪ present inputs)`; for each present input (source entry via `Dir.descend(parent, create: false).entry`): file → compare type/size/bytes, `replaceFile` or leave; exec-bit-only → `setExecutable`; symlink → compare `readLink`, `replaceSymlink`. Then delete `(old ∪ trackedAtSlotHead) − present` with `remove`/`removeTree`, ignoring `ENOENT`. Finally `Manifest.write(present)`. For the interruption test, `sync` takes an internal `readHook: (String) throws -> Void = { _ in }` parameter.
- [ ] **Step 4: Run** `swift test --filter MirrorTests`; expected: pass.
- [ ] **Step 5: Commit** `git commit -am "Mirror worktree into slot without touching unchanged files"`

---

### Task 8: `SlotIO` process identity, busy rule, lease, pick

**Files:**
- Create: `Sources/SlotIO/ProcessProbe.swift`, `Sources/SlotIO/SlotLayout.swift`, `Sources/SlotIO/Records.swift`, `Sources/SlotIO/Lease.swift`, `Sources/SlotIO/Acquire.swift`
- Create: `Sources/SlotCore/SlotPick.swift`
- Test: `Tests/SlotIOTests/LeaseTests.swift`, `Tests/SlotCoreTests/SlotPickTests.swift`

**Interfaces:**
- Produces:
  - `struct ProcessIdentity: Sendable, Equatable { let pid: pid_t; let startSeconds: Int; let startMicros: Int32 }` with `static func of(_ pid: pid_t) -> ProcessIdentity?` (`sysctl(KERN_PROC_PID)` → `kp_proc.p_starttime`), `var isAlive: Bool` (exists with same start time), `var isStopped: Bool` (`p_stat == SSTOP`).
  - `enum ProcessProbe { static func groupHasMembers(_ pgid: pid_t) -> Bool /* KERN_PROC_PGRP */; static func pids(withCwdUnder path: String) -> [pid_t] /* proc_listallpids + PROC_PIDVNODEPATHINFO */ }`
  - `public struct SlotLayout: Sendable { public init(cacheRoot: FilePath, repoKey: String); public func slot(_ index: Int) -> SlotPaths; public func existingSlots() throws -> [Int] }`, `public struct SlotPaths: Sendable { public let index: Int; public let root: FilePath; public let tree: FilePath; public let lock: FilePath; public let owner: FilePath; public let last: FilePath; public let manifest: FilePath }`
  - `struct OwnerRecord: Equatable { var runner: ProcessIdentity; var group: ProcessIdentity?; var sourceRoot: String; var command: [String]; var startedAt: Int }` and `struct LastUse: Equatable { var sourceRoot: String; var head: String; var usedAt: Int }`, each with `init(json: JSONValue) throws`, `var json: JSONValue`, and atomic `write(to:)`/`read(from:)`.
  - `enum BusyState: Equatable { case free; case busy(OwnerRecord?) }` and `enum Busy { static func check(_ slot: SlotPaths) -> BusyState }` — implements the spec's rule (b), the stopped-orphan reclaim, and the cwd scan. Caller must already hold the flock.
  - `struct SlotLease: ~Copyable { let slot: SlotPaths; init?(tryLocking slot: SlotPaths) throws(Errno) /* open O_CREAT|O_CLOEXEC, flock(LOCK_EX|LOCK_NB) */; deinit /* close */ }`
  - `public struct SlotSnapshot: Sendable, Equatable { public let index: Int; public let lastSourceRoot: String?; public let lastUsed: Int; public let distance: Int? }` and `public enum SlotPick { public static func order(_ slots: [SlotSnapshot], sourceRoot: String) -> [Int] }` — same source root first, then smallest non-nil `distance`, then oldest `lastUsed`; ties by index.
  - `enum AcquireError: Error, Equatable { case timedOut }` and `enum Acquire { static func lease(layout: SlotLayout, config: Config, tree: SourceTree, head: String, timeout: Duration?, log: @Sendable (String) -> Void) async throws -> SlotLease }` — tries `SlotPick.order` with `SlotLease(tryLocking:)` + `Busy.check`, creating slots lazily up to `slotCount`; retries every 1 s; logs holders once when waiting starts.

- [ ] **Step 1: Write the failing tests**

```swift
@Test func pickPrefersSameTreeThenClosestThenLRU() {
  let s = [SlotSnapshot(index: 0, lastSourceRoot: "/b", lastUsed: 5, distance: 2), SlotSnapshot(index: 1, lastSourceRoot: "/a", lastUsed: 9, distance: nil),
           SlotSnapshot(index: 2, lastSourceRoot: "/c", lastUsed: 1, distance: nil), SlotSnapshot(index: 3, lastSourceRoot: nil, lastUsed: 0, distance: 0)]
  #expect(SlotPick.order(s, sourceRoot: "/a") == [1, 3, 0, 2])
}
@Test func twoLeasesFromSameTreeGetDifferentSlots() async throws   // first lease held; second Acquire returns index != first
@Test func thirdWaitsAndTimesOut() async throws                    // slotCount 2, both held → throws AcquireError.timedOut after ~1 s with timeout .seconds(1)
@Test func killedRunnerWithLiveGroupKeepsSlotBusy() async throws    // spawn /bin/sleep 30 in own pgrp; write OwnerRecord with a dead runner identity and live group → Busy.check == .busy
@Test func stoppedOrphanIsReclaimed() async throws                  // spawn sleep, SIGSTOP it, record dead runner + that group → Busy.check == .free and the process is gone
@Test func reusedPidIsNotTrusted() async throws                     // OwnerRecord.group = ProcessIdentity(pid: getpid(), startSeconds: 1, startMicros: 0) → .free, nothing signalled
@Test func runningProcessWithCwdInSlotWithoutRecordIsBusy() async throws // owner.json has only a dead runner; spawn sleep with cwd under tree → .busy
```

- [ ] **Step 2: Run** `swift test --filter "LeaseTests|SlotPickTests"`; expected: compile failure.
- [ ] **Step 3: Implement** the interfaces above. `Busy.check` order: no `owner.json` → cwd scan; `group` present → `isAlive && groupHasMembers` is busy, except `!runner.isAlive && group.isStopped` → `kill(-pgid, SIGKILL)`, wait until `!group.isAlive`, `.free`; `group` nil and `runner.isAlive` → busy; `group` nil and runner dead → cwd scan (kill stopped, busy if any running).
- [ ] **Step 4: Run** the same filter; expected: pass.
- [ ] **Step 5: Commit** `git commit -am "Lease slots with flock plus process-group identity"`

---

### Task 9: `SlotIO` runner

**Files:**
- Create: `Sources/SlotIO/Runner.swift`
- Test: `Tests/SlotIOTests/RunnerTests.swift`

**Interfaces:**
- Consumes: Tasks 2, 6, 7, 8.
- Produces: `public enum Runner { public static func run(command: [String], cwd: FilePath, config: Config, cacheRoot: FilePath, timeout: Duration?) async -> Int32 }` — the whole `roost run`: locate (nil → run `command` in place with inherited stdio and return its status), acquire, `resetMixed` when HEAD differs, `Mirror.sync`, spawn, stream, release, write `LastUse`, enforce `maxTotalGiB` (Task 10's `Disk.enforce`, called through a closure parameter `afterRun: (SlotLayout, Config) async -> Void` so this task does not depend on Task 10).
- Spawn: `Subprocess.run(.name(command[0]) /* or .path when absolute */, arguments: mapped, workingDirectory: mapped cwd, platformOptions: opts, input: .fileDescriptor(.standardInput, closeAfterSpawningProcess: false), output: .sequence, error: .sequence)`, with `opts.processGroupID = 0` and `opts.preSpawnProcessConfigurator` adding `POSIX_SPAWN_START_SUSPENDED` to the attr flags. In the body: write `OwnerRecord` with `group = ProcessIdentity.of(pid)`, then `kill(pid, SIGCONT)`; pump `standardOutput`/`standardError` through two `OutputRewriter`s to fd 1/2.
- Signals: install `DispatchSource`-free handlers with `sigaction` that forward SIGINT/SIGTERM/SIGHUP to `-pgid`. After the leader exits: `SIGTERM` the group, poll `groupHasMembers` up to 5 s, `SIGKILL`, poll until empty. Release and `LastUse` write go in `defer { await withTaskCancellationShield { … } }`.

- [ ] **Step 1: Write the failing tests**

```swift
@Test func runsInSlotAndRewritesOutput() async throws   // TempRepo + worktree; command ["/bin/sh", "-c", "pwd; echo $PWD/x.swift:1: error >&2"]; capture via a pipe passed as stdout/stderr override → lines name the worktree, not the slot; status 0
@Test func exitStatusAndSignalPassThrough() async throws // ["/bin/sh","-c","exit 7"] → 7; ["/bin/sh","-c","kill -TERM $$"] → 143
@Test func outsideSourceTreeRunsInPlace() async throws  // cwd = main checkout → pwd output equals main checkout path
@Test func unbornHeadRunsInPlace() async throws
@Test func lingeringGroupMemberIsKilledBeforeRelease() async throws // ["/bin/sh","-c","(sleep 30 &) ; exit 0"] → after return, no process with cwd under slot
@Test func secondRunAfterUnchangedTreeWritesNothing() async throws  // run twice; second Mirror stats.written == 0 (expose stats via LastUse or a test hook)
```
(For capture, `run` takes internal `stdout: FileDescriptor = .standardOutput, stderr: FileDescriptor = .standardError` parameters.)

- [ ] **Step 2: Run** `swift test --filter RunnerTests`; expected: compile failure.
- [ ] **Step 3: Implement `Runner.run`** as specified.
- [ ] **Step 4: Run** `swift test --filter RunnerTests`; expected: pass.
- [ ] **Step 5: Commit** `git commit -am "Run routed commands in a leased slot with output and status passthrough"`

---

### Task 10: `SlotIO` disk accounting, DerivedData lookup, GC

**Files:**
- Create: `Sources/SlotIO/Disk.swift`, `Sources/SlotIO/DerivedData.swift`, `Sources/SlotIO/GC.swift`
- Test: `Tests/SlotIOTests/GCTests.swift`

**Interfaces:**
- Produces:
  - `enum Disk { static func allocatedBytes(_ path: FilePath) throws -> Int64 /* no-follow walk, st_blocks * 512 */; static func enforce(layout: SlotLayout, config: Config) async }`
  - `enum DerivedData { static func folders(workspaceUnder tree: FilePath, root: FilePath = ~/Library/Developer/Xcode/DerivedData) async -> [FilePath] }` — for each `*/info.plist`, `plutil -convert json -o - <plist>` via Subprocess, parse `WorkspacePath` with `JSON.parse`, match prefix `tree + "/"`.
  - `public struct GCAction: Sendable, Equatable { public enum Reason: Sendable { case beyondCount, aged, overCap }; public let slot: Int; public let reason: Reason; public let bytes: Int64 }` and `public enum GC { public static func collect(layout: SlotLayout, config: Config, now: Int, dryRun: Bool, derivedDataRoot: FilePath) async throws -> [GCAction] }`
  - Removing a slot: hold its lease + `Busy.check == .free`; `git worktree remove --force <tree>` (fall back to `Dir.removeTree` + `git worktree prune`); remove its DerivedData folders; remove the slot root.

- [ ] **Step 1: Write the failing tests**

```swift
@Test func removesSlotsBeyondCountAndAged() async throws // 3 slots, slotCount 2, slot 2 lastUsed 30 days ago → actions [.beyondCount for 2] ; with gcMaxAgeDays 14 also .aged for an old one
@Test func skipsBusySlot() async throws                  // hold a lease on slot 0 aged → not in actions, still on disk
@Test func overCapEvictsLRUWholeSlots() async throws     // maxTotalGiB tiny (use bytes override param) → oldest idle removed first, tree and .build gone
@Test func removesOnlyMatchingDerivedData() async throws // fake DerivedData root with two folders (info.plist via `plutil -create`/`-insert`), one under slot tree → only that removed
@Test func dryRunRemovesNothing() async throws
```
(`collect` and `enforce` take an internal `capBytes: Int64? = nil` override for tests.)

- [ ] **Step 2: Run** `swift test --filter GCTests`; expected: compile failure.
- [ ] **Step 3: Implement** the interfaces above.
- [ ] **Step 4: Run** `swift test --filter GCTests`; expected: pass.
- [ ] **Step 5: Commit** `git commit -am "Cap slot disk usage and collect stale slots with their DerivedData"`

---

### Task 11: `Roost` API and `roost` CLI

**Files:**
- Modify: `Sources/Roost/Roost.swift` (re-export: `@_exported import` of `SlotCore`; public facades `Roost.run`, `.status`, `.gc`, `.hook`)
- Create: `Sources/SlotIO/ConfigLoading.swift` — `extension Config { static func load(mainRoot: FilePath?) throws -> Config }` merging user then repo file; unknown keys ignored, wrong types throw.
- Create: `Sources/slot/Slot.swift` (replaces `main.swift`)
- Test: `Tests/SlotIOTests/ConfigLoadingTests.swift`, `Tests/SlotIOTests/CLITests.swift`

**Interfaces:**
- Consumes: everything above.
- Produces CLI (`@main struct RoostCommand: AsyncParsableCommand`, subcommands):
  - `roost run [--slot-count N] [--timeout S] -- <command…>` → `Runner.run` with `afterRun: Disk.enforce`; `AcquireError.timedOut` → exit 75.
  - `roost status [--json]` → one line per slot: `slot-<k> busy|free <size> <source root of holder or last user> <last used>`; `--json` emits an array of objects with keys `slot`, `state`, `bytes`, `sourceRoot`, `usedAt`.
  - `roost gc [--dry-run]` → prints actions.
  - `roost hook pre-tool-use` → reads all stdin, `PreToolUse.respond(…, isSourceTree: { await SourceTreeLocator.locate(cwd: FilePath($0)) != nil }, routed: config.routedCommands)`, writes bytes to stdout, always exits 0.

- [ ] **Step 1: Write the failing tests**: config merge (repo overrides user; missing files → `.defaults`; `"slotCount": "3"` throws); CLI tests run the built `roost` binary (`swift build` product path from `#filePath`) for `hook pre-tool-use` with a fixture stdin and for `run --timeout 1` against a fully leased layout (exit 75).
- [ ] **Step 2: Run** `swift test --filter "ConfigLoadingTests|CLITests"`; expected: fail.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `swift test`; expected: whole suite passes.
- [ ] **Step 5: Commit** `git commit -am "Add slot CLI and public Roost API"`

---

### Task 12: Plugin, skill, README, CI

**Files:**
- Create: `.claude-plugin/plugin.json`, `.claude-plugin/marketplace.json`, `hooks/hooks.json`, `skills/roost/SKILL.md`, `README.md`, `.github/workflows/ci.yml`

- [ ] **Step 1: Check the plugin schema** at https://code.claude.com/docs/en/plugins and https://code.claude.com/docs/en/plugin-marketplaces; write the manifests to it. `hooks/hooks.json` registers `PreToolUse` with matcher `Bash` and command `roost hook pre-tool-use`.
- [ ] **Step 2: Write `SKILL.md`** (one screen): build and test through `roost run --` (the hook adds it); when a build waits, run `roost status`; never edit files under `~/Library/Caches/roost`; diagnostics already name your worktree; `.xcresult` and crash logs name the slot copy.
- [ ] **Step 3: Write `README.md`**: problem and measured numbers from the spec; install (`swift build -c release` and copy `.build/release/roost` onto `PATH`); `/plugin marketplace add d-date/roost` + `/plugin install`; the equivalent manual `settings.json` hook snippet; config keys and defaults; limits (Xcode GUI, artifacts keep slot paths, absolute-path project references, builds that bypass the hook); prior art (worktrunk, xcslot, xq, plonge); the spec's "Optional tuning" (shared SourcePackages, CAS with the exact prefix-mapping settings and `COMPILATION_CACHE_LIMIT_SIZE`).
- [ ] **Step 4: Write `ci.yml`**: macOS runner with Xcode providing Swift 6.4; `swift build -Xswiftc -warn-long-function-bodies=100 -Xswiftc -warn-long-expression-type-checking=100 2>&1 | tee build.log` then fail if `build.log` contains `warning: instance method` / `warning: global function` / `warning: expression took`; `swift test`; record clean build seconds and one-file incremental seconds into `$GITHUB_STEP_SUMMARY`. Pin actions by commit SHA.
- [ ] **Step 5: Validate**: `claude plugin validate .` if available, else load the plugin locally with `/plugin marketplace add ./` and confirm the hook fires on `swift build` in a test worktree.
- [ ] **Step 6: Commit** `git commit -am "Ship as a Claude Code plugin with skill, hook, and CI"`

---

### Task 13: Acceptance test

**Files:**
- Create: `Tests/Acceptance/run.sh`, `Tests/Acceptance/Fixture/` (Xcode app `FixtureApp.xcodeproj` with one target depending on local package `Fixture/Lib` with two modules)

- [ ] **Step 1: Write `run.sh`** taking a repo path, a build command for xcodebuild, and one for `swift build`. With `slotCount` 1 and a fresh cache root, it performs: build T1; rebuild T1; edit one Swift file; delete one source file; switch to branch T2; switch back to T1. Each step runs through `roost run --` from an agent worktree, then counts executed `SwiftCompile`, `CompileC`, `Ld` lines in the log, records wall time and `roost status --json` bytes, and compares `shasum -a 256` of the built binary against a clean build of the same tree in a separate scratch checkout.
- [ ] **Step 2: Run on the fixture**; expected: every checksum matches; the unchanged rebuild executes 0 compile tasks; the single-file edit compiles only the edited module and its dependents.
- [ ] **Step 3: Run on a large app repository** (`App.xcworkspace`, scheme `App`, simulator destination, `-skipPackagePluginValidation -skipMacroValidation`) with free disk ≥ 40 GiB; record the results. If a criterion fails, stop and report the step, counts, and log excerpt rather than tuning the test.
- [ ] **Step 4: Commit** `git commit -am "Add acceptance run and record results"`
