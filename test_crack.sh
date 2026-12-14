#!/usr/bin/env bash
#
# test_crack.sh -- tests for crack.sh.
#
# The book's workflows cost money per run, so the orchestration is tested
# against a fixture book: stub workflow/main.py files with the same CLI that
# succeed, fail, hang or write files on demand. That exercises discovery,
# filtering, logging, failure handling, parallelism and the summary without a
# single LLM call.
#
# The real checkout is then used for the two things a fixture cannot prove:
# that discovery finds the actual chapters, and that the real workflows accept
# the arguments this script passes them.
#
# Usage: test_crack.sh [path-to-real-book-checkout]
#
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
CRACK="$HERE/crack.sh"
REAL_BOOK=${1:-${CRACK_BOOK_DIR:-}}

PASS=0; FAIL=0
if [ -t 1 ]; then G=$'\033[32m'; R=$'\033[31m'; Y=$'\033[33m'; D=$'\033[2m'; O=$'\033[0m'
else G=""; R=""; Y=""; D=""; O=""; fi

check() { # check <name> <condition-result> [detail]
  if [ "$2" -eq 0 ]; then
    printf '%sPASS%s  %s\n' "$G" "$O" "$1"; PASS=$((PASS + 1))
  else
    printf '%sFAIL%s  %s\n' "$R" "$O" "$1"; [ -n "${3:-}" ] && printf '%s      %s%s\n' "$D" "$3" "$O"
    FAIL=$((FAIL + 1))
  fi
}
skip() { printf '%sSKIP%s  %s %s(%s)%s\n' "$Y" "$O" "$1" "$D" "${2:-}" "$O"; }

WORK=$(mktemp -d 2>/dev/null || mktemp -d -t crack)
trap 'rm -rf "$WORK"' EXIT

# ---------------------------------------------------------------------------
# Fixture book. Each stub honours the real CLI: <repo_path> --out <dir>.
# ---------------------------------------------------------------------------
make_chapter() { # make_chapter <id> <exit-code> <files-to-write> [sleep]
  local id=$1 code=$2 files=$3 nap=${4:-0}
  mkdir -p "$WORK/book/$id/workflow"
  cat > "$WORK/book/$id/workflow/main.py" <<PY
import argparse, os, sys, time
ap = argparse.ArgumentParser()
ap.add_argument("repo_path")
ap.add_argument("--out", default=None)
a = ap.parse_args()
# Prove the script passed a real repo path and a writable out dir.
assert os.path.isdir(a.repo_path), "repo_path is not a directory: %s" % a.repo_path
assert a.out, "--out was not passed"
os.makedirs(a.out, exist_ok=True)
time.sleep($nap)
for i in range($files):
    open(os.path.join(a.out, "part%d.md" % i), "w").write("$id\n")
print("stub $id saw repo=%s out=%s" % (a.repo_path, a.out))
sys.exit($code)
PY
}
mkdir -p "$WORK/book/utils" "$WORK/book/.git"
printf 'pyyaml>=6.0\n' > "$WORK/book/utils/requirements.txt"
make_chapter ch03-workflow       0 2
make_chapter ch05-product-intent 0 1
make_chapter ch09-architecture   0 3
make_chapter ch99-broken         1 0
# A directory that looks like a chapter but has no workflow: must be ignored.
mkdir -p "$WORK/book/ch02-chat"
printf 'not a workflow\n' > "$WORK/book/ch02-chat/README.md"

# A target repo that is a real git checkout, so the summary can record a commit.
mkdir -p "$WORK/target-repo/src"
printf 'print("hi")\n' > "$WORK/target-repo/src/app.py"
( cd "$WORK/target-repo" && git init --quiet . &&
  git -c user.email=t@e -c user.name=t add -A &&
  git -c user.email=t@e -c user.name=t commit --quiet -m init ) >/dev/null 2>&1

BASE=( "$CRACK" --book "$WORK/book" --skip-install )
export LLM_PROVIDER=stub   # satisfies the preflight; no key, nothing is called

printf '\n%s-- argument handling --%s\n' "$D" "$O"

"${BASE[@]}" --help >/dev/null 2>&1
check "--help exits 0" $?

out=$("$CRACK" 2>&1); rc=$?
check "no arguments exits 1" "$([ $rc -eq 1 ] && echo 0 || echo 1)" "exit was $rc"
check "no arguments prints usage" "$(printf '%s' "$out" | grep -q 'USAGE' && echo 0 || echo 1)"

out=$("${BASE[@]}" --jobs abc "$WORK/target-repo" 2>&1); rc=$?
check "non-numeric --jobs is rejected" "$([ $rc -eq 1 ] && echo 0 || echo 1)" "exit was $rc"
check "   and says which value was wrong" "$(printf '%s' "$out" | grep -q "abc" && echo 0 || echo 1)"

out=$("${BASE[@]}" --jobs 0 "$WORK/target-repo" 2>&1); rc=$?
check "--jobs 0 is rejected" "$([ $rc -eq 1 ] && echo 0 || echo 1)"

out=$("${BASE[@]}" "$WORK/target-repo" "$WORK/book" 2>&1); rc=$?
check "two repositories are rejected" "$([ $rc -eq 1 ] && echo 0 || echo 1)"
check "   and names both" "$(printf '%s' "$out" | grep -q 'more than one' && echo 0 || echo 1)"

out=$("${BASE[@]}" --nonsense "$WORK/target-repo" 2>&1); rc=$?
check "unknown option is rejected" "$([ $rc -eq 1 ] && echo 0 || echo 1)"

out=$("${BASE[@]}" /no/such/directory 2>&1); rc=$?
check "missing target directory is rejected" "$([ $rc -eq 1 ] && echo 0 || echo 1)"

printf '\n%s-- chapter discovery (no list is hardcoded) --%s\n' "$D" "$O"

listed=$("${BASE[@]}" --list "$WORK/target-repo" 2>/dev/null)
check "discovers exactly the chapters that have workflow/main.py" \
  "$([ "$(printf '%s\n' "$listed" | wc -l | tr -d ' ')" -eq 4 ] && echo 0 || echo 1)" \
  "got: $(printf '%s' "$listed" | tr '\n' ' ')"
check "ignores a chapter directory with no workflow" \
  "$(printf '%s' "$listed" | grep -q 'ch02-chat' && echo 1 || echo 0)"

# The real proof that nothing is hardcoded: invent a chapter, re-run, find it.
make_chapter ch42-invented 0 1
listed2=$("${BASE[@]}" --list "$WORK/target-repo" 2>/dev/null)
check "a chapter added to the book is picked up with no script change" \
  "$(printf '%s' "$listed2" | grep -q 'ch42-invented' && echo 0 || echo 1)" \
  "got: $(printf '%s' "$listed2" | tr '\n' ' ')"
rm -rf "$WORK/book/ch42-invented"

sel=$("${BASE[@]}" --list --chapters ch05 "$WORK/target-repo" 2>/dev/null)
check "a bare prefix selects the full chapter id" \
  "$([ "$sel" = "ch05-product-intent" ] && echo 0 || echo 1)" "got: $sel"

sel=$("${BASE[@]}" --list --chapters ch03-workflow,ch09 "$WORK/target-repo" 2>/dev/null)
check "a comma-separated list selects several" \
  "$([ "$(printf '%s\n' "$sel" | wc -l | tr -d ' ')" -eq 2 ] && echo 0 || echo 1)" "got: $(printf '%s' "$sel" | tr '\n' ' ')"

out=$("${BASE[@]}" --list --chapters ch77 "$WORK/target-repo" 2>&1); rc=$?
check "an unmatched --chapters is an error, not an empty run" "$([ $rc -eq 1 ] && echo 0 || echo 1)"
check "   and lists what is available" "$(printf '%s' "$out" | grep -q 'ch03-workflow' && echo 0 || echo 1)"

sel=$( cd "$HERE" && "${BASE[@]}" --list --chapters 'ch0*' "$WORK/target-repo" 2>/dev/null )
n=$(printf '%s\n' "$sel" | grep -c . || echo 0)
check "a wildcard selects every chapter it matches" \
  "$([ "$n" -eq 3 ] && echo 0 || echo 1)" "got $n: $(printf '%s' "$sel" | tr '\n' ' ')"

# An unquoted split also globs, so a chapter argument with * must not be
# replaced by a local filename. Run from a directory that holds a file the
# pattern would match, and check the chapter -- not the file -- comes back.
: > "$WORK/book/ch03-decoy"
sel=$( cd "$WORK/book" && "${BASE[@]}" --list --chapters 'ch03*' "$WORK/target-repo" 2>/dev/null )
check "   and is not replaced by a matching local filename" \
  "$([ "$sel" = "ch03-workflow" ] && echo 0 || echo 1)" "got: $(printf '%s' "$sel" | tr '\n' ' ')"
rm -f "$WORK/book/ch03-decoy"

# The sibling script accepts owner/name; this one used to reject it, and
# --list hid that by exiting before the target was ever resolved.
out=$("${BASE[@]}" --dry-run --out "$WORK/o-shorthand" owner/name 2>&1); rc=$?
check "'owner/name' is accepted and expanded to a GitHub URL" \
  "$([ $rc -eq 0 ] && printf '%s' "$out" | grep -q 'https://github.com/owner/name' && echo 0 || echo 1)" \
  "exit $rc: $(printf '%s' "$out" | head -2 | tr '\n' ' ')"
out=$("${BASE[@]}" --dry-run --out "$WORK/o-dirwins" "$WORK/target-repo" 2>&1)
check "   a real directory still wins over URL expansion" \
  "$(printf '%s' "$out" | grep -q 'would clone' && echo 1 || echo 0)" "$(printf '%s' "$out" | head -2 | tr '\n' ' ')"

printf '\n%s-- preflight --%s\n' "$D" "$O"

out=$(env -u LLM_PROVIDER -u ANTHROPIC_API_KEY -u OPENAI_API_KEY -u GEMINI_API_KEY \
      "${BASE[@]}" --chapters ch03 --out "$WORK/o-nokey" "$WORK/target-repo" 2>&1); rc=$?
check "refuses to start with no provider key" "$([ $rc -eq 1 ] && echo 0 || echo 1)" "exit was $rc"
check "   names all three accepted variables" \
  "$(printf '%s' "$out" | grep -q 'ANTHROPIC_API_KEY' && printf '%s' "$out" | grep -q 'GEMINI_API_KEY' && echo 0 || echo 1)"
check "   and writes nothing" "$([ ! -d "$WORK/o-nokey" ] && echo 0 || echo 1)"

out=$("${BASE[@]}" --dry-run --out "$WORK/o-dry" "$WORK/target-repo" 2>&1); rc=$?
check "--dry-run exits 0" "$([ $rc -eq 0 ] && echo 0 || echo 1)"
check "--dry-run shows the command it would run" \
  "$(printf '%s' "$out" | grep -q 'main.py' && echo 0 || echo 1)"
check "--dry-run creates no output directory" "$([ ! -d "$WORK/o-dry" ] && echo 0 || echo 1)"

printf '\n%s-- running --%s\n' "$D" "$O"

O1="$WORK/o-good"
out=$("${BASE[@]}" --chapters ch03-workflow,ch05,ch09 --out "$O1" "$WORK/target-repo" 2>&1); rc=$?
check "a clean run exits 0" "$([ $rc -eq 0 ] && echo 0 || echo 1)" "exit $rc: $(printf '%s' "$out" | tail -2)"
check "each chapter gets its own output directory" \
  "$([ -d "$O1/ch03-workflow" ] && [ -d "$O1/ch05-product-intent" ] && [ -d "$O1/ch09-architecture" ] && echo 0 || echo 1)"
check "the stub's files land in that directory" \
  "$([ "$(find "$O1/ch09-architecture" -name 'part*.md' | wc -l | tr -d ' ')" -eq 3 ] && echo 0 || echo 1)"
check "a log is kept per chapter" \
  "$([ -f "$O1/logs/ch03-workflow.log" ] && echo 0 || echo 1)"
check "the log holds the workflow's own stdout" \
  "$(grep -q 'stub ch03-workflow saw repo=' "$O1/logs/ch03-workflow.log" && echo 0 || echo 1)"
# The stub asserts os.path.isdir(repo_path) and exits non-zero if it fails, so
# reaching this line already proves the path was real. Match the tail of it
# rather than the whole string: Git Bash rewrites POSIX paths into Windows form
# on the way into python, and comparing the literal tested the shell, not us.
check "the repo path reached the workflow as a real directory" \
  "$(grep -qE 'repo=.*target.repo' "$O1/logs/ch03-workflow.log" && echo 0 || echo 1)" \
  "$(grep -o 'saw repo=.*' "$O1/logs/ch03-workflow.log" 2>/dev/null | head -1)"
check "SUMMARY.md is written" "$([ -f "$O1/SUMMARY.md" ] && echo 0 || echo 1)"
check "   and records the target commit" \
  "$(grep -qE '\| Commit \| `[0-9a-f]{40}`' "$O1/SUMMARY.md" && echo 0 || echo 1)"
check "   and counts the files each chapter produced" \
  "$(grep -qE '\| ch09-architecture \| ok \| [0-9]+ \| 3 \|' "$O1/SUMMARY.md" && echo 0 || echo 1)" \
  "$(grep 'ch09' "$O1/SUMMARY.md" 2>/dev/null)"
check "   and records which provider was used" \
  "$(grep -q 'LLM_PROVIDER=stub' "$O1/SUMMARY.md" && echo 0 || echo 1)"

O2="$WORK/o-fail"
out=$("${BASE[@]}" --out "$O2" "$WORK/target-repo" 2>&1); rc=$?
check "a failing chapter makes the run exit 2" "$([ $rc -eq 2 ] && echo 0 || echo 1)" "exit was $rc"
check "   the other chapters still ran" \
  "$([ -d "$O2/ch09-architecture" ] && echo 0 || echo 1)"
check "   the summary marks the failure with its exit code" \
  "$(grep -q 'ch99-broken | \*\*failed (exit 1)\*\*' "$O2/SUMMARY.md" && echo 0 || echo 1)" \
  "$(grep 'ch99' "$O2/SUMMARY.md" 2>/dev/null)"
check "   and the console points at the log" \
  "$(printf '%s' "$out" | grep -q 'ch99-broken.log' && echo 0 || echo 1)"

# The failing chapter has to sort FIRST or there is nothing left to stop:
# with ch99-broken last, a broken --fail-fast and a working one look identical.
make_chapter ch01-earlyfail 1 0
O3="$WORK/o-ff"
"${BASE[@]}" --fail-fast --out "$O3" "$WORK/target-repo" >/dev/null 2>&1; rc=$?
ran=$(grep -cE '^\| ch' "$O3/SUMMARY.md" 2>/dev/null || echo 0)
check "--fail-fast stops at the first failure" \
  "$([ "$rc" -eq 2 ] && [ "$ran" -eq 1 ] && echo 0 || echo 1)" "exit $rc, $ran chapter rows (expected 1)"
check "   and the later chapters did not run" \
  "$([ ! -d "$O3/ch09-architecture" ] && echo 0 || echo 1)"

O3b="$WORK/o-keepgoing"
"${BASE[@]}" --out "$O3b" "$WORK/target-repo" >/dev/null 2>&1; rc=$?
ran=$(grep -cE '^\| ch' "$O3b/SUMMARY.md" 2>/dev/null || echo 0)
check "without --fail-fast the same run completes every chapter" \
  "$([ "$rc" -eq 2 ] && [ "$ran" -eq 5 ] && echo 0 || echo 1)" "exit $rc, $ran chapter rows (expected 5)"
rm -rf "$WORK/book/ch01-earlyfail"

O4="$WORK/o-par"
start=$(date +%s)
"${BASE[@]}" --jobs 3 --chapters ch03,ch05,ch09 --out "$O4" "$WORK/target-repo" >/dev/null 2>&1; rc=$?
elapsed=$(( $(date +%s) - start ))
check "--jobs 3 runs and still exits 0" "$([ $rc -eq 0 ] && echo 0 || echo 1)"
check "   all three chapters still produced output" \
  "$([ -d "$O4/ch03-workflow" ] && [ -d "$O4/ch05-product-intent" ] && [ -d "$O4/ch09-architecture" ] && echo 0 || echo 1)"

if command -v timeout >/dev/null 2>&1; then
  make_chapter ch98-slow 0 1 30
  O5="$WORK/o-to"
  "${BASE[@]}" --chapters ch98 --timeout 2 --out "$O5" "$WORK/target-repo" >/dev/null 2>&1; rc=$?
  check "--timeout kills a hanging chapter and exits 2" "$([ $rc -eq 2 ] && echo 0 || echo 1)" "exit was $rc"
  check "   the summary says timeout, not a generic failure" \
    "$(grep -q 'timeout' "$O5/SUMMARY.md" && echo 0 || echo 1)"
  rm -rf "$WORK/book/ch98-slow"
else
  skip "--timeout kills a hanging chapter" "no 'timeout' binary"
fi

printf '\n%s-- derived defaults --%s\n' "$D" "$O"

( cd "$WORK" && "${BASE[@]}" --chapters ch03 "$WORK/target-repo" >/dev/null 2>&1 )
check "output defaults to ./crack-output/<repo-name>" \
  "$([ -d "$WORK/crack-output/target-repo/ch03-workflow" ] && echo 0 || echo 1)"

mkdir -p "$WORK/shallow" && ( cd "$WORK/shallow" && git init --quiet . ) >/dev/null 2>&1
out=$("${BASE[@]}" --list "$WORK/target-repo" 2>&1)
check "a normal checkout triggers no shallow warning" \
  "$(printf '%s' "$out" | grep -q 'shallow' && echo 1 || echo 0)"

printf '\n%s-- against the real book --%s\n' "$D" "$O"

if [ -n "$REAL_BOOK" ] && [ -d "$REAL_BOOK" ]; then
  real=$("$CRACK" --book "$REAL_BOOK" --skip-install --list "$WORK/target-repo" 2>/dev/null)
  n=$(printf '%s\n' "$real" | grep -c . || echo 0)
  check "discovery finds the real chapters" "$([ "$n" -ge 5 ] && echo 0 || echo 1)" "found $n: $(printf '%s' "$real" | tr '\n' ' ')"

  # The contract this whole script rests on: every discovered workflow takes a
  # positional repo path and an --out option. `main.py --help` cannot prove it
  # -- argparse never runs, because the module imports pocketflow at line 16 --
  # so read the declarations out of the source with the ast module. No
  # dependencies, no API key, and it checks the contract rather than a message.
  bad=$(python - "$REAL_BOOK" <<'PYCHECK'
import ast, pathlib, sys
book = pathlib.Path(sys.argv[1])
bad = []
for main in sorted(book.glob("*/workflow/main.py")):
    chapter, args = main.parent.parent.name, set()
    for node in ast.walk(ast.parse(main.read_text(encoding="utf-8", errors="replace"))):
        if (isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute)
                and node.func.attr == "add_argument" and node.args
                and isinstance(node.args[0], ast.Constant)):
            args.add(node.args[0].value)
    missing = [a for a in ("repo_path", "--out") if a not in args]
    if missing:
        bad.append("%s missing %s" % (chapter, "+".join(missing)))
print("; ".join(bad))
PYCHECK
)
  check "every real workflow accepts <repo_path> and --out" \
    "$([ -z "$bad" ] && echo 0 || echo 1)" "mismatched:$bad"
else
  skip "discovery finds the real chapters" "no book checkout given"
  skip "every real workflow accepts <repo_path> and --out" "no book checkout given"
fi

printf '\n%s--------------------------------%s\n' "$D" "$O"
printf '%s%d passed%s, %s%d failed%s\n' "$G" "$PASS" "$O" \
  "$([ "$FAIL" -gt 0 ] && printf '%s' "$R" || printf '%s' "$G")" "$FAIL" "$O"
[ "$FAIL" -eq 0 ]
