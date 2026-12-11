#!/bin/bash
# Acceptance run for `roost` (spec: "Acceptance test").
#
#   run.sh <repo | fixture> "<xcodebuild args>" "<swift build args>"
#
# The build arguments are word-split by the shell, without "build" or "-derivedDataPath". With one slot and a
# fresh cache root, the steps build, rebuild, edit, delete, switch, back each run both builds through
# `roost run --` from an agent worktree, then compare every product with a clean build of the same tree in a
# scratch checkout. A product matches when every Mach-O section has the same contents; load commands
# (LC_UUID, LC_RPATH) are not compared, and raw and stripped shas are recorded for information only.
#
# Environment (fixture mode sets all but ROOST and OUT):
#   T1           commit to start from (default HEAD)
#   T2_FILES     files changed by T2, a detached commit on T1 that appends one function to each
#   EDIT_FILE    Swift file the edit step appends a function to
#   DELETE_FILE  source file the delete step removes
#   XC_DIR, SB_DIR          directories (relative to the repo) to run xcodebuild and swift build in
#   XC_PRODUCT   executable path under Build/Products; its .debug.dylib is compared too when present
#   SB_PRODUCT   product path relative to SB_DIR
#   ALLOWED_EDIT_xc, ALLOWED_DELETE_xc, ALLOWED_EDIT_sb, ALLOWED_DELETE_sb  targets (xcodebuild) or modules
#                (swift build) allowed to compile in those steps: the edited module and its dependents; unset
#                skips the check
#   ROOST         roost binary (default: .build/release/roost of this package)
#   OUT          results directory (default: a new directory under ~/Library/Caches)
#   STOP_ON_FAIL 1 (default) exits at the first failed criterion; 0 records every failure and exits 1 at the end
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
ROOST=${ROOST:-$here/../../.build/release/roost}
# Not under /tmp: Xcode records /private/tmp workspaces as /tmp in DerivedData's info.plist.
OUT=${OUT:-$(mktemp -d "$HOME/Library/Caches/slot-acceptance.XXXXXX")}
mkdir -p "$OUT/stripped"
git_id=(-c user.name=acceptance -c user.email=acceptance@invalid)

repo=$1
if [ "$repo" = fixture ]; then
  repo=$OUT/fixture
  cp -R "$here/Fixture" "$repo"
  printf '.build/\n.claude/\n' > "$repo/.gitignore"
  git -C "$repo" init -q
  git -C "$repo" add -A
  git "${git_id[@]}" -C "$repo" commit -qm T1
  : "${T2_FILES:=Lib/Sources/Core/Core.swift Lib/Sources/Feature/Feature.swift}"
  : "${EDIT_FILE:=Lib/Sources/Feature/Feature.swift}" "${DELETE_FILE:=Lib/Sources/Core/Extra.swift}"
  : "${XC_DIR:=.}" "${XC_PRODUCT:=Debug/FixtureApp.app/Contents/MacOS/FixtureApp}"
  : "${SB_DIR:=Lib}" "${SB_PRODUCT:=.build/debug/libLibDynamic.dylib}"
  : "${ALLOWED_EDIT_xc:=Feature FixtureApp}" "${ALLOWED_DELETE_xc:=Core Feature FixtureApp}"
  : "${ALLOWED_EDIT_sb:=Feature}" "${ALLOWED_DELETE_sb:=Core Feature}"
fi
repo=$(cd "$repo" && pwd -P)
read -r -a xc <<< "$2"
read -r -a sb <<< "$3"
T1=$(git -C "$repo" rev-parse "${T1:-HEAD}")

# T2: T1 plus one function per file, as a detached commit (no branch, no checkout of the user's tree).
index=$OUT/t2.index
GIT_INDEX_FILE=$index git -C "$repo" read-tree "$T1"
n=0
for f in $T2_FILES; do
  n=$((n + 1))
  blob=$({ git -C "$repo" show "$T1:$f"; printf '\nfunc acceptanceT2Change%d() -> Int { %d }\n' $n $n; } |
    git -C "$repo" hash-object -w --stdin)
  GIT_INDEX_FILE=$index git -C "$repo" update-index --cacheinfo "100644,$blob,$f"
done
T2=$(GIT_AUTHOR_NAME=acceptance GIT_AUTHOR_EMAIL=acceptance@invalid GIT_COMMITTER_NAME=acceptance \
  GIT_COMMITTER_EMAIL=acceptance@invalid git -C "$repo" commit-tree "$(GIT_INDEX_FILE=$index git -C "$repo" write-tree)" \
  -p "$T1" -m "acceptance T2")

# Fresh cache root: `roost` keeps it under $HOME/Library/Caches, so `roost` gets a new HOME whose Developer folder
# (DerivedData) is the real one; the builds themselves get the real HOME back through `env`.
real_home=$HOME
fake_home=$OUT/home
# `roost` opens DerivedData with O_NOFOLLOW, so the symlink sits above it.
mkdir -p "$fake_home/Library/Caches"
ln -s "$real_home/Library/Developer" "$fake_home/Library/Developer"
[ -e "$real_home/.gitconfig" ] && ln -s "$real_home/.gitconfig" "$fake_home/.gitconfig"
[ -e "$real_home/.config/git" ] && mkdir -p "$fake_home/.config" && ln -s "$real_home/.config/git" "$fake_home/.config/git"
cache_root=$fake_home/Library/Caches/roost
roost() { HOME=$fake_home "$ROOST" "$@"; }

name=acceptance-$(date +%Y%m%d%H%M%S)
agent=$repo/.claude/worktrees/$name-agent
# Short so that padding can reach the slot tree length: in fixture mode `$name-scratch` is 7 bytes longer than it.
scratch=$repo/.claude/worktrees/${name#acceptance-}-scratch
# The slot tree is <resolved cache root>/<repo basename>-<6 hex>/slot-0/tree (RepoKey). Paths linked into products
# (LC_RPATH) shift section offsets when their lengths differ, so the scratch name is padded to the same length.
caches=$(cd "$fake_home/Library/Caches" && pwd -P)
repo_base=${repo##*/}
# "/roost/" is 7 bytes, "-<6 hex>" 7, "/slot-0/tree" 12.
slot_tree_len=$((${#caches} + 7 + ${#repo_base} + 7 + 12))
pad=$((slot_tree_len - ${#scratch}))
if [ "$pad" -lt 0 ]; then
  echo "scratch path $scratch is longer than the slot tree path ($slot_tree_len bytes); use a shorter repo path or a longer OUT" >&2
  exit 1
fi
scratch=$scratch$(printf '%*s' "$pad" '' | tr ' ' x)
git -C "$repo" worktree add -q --detach "$agent" "$T1"
git -C "$repo" worktree add -q --detach "$scratch" "$T1"
trap 'git -C "$repo" worktree remove --force "$agent"; git -C "$repo" worktree remove --force "$scratch"' EXIT
scratch_dd=

# The default DerivedData folder of the workspace under any of the given directories. Both builds use the
# default location, so the DerivedData paths linked into products (LC_RPATH) have the same length.
derived_data() {
  local plist ws dir
  for plist in "$real_home"/Library/Developer/Xcode/DerivedData/*/info.plist; do
    ws=$(plutil -extract WorkspacePath raw -o - "$plist" 2> /dev/null || true)
    for dir in "$@"; do
      case $ws in "$dir"/*) echo "${plist%/info.plist}" && return 0 ;; esac
    done
  done
}

# Brings `dir` to the tree of `state` from T1: T1, edit, delete (edit plus delete), T2.
put() {
  local dir=$1 state=$2
  case $state in
    T1) git -C "$dir" checkout -qf --detach "$T1" ;;
    T2) git -C "$dir" checkout -qf --detach "$T2" ;;
    edit) printf '\nfunc acceptanceEdit() -> Int { 1 }\n' >> "$dir/$EDIT_FILE" ;;
    delete) rm "$dir/$DELETE_FILE" ;;
  esac
}

# raw sha, then the sha of a copy (kept at $2) with its signature removed and `strip -S -x` applied.
# Callers run it in $(...), where bash drops errexit, so every step returns its failure explicitly.
sums() {
  local copy=$2 raw stripped
  cp "$1" "$copy" || return 1
  chmod u+w "$copy" || return 1
  codesign --remove-signature "$copy" 2> /dev/null || true
  strip -S -x "$copy" || return 1
  sections "$copy" > "$copy.sections" || return 1
  [ -s "$copy.sections" ] || return 1
  raw=$(shasum -a 256 "$1" | cut -d' ' -f1) || return 1
  stripped=$(shasum -a 256 "$copy" | cut -d' ' -f1) || return 1
  echo "$raw $stripped"
}

# "<segment>,<section> <sha of its contents>" for every section of a Mach-O file. `otool -X` still prefixes
# data sections with addresses, which are dropped so a section compares by its bytes alone.
sections() {
  local seg sect sha
  otool -l "$1" | awk '$1 == "sectname" { s = $2 } $1 == "segname" && s != "" { print $2, s; s = "" }' |
    while read -r seg sect; do
      sha=$(otool -X -s "$seg" "$sect" "$1" | sed $'s/^[0-9a-f]*\t//' | shasum -a 256 | cut -d' ' -f1) || exit 1
      echo "$seg,$sect $sha"
    done || return 1
}

products() { # build products dir (xc) or package dir (sb)
  if [ "$1" = xc ]; then
    echo "$2/$XC_PRODUCT"
    [ -e "$2/$XC_PRODUCT.debug.dylib" ] && echo "$2/$XC_PRODUCT.debug.dylib"
  else
    echo "$2/$SB_PRODUCT"
  fi
  return 0
}

# "<SwiftCompile> <CompileC> <Ld> <compiled targets,>" from a log.
counts() {
  if [ "$1" = xc ]; then
    local targets
    targets=$(grep -E '^(SwiftCompile|CompileC) ' "$2" | sed -nE "s/.*\(in target '([^']+)'.*/\1/p" | sort -u | paste -sd, - || true)
    echo "$(grep -cE '^SwiftCompile ' "$2") $(grep -cE '^CompileC ' "$2") $(grep -cE '^Ld ' "$2") ${targets:--}"
  else
    local targets
    targets=$(sed -nE 's/^Compile ([^ ]+) \(.*/\1/p' "$2" | sort -u | paste -sd, - || true)
    echo "$(grep -cE '^Compiling .*\.swift$' "$2") $(grep -cE '^Compiling .*\.(c|cc|cpp|m|mm|s)$' "$2")" \
      "$(grep -cE '^Link ' "$2") ${targets:--}"
  fi
}

# The scratch's clean build of `state`, once per state: "<product> <raw> <stripped>" lines in scratch-<tool>-<state>.
scratch_build() {
  local tool=$1 state=$2 file=$OUT/scratch-$1-$2
  [ -e "$file" ] && return 0
  if [ "$state" = T2 ]; then put "$scratch" T2; else put "$scratch" T1; fi
  [ "$state" = edit ] || [ "$state" = delete ] && put "$scratch" edit
  [ "$state" = delete ] && put "$scratch" delete
  local log=$OUT/scratch-$tool-$state.log
  if [ "$tool" = xc ]; then
    (cd "$scratch/$XC_DIR" && "${xc[@]}" clean build > "$log" 2>&1)
    scratch_dd=$(derived_data "$scratch")
    echo "$scratch_dd" > "$OUT/scratch-DerivedData.txt"
    products xc "$scratch_dd/Build/Products" > "$file.paths"
  else
    (cd "$scratch/$SB_DIR" && swift package clean && "${sb[@]}" > "$log" 2>&1)
    products sb "$scratch/$SB_DIR" > "$file.paths"
  fi
  local p sum
  while read -r p; do
    sum=$(sums "$p" "$OUT/stripped/clean-$tool-$state-${p##*/}") || { echo "cannot read clean product $p" >&2; exit 1; }
    echo "${p##*/} $sum"
  done < "$file.paths" > "$file"
  echo "scratch $tool $state: $(counts "$tool" "$log")" >> "$OUT/scratch-counts.txt"
}

slot_dd=
results=$OUT/results.tsv
printf 'step\ttool\tseconds\tSwiftCompile\tCompileC\tLd\tcompiled\tslotBytes\tproduct\trawSlot\trawClean\tstrippedSlot\tstrippedClean\tsectionsMatch\n' > "$results"
failures=0
fail() {
  echo "FAIL: $*" | tee -a "$OUT/failures.txt"
  failures=$((failures + 1))
  [ "${STOP_ON_FAIL:-1}" = 1 ] && exit 1
  return 0
}

for step in build:T1 rebuild:T1 edit:edit delete:delete switch:T2 back:T1; do
  label=${step%%:*} state=${step#*:}
  case $label in build | rebuild) ;; *) put "$agent" "$state" ;; esac
  for tool in xc sb; do
    log=$OUT/$label-$tool.log
    start=$(date +%s)
    if [ "$tool" = xc ]; then
      (cd "$agent/$XC_DIR" && roost run --slot-count 1 -- env HOME="$real_home" "${xc[@]}" build > "$log" 2>&1)
    else
      (cd "$agent/$SB_DIR" && roost run --slot-count 1 -- env HOME="$real_home" "${sb[@]}" > "$log" 2>&1)
    fi
    seconds=$(($(date +%s) - start))
    bytes=$(cd "$agent" && roost status --json | jq '[.[].bytes] | add')
    tree=$(cd "$cache_root"/*/slot-0/tree && pwd -P)
    [ ${#tree} -eq ${#scratch} ] || { echo "slot tree $tree and scratch $scratch differ in length" >&2; exit 1; }
    if [ "$tool" = xc ] && [ -z "$slot_dd" ]; then
      slot_dd=$(derived_data "$tree" "$(echo "$cache_root"/*/slot-0/tree)")
      echo "$slot_dd" > "$OUT/slot-DerivedData.txt"
    fi
    if [ "$tool" = xc ]; then products xc "$slot_dd/Build/Products"; else products sb "$tree/$SB_DIR"; fi > "$OUT/$label-$tool.paths"
    scratch_build "$tool" "$state"
    read -r swift c ld compiled <<< "$(counts "$tool" "$log")"
    while read -r p; do
      sum=$(sums "$p" "$OUT/stripped/$label-$tool-${p##*/}") || { echo "cannot read slot product $p" >&2; exit 1; }
      read -r raw stripped <<< "$sum"
      read -r _ craw cstripped <<< "$(grep "^${p##*/} " "$OUT/scratch-$tool-$state")"
      a=$OUT/stripped/$label-$tool-${p##*/} b=$OUT/stripped/clean-$tool-$state-${p##*/}
      match=$(cmp -s "$a.sections" "$b.sections" && echo yes || echo no)
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$label" "$tool" "$seconds" "$swift" "$c" "$ld" \
        "$compiled" "$bytes" "${p##*/}" "$raw" "$craw" "$stripped" "$cstripped" "$match" >> "$results"
      [ "$stripped" = "$cstripped" ] || {
        echo "differing sections:"
        diff "$a.sections" "$b.sections" || true
        echo "load commands:"
        diff <(otool -l "$a") <(otool -l "$b") || true
      } > "$a.diff"
      [ "$match" = yes ] || fail "$label $tool: sections of ${p##*/} differ from the clean build"
    done < "$OUT/$label-$tool.paths"
    [ "$label" = rebuild ] && [ $((swift + c)) -ne 0 ] && fail "rebuild $tool: $swift SwiftCompile, $c CompileC"
    allowed=
    [ "$label" = edit ] && eval "allowed=\${ALLOWED_EDIT_$tool:-}"
    [ "$label" = delete ] && eval "allowed=\${ALLOWED_DELETE_$tool:-}"
    if [ -n "$allowed" ]; then
      [ "$compiled" != - ] || fail "$label $tool: nothing compiled"
      for t in ${compiled//,/ }; do
        [[ " $allowed " == *" $t "* ]] || fail "$label $tool: compiled $t, which is neither the edited module nor a dependent"
      done
    fi
  done
done

column -t -s $'\t' "$results"
echo "results: $OUT (cache root $cache_root, slot DerivedData $slot_dd, scratch DerivedData $scratch_dd)"
[ "$failures" -eq 0 ] && echo PASS || { echo "FAIL ($failures)"; exit 1; }
