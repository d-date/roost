# Roost

Cap Xcode and SwiftPM build-artifact disk usage when many Claude Code agent worktrees build the same repository.

## Problem

Each git worktree gets its own DerivedData folder (Xcode hashes the workspace path) and its own `.build` directory. On a repository with many concurrent agent worktrees, this grows unboundedly:

- Measured on a large iOS app repository (about 280 Swift package modules) with Xcode 27.2: 88 worktrees, ~100 GiB; free space fell to 8 GiB.
- Tracked files per checkout: ~70 MiB (cheap). Per-worktree artifacts: `.build` 1–5 GiB; DerivedData 16–17 GiB with test bundles, 3.6 GiB for a plain app build.
- More than 6 agents run at once.

Roost keeps a few warm build slots that agent worktrees return to: a fixed number of directories under `~/Library/Caches/roost/`, each holding a git worktree at a stable path. Before each build, the tool mirrors the agent's source tree into a free slot and runs the build there. Because the slot path never changes, Xcode and SwiftPM reuse their caches across builds. With 3 slots and one workspace, worst-case disk usage is about 50 GiB regardless of agent count.

## Install

Build the `roost` binary and place it on your `PATH`:

```sh
swift build -c release
cp .build/release/roost /usr/local/bin/roost
```

## Claude Code plugin

Install as a plugin so the hook fires automatically in every session:

```
/plugin marketplace add d-date/roost
/plugin install roost@roost
```

The plugin registers a `PreToolUse` hook on `Bash`. When your working directory is inside a Claude Code worktree (`<repo>/.claude/worktrees/`), the hook rewrites `xcodebuild`, `swift build`, and `swift test` commands to `/absolute/path/to/roost run -- <command>` before they run. The rewrite names the `roost` binary that ran the hook by its resolved absolute path, so a leading `PATH=...` assignment in the command cannot hide it.

The hook works via `hookSpecificOutput.updatedInput` only. It never sets `permissionDecision` and never blocks a command. If `roost` is not on `PATH` or the hook fails for any reason, the original command runs unchanged (fails open).

### Manual hook configuration

If you prefer not to use the plugin, add this snippet to your project's `.claude/settings.json`:

```json
{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "Bash",
        "hooks": [
          {
            "type": "command",
            "command": "roost hook pre-tool-use || true"
          }
        ]
      }
    ]
  }
}
```

## Configuration

Global config file: `~/.config/roost/config.json`  
Per-repo override: `<repo>/.roost.json`

| Key | Default | Description |
|-----|---------|-------------|
| `slotCount` | `3` | Number of build slots for this repository (1 to 64) |
| `gcMaxAgeDays` | `14` | Remove slots unused longer than this many days |
| `maxTotalGiB` | `60` | Total disk cap (tree + `.build` + DerivedData) across all slots for this repo |
| `routedCommands` | `["xcodebuild", "swift build", "swift test"]` | Commands the hook routes through `roost run` |

## Limits

- **Xcode GUI**: Xcode opens a worktree directly and builds in place. The hook and `roost run` have no effect on GUI builds.
- **Artifact paths**: `.xcresult` bundles, dSYMs, and crash logs record slot paths, not worktree paths. When Xcode or a crash reporter navigates to source from one of these artifacts, it shows the slot copy.
- **Absolute-path project references**: a project that references its own checkout by absolute path builds against the worktree for those references and is not supported.
- **Custom DerivedData location**: only folders under `~/Library/Developer/Xcode/DerivedData` (not a symlink) count toward `maxTotalGiB` and are removed with a slot. A custom or symlinked DerivedData location is neither counted nor collected.
- **Escaped build processes**: a process that leaves the build's process group (`setsid`) keeps its slot busy only while its current directory is inside the slot. One that also changed its directory elsewhere is not detected, and the slot can be reused while it still runs.
- **Build-skipping modes**: `swift test --skip-build`, `swift run --skip-build`, and `xcodebuild test-without-building` run only when the slot last built this worktree successfully (exit 0) and nothing changed since. Otherwise `roost run` exits 69 without running; build normally first.
- **Builds that bypass the hook**: `make` targets or shell scripts that call `xcodebuild` internally build in the worktree as before. Use `roost run -- make test` to route them manually.

## Commands

```
roost run [--slot-count N] [--timeout S] -- <command> [args...]
roost status [--json]
roost gc [--dry-run]
roost hook pre-tool-use
```

`roost run` outside a source tree (not under `<repo>/.claude/worktrees/`) runs the command in place unchanged.

`roost status` shows each slot: name, busy/free, disk used, last source tree, last used time.

`roost gc` removes slots beyond the count, slots aged out, and slots that push total usage over `maxTotalGiB`.

## Prior art

- [worktrunk](https://github.com/max-sixty/worktrunk) (Rust): copy-on-write copy of ignored files, pruning of integrated worktrees.
- [xcslot](https://github.com/ertembiyik/xcslot) (TypeScript/Bun): build slots with timestamp-preserving mirror and path rewrite; the direct inspiration for this tool.
- [xq](https://github.com/freddi-kit/xq) (Swift): build queue, simulator leases, JSON state under a file lock.
- [plonge](https://github.com/mattt/plonge) (Go): safe cache cleanup using git HEAD log and Claude transcripts.

Roost is xcslot's approach reimplemented in Swift on Apple packages, without a Bun dependency.

## Optional tuning

### Shared SourcePackages

Pass `-clonedSourcePackagesDirPath /tmp/SourcePackages` to `xcodebuild` to share the resolved package checkout across slots. This saves about 2.2 GiB per slot. Risk: concurrent resolutions can conflict in the shared directory.

### Compilation cache (CAS)

Xcode's CAS can reduce compile work across slots when prefix mappings are configured correctly. Enabling it without correct mappings results in mostly cache misses. The required settings:

```
COMPILATION_CACHE_ENABLE_CACHING=YES
COMPILATION_CACHE_CAS_PATH=/path/to/cas
COMPILATION_CACHE_LIMIT_SIZE=10g
SWIFT_ENABLE_PREFIX_MAPPING=YES
SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES
CLANG_ENABLE_PREFIX_MAPPING=YES
CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES
SWIFT_OTHER_PREFIX_MAPPINGS="<worktree>=/^repo <pkgs>=/^pkgs"
```

Measured result with correct mappings: 1460 hits, 1595 misses on the second cold build (568 s); linking is never cached. CAS grew ~5 GiB per build. Build slots without CAS are more predictable at this scale.

## License

MIT
