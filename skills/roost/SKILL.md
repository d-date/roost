---
description: Run builds in a leased slot to cap disk usage across agent worktrees. Read before calling xcodebuild, swift build, or swift test in a Claude Code worktree.
---

# Roost

Build slots cap disk usage by routing `xcodebuild`, `swift build`, and `swift test` calls from agent worktrees through a fixed set of reusable directories under `~/Library/Caches/roost/`.

## Running builds

The `PreToolUse` hook rewrites build commands automatically when your working directory is inside a Claude Code worktree (under `<repo>/.claude/worktrees/`). You do not need to call `roost run` yourself in those cases.

To route a build that the hook does not reach (a Makefile target, a shell script, or a direct call):

```
roost run -- swift build
roost run -- xcodebuild -workspace App.xcworkspace -scheme App -destination 'platform=iOS Simulator,name=iPhone 16'
```

Flags before `--` control `roost run` itself:

- `--slot-count N` — override the number of slots (default from config, usually 3)
- `--timeout S` — exit with status 75 if no slot is free after S seconds

## Skipping the build

`--skip-build` and `test-without-building` run whatever the slot last built. `roost run` allows them only when the slot last built your worktree successfully and no source changed since. Otherwise it exits 69 with a message; run the normal build (`swift test`, `xcodebuild test`) instead.

## When a build waits

If every slot is busy, `roost run` prints one line naming every holder and retries once per second. To see what each slot is doing:

```
roost status
```

Output (one line per slot):

```
slot-0 busy 3.6G /path/to/worktree 2026-12-10T14:30
slot-1 free 16.0G /path/to/another-worktree 2026-12-10T09:15
slot-2 free 0B - never
```

Fields: slot name, busy/free, disk used, last source tree, last used time.

## Diagnostics

Compiler errors and warnings in `swift build` or `xcodebuild` output name files in your worktree, not in the slot. Open them normally.

Artifacts written by the build — `.xcresult` bundles, dSYMs, and crash logs — name the slot copy. When Xcode or a crash reporter opens one of these, the source files it navigates to are inside the slot directory.

## Do not edit slot directories

Never edit, delete, or move files under `~/Library/Caches/roost/`. The slot manager mirrors your worktree into those directories before each build. Any change you make there is overwritten on the next build.

## Freeing disk space

```
roost gc
roost gc --dry-run   # preview without removing anything
```

`gc` removes slots beyond the configured count, slots unused for more than `gcMaxAgeDays`, and, when total usage exceeds `maxTotalGiB`, the least recently used slots until the cap is met. Busy slots are skipped.
