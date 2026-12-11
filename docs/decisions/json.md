# JSON implementation: hand-written vs Foundation

## Decision

**Use the hand-written recursive-descent parser.**

The hand-written parser saves 52 % of clean build time, well above the 10 % threshold.

## Method

Both variants were built in a scratch copy under `/tmp/sbs-json-measure/`.
Command: `swift package clean && time swift build --target SlotHook` (clean),
then `touch Sources/SlotJSON/JSON.swift && time swift build --target SlotHook` (incremental).
3 runs each; times below are the wall-clock seconds reported by `swift build` (the `Build complete! (N sec)` line).

## Results

| Variant     | Clean 1 | Clean 2 | Clean 3 | **Median** | Incr 1 | Incr 2 | Incr 3 | **Median** |
|-------------|---------|---------|---------|------------|--------|--------|--------|------------|
| hand-written | 5.15 s  | 5.34 s  | 5.03 s  | **5.15 s** | 0.76 s | 0.77 s | 0.76 s | **0.76 s** |
| Foundation  | 13.28 s | 10.73 s | 10.04 s | **10.73 s**| 1.00 s | 0.92 s | 0.89 s | **0.92 s** |

## Analysis

Foundation saves ~0.16 s on incremental builds (0.92 s vs 0.76 s, 17 %) but costs
+5.58 s on clean builds (108 % slower). The rule is: keep hand-written only if it
saves ≥ 10 % of Foundation's clean build time.

  5.15 s ≤ 10.73 s × 0.90 = 9.66 s  → **condition satisfied, keep hand-written**

The Foundation overhead comes from Swift loading the Objective-C bridge modules on
every clean build, even though Foundation itself is precompiled as a system framework.

## Implications

- `SlotJSON` imports only the Swift stdlib — no Foundation dependency anywhere in
  `SlotCore`, `SlotHook`, or `SlotJSON`.
- The serializer is hand-written in both variants; Foundation's serializer was never
  a candidate because it escapes `/` and does not sort object keys.
