# Roost design

Date: 2026-12-10
Repository: `d-date/roost` (public, MIT)

## Intent

Coding agents (Claude Code subagents with `isolation: "worktree"`, EnterWorktree, `claude --worktree`) create a git worktree per task and build inside it. Each worktree path gets its own Xcode DerivedData folder (Xcode names it after a hash of the workspace path) and its own SwiftPM `.build`. Disk usage grows with the number of agents, not with the amount of work.

Measured on the motivating repo, a large iOS app repository (about 280 Swift package modules) (Xcode 27.2, 2026-12-10):

- 88 worktrees, about 100 GiB; free space fell to 18 GiB, later to 8 GiB.
- Tracked files per checkout: about 70 MiB. The checkout itself is cheap.
- Per worktree: SwiftPM `.build` 1–5 GiB; DerivedData 16–17 GiB with test bundles, 3.6 GiB for a plain app `build`.
- More than 6 agents run at once.

The goal is to cap build-artifact disk usage at a fixed number of slots, independent of how many agent worktrees exist, while keeping incremental builds warm.

## Goals

- Build artifacts (DerivedData project folder, `.build`) exist once per slot, not once per worktree.
- An agent in any worktree builds and tests with `xcodebuild`, `swift build`, `swift test` and gets an incremental build when the slot last built a similar tree.
- Text the agent reads from the build's stdout/stderr (diagnostics, test failures) names files in the agent's own worktree, not the slot. Artifacts written by the build (`.xcresult`, dSYMs and debug info, generated sources, script outputs) keep slot paths; see "Path scope".
- Works automatically for Claude Code agents through a hook; works manually through a CLI.
- Written in Swift on Apple packages (swift-system, swift-argument-parser). Ships a library, a CLI, a Claude Code skill, and a hook config, all public.

## Non-goals

- Worktrees created by hand (`example-app-*` siblings). Only paths under `<repo>/.claude/worktrees/` are routed.
- The Xcode GUI. Xcode opens the worktree directly and builds in place.
- Cleaning up existing caches. Plonge (mattt/plonge) does after-the-fact cleanup; this tool prevents growth.
- Compilation caching (CAS) as a default. See "Approaches".
- Linux and Windows.
- Copying build products back to the worktree (xcslot's `--products-to`). Add when an agent needs an `.app` outside the slot.

## Anti-goals

- Deleting data that exists only in a worktree. The tool itself never deletes or rewrites anything inside a worktree and only writes inside slots. The one exception is outputs the caller explicitly directs there (`-resultBundlePath` and the other output flags in "Path scope"), which the build writes as it would without the tool.
- Silent wrong builds: building stale sources because mirroring skipped a changed file.
- A build that hangs forever waiting for a slot with no way to see who holds it.

## Approaches considered

| Approach | Disk | Parallelism | Complexity | Verdict |
|---|---|---|---|---|
| A. Worktree is the slot: `WorktreeCreate` hook leases one of N fixed worktree paths | N × artifacts | Max N agents | Small | Rejected: more than 6 concurrent agents; 12 slots × 16 GiB does not fit |
| 1. Build slots (xcslot model, in Swift): worktrees stay unlimited; each build mirrors the worktree into one of N fixed-path slots and runs there | N × artifacts | Unlimited agents, N concurrent builds, rest queue | Medium | **Chosen** |
| 1'. Per-worktree DerivedData + shared CAS + shared SourcePackages, evict DerivedData LRU | agents × 3.6–16 GiB peak, plus CAS growth | Unlimited | Small | Rejected by measurement (below) |
| Use xcslot (TypeScript/Bun) as-is | Same as 1 | Same as 1 | None | Rejected: requirement is Swift on Apple packages, published as our own library |

Measurement behind 1' (Development scheme, simulator `build`, second worktree at a different path sharing CAS and SourcePackages):

- Without correct prefix mapping: 295 cache hits, 2758 misses; no `SwiftCompile` hit.
- With `SWIFT_ENABLE_PREFIX_MAPPING`, `SWIFT_ENABLE_PROJECT_PREFIX_MAPPING`, the CLANG equivalents, and `SWIFT_OTHER_PREFIX_MAPPINGS="<worktree>=/^repo <pkgs>=/^pkgs"`: 1460 hits, 1595 misses; the second cold build still took 568 s. Linking (455 `Ld` steps) is never cached.
- CAS grew about 5 GiB per build (10 GiB after two).
- Note: `ENABLE_PREFIX_MAPPING` / `ENABLE_PROJECT_PREFIX_MAPPING` alone do not reach the Swift compiler (no `-scanner-prefix-map` in the log). The Swift settings are defined in swift-build `Sources/SWBUniversalPlatform/Specs/Swift.xcspec`.

Prior art reviewed: worktrunk (Rust; CoW copy of ignored files, prune of integrated worktrees), xcslot (TypeScript; build slots, timestamp-preserving mirror, path rewrite), xq (Swift; build queue, simulator leases, JSON state under a file lock), plonge (Go; safe cache cleanup, activity from git HEAD log and Claude transcripts).

## Design

### Terms

- **Source tree**: the worktree the agent works in, e.g. `<repo>/.claude/worktrees/agent-abc`.
- **Slot**: a fixed directory `~/Library/Caches/roost/<repo-key>/slot-<k>/` holding `tree/`, a git worktree of the same repository. Its absolute path never changes, so Xcode's DerivedData folder for it and SwiftPM's `tree/**/.build` are reused build after build. Slot directories are always reached by opening the cache root and descending through `<repo-key>` and `slot-<k>` with `O_NOFOLLOW`: if the cache root or any of those is a symlink, `run`, `status`, and `gc` fail with an error instead of following it, as slot creation does.
- **repo-key**: the last path component of the main worktree, cut to its first 200 bytes on a character boundary so the key fits in a file name, plus a short hash of its absolute path, e.g. `example-app-1a2b3c`.

### Slot lifecycle

1. **Create** (first use of slot k, or `<slot>/tree` missing): `git worktree add --force --force --detach <slot>/tree <source HEAD>`. Created lazily, up to N. `--force` is what lets `add` reuse a path that git still has registered but whose directory is gone (for example after the user cleared `~/Library/Caches`); without it `add` refuses. The second `--force` also overrides a registration left `locked` ("initializing") by an `add` killed with `SIGKILL` during its checkout, which would otherwise refuse every later `add` of the path, even after `gc` removed the slot. If `<slot>/tree` exists but is not this slot's own detached worktree of this repository, it is removed with the no-follow walk (an invalid `.git` file or symlink is unlinked, never followed) and recreated. Valid means all of: `git -C <slot>/tree rev-parse --absolute-git-dir` is a directory directly under `<common dir>/worktrees/`; that admin directory's `gitdir` file names `<slot>/tree/.git`; HEAD names a commit (`rev-parse --verify --quiet HEAD^{commit}`; an `add` killed before `update-ref` leaves the null id); and HEAD is detached. A matching common dir alone is not enough: a `tree/.git` pointing at the main checkout's `.git` passes it, and the later mixed reset would rewrite the main checkout's HEAD and index.
2. **Lease**: a slot is busy when either (a) another process holds an exclusive `flock` on `<slot>/lock`, or (b) `<slot>/owner.json` names a process group that still exists. Because pids and pgids are reused, `owner.json` stores each recorded process's start time (`kp_proc.p_starttime` from `sysctl(KERN_PROC_PID)`), and a recorded pid or pgid counts as "the same process" only when a process with that id exists and its start time matches. "Exists" in rule (b) and in the reclaim rule below always means this identity check, never a bare `kill(…, 0)`; signals are sent only after the check passes. A group counts as alive while any process is a member (`sysctl(KERN_PROC_PGRP, pgid)` returns entries), even after its leader exited: the kernel does not reuse a pid as long as it is still in use as a process group ID, so remaining members belong to our build. If a process with pid = pgid exists but its start time differs, the group was reused and does not count. The lock descriptor is opened `O_CLOEXEC`, so build processes never inherit it and long-lived descendants (build service daemons) cannot pin a slot. Condition (b) covers the case where `roost run` itself was `SIGKILL`ed while its build kept running: the kernel drops the lock, but the slot stays busy until that process group is gone. To make the pgid known before any build code runs, the child is spawned with `POSIX_SPAWN_SETPGROUP` (pgid 0, so pgid = child pid) and `POSIX_SPAWN_START_SUSPENDED`, set through Subprocess's Darwin `PlatformOptions.preSpawnProcessConfigurator`; `roost run` then writes `owner.json` (pgid, pid, source tree, command, start time) atomically and sends `SIGCONT`. If `roost run` is killed between spawn and `SIGCONT`, the child stays stopped and its group is alive, which rule (b) would read as busy forever. So rule (b) has one exception: when the `owner.json` pid (the `roost run` process) no longer exists and the group leader is stopped (`SSTOP` in `sysctl(KERN_PROC_PID)`), the acquirer sends `SIGKILL` to the group (after the identity check on the leader), waits until the leader no longer passes the identity check, and treats the slot as free. A build the user suspended with Ctrl-Z is not affected, because its `roost run` is still alive. The remaining window, `roost run` killed after spawn but before `owner.json` names the child, is covered by a cwd scan: before it prepares the slot (`worktree add`, mirror, mixed reset), `roost run` writes `owner.json` with only its own pid and start time, and, if preparation fails, handles it as a release does (step 5): removed, or kept with `"escaped": true` while a process such as a hook's background writer still has its cwd in `<slot>/tree`; whenever an acquirer finds that pid dead and no child recorded, it lists processes whose current directory is under `<slot>/tree` (`proc_listallpids` + `proc_pidinfo(PROC_PIDVNODEPATHINFO)`). Stopped ones (they never ran) are killed; any running one makes the slot busy. The same scan covers a `roost run` killed during preparation: the git process that checks out the new worktree, or runs the reset, has its cwd in `<slot>/tree`. Not covered: the short window in which the parent `git worktree add` (cwd in the source tree) has created `<slot>/tree` but has not yet started the checkout. Test: kill `roost run` while its child is suspended; the next `roost run` reclaims the slot. `owner.json` content is for display; the lock plus pgid liveness decide busy/free. When `owner.json` names a group that no longer exists, the acquirer runs the cwd scan without signalling anything before it declares the slot free: a `roost run` that was `SIGKILL`ed never marked descendants that left the group (see step 5), and any live one under `<slot>/tree` keeps the slot busy. The scanning process itself never counts. The same busy rule is used by pick, `roost status` (shows busy/free and the holder), and `gc`.
3. **Pick**: order candidates: the slot whose `last.json` names the same source tree, then slots whose last source HEAD is an ancestor-or-equal of the current source HEAD (closest first, by `git merge-base`), then least recently used. Try each with a non-blocking `flock`; after acquiring, re-check condition (b) and release and move on if it fails. If every slot is busy, retry the whole order once per second, printing one stderr line naming each holder (from `owner.json`) when the wait starts. `--timeout S` exits with status 75 (`EX_TEMPFAIL`) after S seconds; the default waits indefinitely.
4. **Mirror** (see below), then run, then write `last.json` (source tree, source HEAD, time) and release.
5. **Signals**: the child runs in its own process group. When the leader exits (normally or after a forwarded SIGINT/SIGTERM/SIGHUP), `roost run` sends `SIGTERM` to any processes left in the group, waits up to 5 seconds, sends `SIGKILL` to what remains, and waits until the group is empty before it releases. A slot is never released while any process of its build can still write to it. When roost's stdout or stderr is closed under it (`roost run -- … | head`), it closes its read end of that stream's pipe, so the build's next write to it gets its own `SIGPIPE`, or `EPIPE` if it ignores the signal, as without roost; the other stream keeps flowing, and when the leader exits the group is drained as above. roost itself ignores `SIGPIPE` while the build runs, so it gets `EPIPE` instead of dying with the slot held, and the build is spawned with default dispositions. Before deleting `owner.json`, the release runs the cwd scan on `<slot>/tree`: if a live process other than `roost run` still has its current directory there (a descendant that left the group with `setsid` or `setpgrp`), `owner.json` is kept with `"escaped": true`, and rule (b) then treats the slot as busy, whether or not the recorded group still exists, for as long as the scan finds any live process there (stopped ones included; nothing is signalled). Limit: an escaped process whose current directory is outside `<slot>/tree` cannot be detected and does not keep the slot busy. The release runs in `defer` with a cancellation shield so a cancelled task still writes `last.json`; this does not cover `SIGKILL`, which is what rule (b) is for.
6. **Remove**: `roost gc` takes each slot's lock non-blocking, applies the same pgid check, and skips busy slots. It removes slots beyond N, slots unused for longer than `gcMaxAgeDays`, and, when total slot usage exceeds `maxTotalGiB`, least recently used slots until under the cap. Removing a slot removes `<slot>/tree` in-process with the no-follow walk while the lease is held, then removes only its own registration, the `<common dir>/worktrees/<id>` entry whose `gitdir` file names `<slot>/tree/.git`, with the same no-follow walk (a `git worktree remove` subprocess could go on deleting after a `SIGKILL`ed `gc` released the lease, and `git worktree prune` would also drop the user's other worktrees whose directories are missing) and its DerivedData folders (every folder whose `info.plist` `WorkspacePath` is under `<slot>/tree`, listed again while the slot's lease is held, just before deletion, so a folder a build added after the slot was measured goes too). `gc` never touches anything outside the cache root and DerivedData folders it can prove belong to a slot. `roost run` runs the same size check after each build and, while over the cap, removes whole idle slots (tree, `.build`, and DerivedData, as above) least recently used first.

### Mirror

Input set: `git -C <source> ls-files -z --cached --others --exclude-standard` (tracked plus untracked-not-ignored). Ignored files, including build outputs, are never mirrored.

A path listed by `--cached` that does not exist in the source (deleted but not yet staged) is treated as absent.

For each present path, compare the source and slot entries by type (regular file / symlink), then:

- Regular file: if the slot entry is missing, a different type, a different size, or different bytes → write the source bytes to a temp file in the same slot directory and `rename` it over the slot path. The temp name is `.slot-tmp-<random hex>`, independent of the destination name so a 255-byte name still fits the component limit, created exclusively (`O_CREAT | O_EXCL`, or `symlinkat` for symlinks) and retried with a new suffix on `EEXIST`, so an existing entry, which may be a mirrored input, is never reused or removed. A temp file left by a crash stays in the slot as an untracked hidden file. The new file keeps its fresh mtime (the time of the write). Copying the source mtime is wrong: a source file edited before the slot's last build would look older than the build outputs and be skipped.
- Regular file with identical bytes → leave it untouched, so its inode and mtime stay and the build sees it as unchanged. If only the executable bit differs, `chmod` it (mtime is unaffected, ctime changes).
- Symlink: compare link targets; replace the link when they differ. A relative target that resolves outside the source root (resolved from the link's directory, through symlinks, as for absolute arguments) is written as that absolute path, and compared as such, because the same relative target would resolve beside the slot under `~/Library/Caches`; a link to a shared directory of the main checkout (`shared -> ../../../shared`) would dangle. A relative target that resolves inside but leaves the root on the way, resolved one component at a time through symlinks, is rewritten as the path from the link's directory to where it resolves: it climbs above the root and back in by the worktree's own directory name (the slot's root is named `tree`), or passes through a link that leads outside (or an absolute link, which the slot keeps verbatim) and back in, which in the slot would reach the live source. Targets whose resolution stays under the root, such as a versioned framework's `Bar -> Versions/Current/Bar`, are copied verbatim, so they still work when the build copies the directory elsewhere.

All slot-side file operations walk from a descriptor for `<slot>/tree`, one path component at a time, with `openat(…, O_NOFOLLOW | O_DIRECTORY)` (swift-system `FileDescriptor.open(_:_:options: [.noFollow, .directory])` relative to the parent descriptor); creation, `rename`, and deletion use the `*at` calls on that parent descriptor. If an ancestor component in the slot is a symlink or a non-directory, it is removed with `unlinkat` and replaced by a directory before descending. If the slot entry at a mirrored file or symlink path is a directory (for example a generated directory left by an earlier build where the new tree has a file of the same name), it is removed recursively with the same no-follow `*at` walk (`unlinkat` on entries, `AT_REMOVEDIR` on directories) before the file is written. Everything removed this way is slot content, never source content. Symlinks inside the slot are therefore only ever leaf entries mirrored from the source and are never followed, so no write, rename, or delete can reach outside the slot. Source-side reads use the same `O_NOFOLLOW` walk from the source root.

There is no metadata fast path: bytes are always compared. Reading every input is cheap at the target scale (about 70 MiB tracked on the motivating repo, page-cached after the first run), and skipping on size + mtime can miss same-size edits. If profiling later shows the read dominates, add a fast path keyed on (inode, size, mtime ns, ctime ns) of the source file, which a replacement cannot keep equal.

`<slot>/manifest` records the path set of the last mirror. It is crash-safe: before copying anything, the manifest is atomically rewritten (temp + `rename`) to the union of the previous set and the new input set; after the mirror completes, it is rewritten to the new input set. A mirror interrupted by `SIGKILL` therefore leaves every file it may have written listed, and the next mirror deletes the ones the new source no longer has. Paths in that set or tracked at the slot HEAD that are absent from the new input set are deleted from the slot. Ignored files in the slot (`.build`, generated files) are kept. Deletion removes files and symlinks only; a directory found at a deletion path is left in place, because it is either an ancestor of a path just mirrored (an old file `a` replaced by an input `a/b`) or a build output.

Submodules are out of scope until a target repo uses them.

After a successful mirror and before the build, when the source HEAD commit differs from the slot HEAD, `roost run` moves the slot's detached HEAD and index with `git -C <slot>/tree reset --quiet <sha>` (mixed reset). The reset comes after the mirror for crash safety: the slot HEAD's tracked paths are part of the deletion set, and checkout files that `worktree add` wrote are in no manifest, so resetting first and then being interrupted would lose the only record of paths only the old HEAD tracked. An interrupted mirror leaves the old HEAD in place, and the next run deletes them. It never runs `checkout` or `reset --hard` in the slot: those rewrite working-tree files and reset their mtimes, which would turn every branch switch into a cold build. The commit is always present because slots are worktrees of the same repository and share its object store. Mirroring has already made file contents match the source. Before the reset, `index.lock` and `HEAD.lock` in the slot's git dir are removed: the slot is leased and was found free, so no git is working in it, and a lock there was left by a reset or checkout killed with `SIGKILL` (including the kill of a stopped git by the reclaim rule), which would otherwise fail every later reset.

Git state supported inside the slot: `HEAD` equals the source HEAD, so `git rev-parse HEAD` and `git describe` match. The index is the commit's tree, not the source's index: staged-versus-unstaged differences, `git diff --cached`, and scripts that read the index do not reproduce the source. Ignored files a previous build generated stay in the slot, exactly as they would in a long-lived checkout that switches branches; a build whose correctness depends on a clean ignored state is not supported.

### Run

`roost run [--slot-count N] [--timeout S] -- <command> [args...]`

- Resolves the source tree root from the current directory (`git rev-parse --show-toplevel`) and the main repository root as the parent of `git rev-parse --path-format=absolute --git-common-dir`. The directory is a source tree when its root is under `<main root>/.claude/worktrees/`. The same check is used by the hook, and works from any subdirectory of the worktree. Limit: in a bare-repository layout (`repo.git/` plus `main/`) or a checkout made with `--separate-git-dir`, the common dir's parent is not the checkout holding `.claude/worktrees/`, so no tree there is a source tree and every build runs in place, unrouted and without a message; running in place is the fail-safe outcome.
- Maps the working directory into the slot, creating it there with the no-follow walk when the mirror did not (an empty or fully ignored directory has no inputs). Maps arguments according to "Path scope".
- Runs the command as a child process in its own process group with the mapped cwd, inherited environment, and stdin. Every git that `roost run` runs itself (locating the tree, worktree checks, `worktree add`, the mirror's listings, the reset) unsets the repository-local variables listed by `git rev-parse --local-env-vars` (`GIT_DIR`, `GIT_INDEX_FILE`, `GIT_WORK_TREE`, `GIT_COMMON_DIR`, `GIT_OBJECT_DIRECTORY`, `GIT_CONFIG_PARAMETERS`, …): a `pre-commit` hook or `git rebase -x` exports them, and they would point roost's `git -C` at the caller's repository and index. The build inherits them unchanged. Terminal handling uses the controlling terminal, opened once as `/dev/tty` (`O_NOCTTY`), not stdin, which may be `/dev/null` or a pipe while the build still opens `/dev/tty` for a prompt; when that open fails there is no controlling terminal and none of the following applies. When the terminal's foreground group is `roost run`'s (a command typed at an interactive shell) and either that group is not its parent's (a job-control shell made it a job, as leader or as a later pipeline member such as `echo | roost run …`) or stdin is a terminal (a wrapper such as `sh -c` or `make` without job control), so that a script without job control running `roost run … &`, which keeps the script's group and gets stdin `/dev/null`, keeps its terminal, the build's group is made the foreground group (`tcsetpgrp`, with `SIGTTOU` blocked) before `SIGCONT`, and the terminal is handed back after the group drains, on every path that runs Swift code; otherwise nothing changes, which is the hook's case. Limit: the hand-over ignores pipeline siblings, so in `roost run … | less` the pager becomes a background group and stops on reading the terminal until `fg`; siblings that do not read it (`| tee`, `| xcpretty`) are unaffected. A build stopped by job control while there is a controlling terminal (Ctrl-Z, or `SIGTTIN` when `roost run` is not in the foreground) makes `roost run` take the terminal back and stop itself with `SIGTSTP`; when continued, it hands the terminal over again and continues the build. If `roost run`'s group is orphaned, the kernel discards that `SIGTSTP` and the build is continued at once, with the terminal if it can be handed over. If it cannot (the shell that started `roost run` in the background has exited, or `roost run` runs under a terminal without job control, as in `expect` or a pty CI job, with stdin not the terminal, which it cannot tell from `roost run … &` in a script), the build's group gets `SIGHUP` before the `SIGCONT`, as the kernel treats an orphaned stopped group: a build stopped on reading the terminal would otherwise stop again at once, forever, holding the slot.
- Streams stdout and stderr as they arrive, holding back only a possible partial match of `<slot>/tree` (or a full one waiting for the byte that decides its boundary), so a prompt without a newline shows at once, and replaces occurrences of `<slot>/tree` that are followed by `/`, end of line, or a non-path character (`:`, `'`, `"`, whitespace, `)`) with the source root. Exit status is passed through (signals as 128+n).
- Rejects a slot count outside 1...64 with exit status 64, from the CLI and from library callers alike.
- Refuses build-skipping modes (an argument `--skip-build`, as in `swift test --skip-build` or `swift run --skip-build`, or `test-without-building`) in a source tree with exit status 69 and one stderr line, before it leases, syncs, or mirrors anything. A slot's artifacts may come from another tree, configuration, or target, and tracking their provenance is out of scope; build and test in one command instead. Outside a source tree the command runs in place as usual.
- Runs at most one slot build per process: the signal forwarding state is process-wide, so a library caller that starts a second `Roost.run` while one is active in the same process gets exit status 70 and a stderr message instead of a second run. Separate `roost run` processes are unaffected.
- Does not add build settings. DerivedData stays in Xcode's default location so the shared `ModuleCache.noindex` and `SDKExplicitPrecompiledModules` stay shared.

### Path scope

Arguments, handled per element of argv:

- Inputs under the source root are mapped into the slot: a bare absolute path, and the value of `-flag=/abs` or `-flag /abs` forms. This includes `-workspace`, `-project`, `--package-path`, `-xctestrun`, and `-derivedDataPath` / `--scratch-path` (mapping these keeps build outputs out of the worktree). The source root is physical (`realpath`), so an absolute path that does not start with it is matched again after resolving symlinks in its longest existing prefix (the rest, not yet created, is appended): `-project "$PWD/App.xcodeproj"` under a symlinked directory, or `/tmp/…` on macOS, is mapped like its physical spelling. An absolute path with a `..` component is matched only after that resolution, never by its literal prefix: `<source>/../b` starts with the source root but names a sibling, and mapping it would give `<slot>/tree/../b`, beside the slot. A path that still does not match is passed through as written.
- Output flags are left unmapped so results land where the caller asked: `-resultBundlePath`, `-archivePath`, `-exportPath`, `-testProductsPath`. They are written by the build directly into the worktree path given. A relative value is first made absolute against the caller's original cwd (not the slot cwd), so `-resultBundlePath results.xcresult` still lands next to the caller.
- A relative argument or `-flag=` value with a `..` component, whose first component is `.`, `..` or an entry of the caller's original cwd, is made absolute against that cwd and resolved like an absolute path (symlinks in its longest existing prefix, then `..`), never collapsed lexically: `../link/../Pkg` goes where `link` leads. If it lands outside the source root it is passed as that resolved path, so `--package-path ../b` still names the sibling worktree rather than a directory beside the slot; if it lands inside, it is mapped to its slot path. Attached flags and settings such as `-I../inc` or `HEADER_SEARCH_PATHS=../inc` are not path-shaped and pass through.
- Everything else is passed through unchanged.

Not mapped, by design: environment variables, absolute paths inside project files, `Package.swift`, `Package.resolved`, or xcconfig files, and local package references by absolute path. Relative references (the norm in Xcode projects and SwiftPM manifests) resolve inside the slot automatically. A project that references its own checkout by absolute path builds against the worktree's files for those references and is not supported.

Paths inside artifacts (`.xcresult`, dSYMs and debug info, generated sources, script outputs) name the slot. Opening a crash log or `.xcresult` therefore points at the slot copy, which is the same content as the worktree at build time.

Outside a source tree (not under `<repo>/.claude/worktrees/`), `roost run` executes the command in place unchanged.

### Claude Code integration

- **PreToolUse hook on `Bash`**: `roost hook pre-tool-use` reads the hook JSON from stdin. When `cwd` is inside a source tree, it lexes the command with a small POSIX-shell lexer (words, single and double quotes, backslash escapes, unquoted backslash-newline line continuations, which are dropped, and the operators `&&`, `||`, `;`, `|`). If the lexer meets anything else (`$(`, backticks, `<<`, subshell parentheses, `{`, a `[[` conditional, which may span lines, unbalanced quotes), the command is left unchanged. Otherwise, in every simple command that, after skipping leading `NAME=value` assignments and an optional `env` / `xcrun` prefix, runs `xcodebuild`, `swift build`, or `swift test` (bare name or absolute path to the same tool), it inserts `roost run -- ` right after the assignments, before any `env` / `xcrun` prefix. The inserted `roost` is the resolved absolute path of the running hook executable (`_NSGetExecutablePath` plus `realpath`), single-quoted when it contains characters outside `[A-Za-z0-9/._+-]`: a leading assignment such as `PATH=/usr/bin:/bin` also applies to the lookup of the inserted word, so a bare `roost` might not be found. The examples below write it as `roost`: `FOO=1 xcodebuild` becomes `FOO=1 roost run -- xcodebuild`, and `xcrun xcodebuild` becomes `roost run -- xcrun xcodebuild` (inserting after `xcrun` would make `xcrun` look up `roost` as a developer tool). So `cd ios/app && xcodebuild … | xcbeautify` becomes `cd ios/app && roost run -- xcodebuild … | xcbeautify`. Commands already starting with `roost` (bare or by path) are left alone. Changed commands are returned as `hookSpecificOutput.updatedInput`; unchanged ones produce no output. It never blocks a command. Builds that bypass the hook (shell scripts, Makefiles that call `xcodebuild` internally) build in the worktree as before; `roost run -- make test` routes them manually.
- **Skill** `skills/roost/SKILL.md`: one screen. Build through `roost run`; read `roost status` when a build waits; never edit files under `~/Library/Caches/roost`; diagnostics already point at your worktree.
- **Plugin**: the repository is also a Claude Code plugin and marketplace, following https://code.claude.com/docs/en/plugins (`.claude-plugin/plugin.json`, `.claude-plugin/marketplace.json`, `hooks/hooks.json`, `skills/roost/SKILL.md`), so users run `/plugin install`. The hook command calls `roost` from `PATH`; the README documents installing the binary (`swift build -c release` or Homebrew later) and an equivalent manual `settings.json` snippet. The builder checks the current schema against those docs before writing the files.
- No `WorktreeCreate` / `WorktreeRemove` hooks: worktrees no longer hold build artifacts, so Claude's default creation and cleanup stay as they are.

### Configuration

`~/.config/roost/config.json`, overridden per repo by `<repo>/.roost.json`:

- `slotCount` (default 3)
- `gcMaxAgeDays` (default 14)
- `maxTotalGiB` (default 60): cap on the sum of all slots for this repo (tree, `.build`, DerivedData folders)
- `routedCommands` (default `["xcodebuild", "swift build", "swift test"]`)

### Toolchain and Swift 6.4 features

`swift-tools-version: 6.4`, Swift 6 language mode, macOS 14+. Dependencies, all Apple / swiftlang:

- swift-system 1.9 (`FileDescriptor`, `FilePath`, `Errno`)
- swift-subprocess 1.0 (SF-0007) with `traits: []`, which drops its default `SubprocessFoundation` trait so no module in the build graph imports Foundation through it
- swift-argument-parser 1.7, in the executable target only

Adopted Swift 6.4 features, each where it removes code or a failure mode:

- **Subprocess 1.0** runs `git` and the routed build command, streaming child stdout/stderr as `AsyncSequence` for line-by-line path rewriting. Replaces `Foundation.Process`.
- **Async `defer`** (SE-0493): `defer { await lease.release() }` around a run, so the manifest and `last.json` are written on every exit path that runs Swift code. Not `SIGKILL`; see Lease rule (b).
- **`withTaskCancellationShield`** (SE-0504): the release and manifest write run shielded, so a cancelled task (Ctrl-C forwarded as cancellation) still leaves the slot consistent.
- **Non-copyable lease**: `SlotLease: ~Copyable` owns the `flock` file descriptor and closes it in `deinit`. The type system prevents copying or double-releasing a lease. Tests compare slot IDs, not leases.
- **`withTemporaryAllocation`** (SE-0524) for the mirror's byte comparison: inside a synchronous closure, read source and slot files in fixed chunks into two scratch buffers and compare them, with no `Array` allocation per file. Reads go through swift-system's `FileDescriptor.read(into:)`, which takes a raw buffer pointer; the unsafe surface is confined to that one function. `Span` (and SE-0525 `RawSpan` loading) is used for the chunk comparison where the stdlib API fits.
- **`@diagnose`** (SE-0522) only if a dependency warning must be silenced at a specific site.

Not adopted: `@Observable`, Java/C++ interop, Embedded, `UniqueArray`/`Ref` (no non-copyable collections needed).

### Package layout and compile time

Module boundaries follow what changes together, so an edit rebuilds the smallest set and the leaf modules build in parallel:

| Target | Depends on | Contents |
|---|---|---|
| `SlotCore` | none (stdlib only) | Path mapping, output line rewriting, routed-command matching, slot pick policy, config model. Pure functions over value types. |
| `SlotIO` | `SlotCore`, SystemPackage, Subprocess | `flock` lease, mirror, manifest, git calls, DerivedData `info.plist` lookup (via `plutil -extract WorkspacePath raw` in a subprocess, no Foundation). |
| `SlotHook` | `SlotCore` | Claude Code hook JSON input/output. |
| `Roost` | `SlotCore`, `SlotIO`, `SlotHook` | Library product re-exporting the public API. |
| `RoostCLI` (executable `roost`) | `Roost`, ArgumentParser | CLI: `run`, `status [--json]`, `gc [--dry-run]`, `hook pre-tool-use`. Thin. |

Compile-time rules for the code itself:

- No Foundation import in any target, provided a measurement justifies it. The first plan step builds two throwaway variants of `SlotHook` (Foundation `JSONDecoder` vs. a hand-written decoder) and records clean and one-file-incremental build times. If the hand-written variant saves less than 10% of clean build time, Foundation is used for JSON in `SlotHook` and `SlotIO` only, and `SlotCore` stays Foundation-free. If it is kept, the hand-written JSON is a strict RFC 8259 parser and an encoder that escapes all control characters, with tests for malformed input, every escape form including `\u` surrogate pairs, non-ASCII paths, numbers, and atomic (temp + `rename`) state-file writes. Hook input is untrusted external JSON either way.
- No macros and no swift-syntax dependency anywhere in the build graph (Swift Testing's macros ship prebuilt in the toolchain).
- Explicit types on stored properties, closure parameters, and collection literals; no long chained generic expressions; `internal`/`private` by default and `public` only on the `Roost` API, so most changes do not invalidate downstream modules' interfaces.
- `final class` only for actors' collaborators that need identity; values are structs and enums.
- CI builds with `-Xswiftc -warn-long-function-bodies=100 -Xswiftc -warn-long-expression-type-checking=100` and treats those warnings as failures. The flags stay out of `Package.swift` (`unsafeFlags` would block use as a dependency).
- `swift build --build-system swiftbuild` is the 6.4 default; CI records clean and incremental build times in the job summary so regressions are visible.
- Tests in Swift Testing against real temporary git repositories: mirror correctness (changed same-size edit, unchanged inode and mtime preserved, deleted-unstaged, untracked, ignored kept, symlink target change, exec-bit-only change), two concurrent `run`s get different slots, a third waits and honours `--timeout`, a `SIGKILL`ed `roost run` whose child is alive keeps the slot busy until the child exits, output rewriting (path boundaries, split reads), hook lexing (each supported form rewritten, each unsupported form left unchanged).

### Acceptance test (integration)

Run on a fixture repo with one Xcode app plus a local Swift package, and on a large app repository, with one slot, in this order: build tree T1; build T1 again unchanged; edit one Swift file; delete one source file; switch to a branch T2 that differs in a few files; switch back to T1. For each step, with both `xcodebuild` (Xcode 27.2) and `swift build`, record wall time, the number of `SwiftCompile` / `CompileC` / `Ld` tasks executed (from the build log), the built product compared with a clean build of the same tree, and slot disk usage. Pass: on the fixture, every product's Mach-O section contents (`__TEXT`, `__DATA`, ...) match its clean build, ignoring load commands such as `LC_UUID` and `LC_RPATH` and embedded source/build paths; on a large app, the differences are recorded and attributed; the unchanged rebuild executes no compile tasks (compiles caused by the repository's own always-run build plugins are recorded and accepted); single-file steps compile only the edited module and its dependents. Byte-identical products are not required: embedded paths and incremental link order make byte identity impossible across checkouts.

### Disk budget

An estimate, not a guarantee: per slot, one DerivedData folder per workspace/project built in it, plus `.build` dirs, plus the ~70 MiB checkout. Observed on the motivating repo: 3.6 GiB for an app build, 16 GiB with test bundles. With N = 3 and one workspace: about 50 GiB worst case, independent of agent count. Usage grows with the number of distinct workspaces built in a slot and with SourcePackages revisions; `maxTotalGiB` is enforced between builds (after each run and by `gc`) by evicting idle slots; a build in progress, or a single slot larger than the cap, can exceed it until the next check. Builds that bypass `roost run` are not counted and still write into the worktree.

## Optional tuning (documented, off by default)

- Shared SourcePackages: `-clonedSourcePackagesDirPath` saves 2.2 GiB per slot; risk of concurrent resolution in one directory.
- CAS: correct settings are the five listed under "Approaches" plus `COMPILATION_CACHE_ENABLE_CACHING=YES`, `COMPILATION_CACHE_CAS_PATH`, and `COMPILATION_CACHE_LIMIT_SIZE` to cap growth.

## Left to the builder

- Exact slot-pick tie-breaking.
- Output rewriting for paths split across reads (hold back only a possible partial match).
- Manifest file format.
