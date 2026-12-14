#!/usr/bin/env bash
#
# crack.sh -- run the Crack-Any-Codebase-with-AI workflows over a repository.
#
# Every workflow in that book exposes the same CLI:
#
#     python main.py <repo_path> --out <dir>
#
# so the chapters do not need to be listed anywhere: this script discovers them
# by looking for that file. Nothing about the target repo, the chapter set, the
# LLM provider or the model appears literally in this script. Each setting is
# resolved in the same order, and the resolved value is printed at startup:
#
#     command-line flag  >  environment variable  >  derived default
#
# Usage:  crack.sh [options] <repo-url-or-path>
# Help:   crack.sh --help
#
set -euo pipefail

readonly PROGRAM=${0##*/}

# ---------------------------------------------------------------------------
# Defaults. Every one of these is an environment variable with a fallback that
# is derived, not invented. CRACK_BOOK_REPO is the single unavoidable literal:
# it is the identity of the upstream project, and it is still overridable.
# ---------------------------------------------------------------------------
: "${CRACK_BOOK_REPO:=https://github.com/zachary62/Crack-Any-Codebase-with-AI}"
: "${CRACK_BOOK_DIR:=}"       # checkout of the book repo; cloned if unset/missing
: "${CRACK_OUT_DIR:=}"        # output root; defaults to ./crack-output/<repo-name>
: "${CRACK_CHAPTERS:=}"       # comma-separated ids, or empty for every discovered one
: "${CRACK_JOBS:=1}"          # chapters to run at once
: "${CRACK_TIMEOUT:=0}"       # per-chapter seconds; 0 disables
: "${CRACK_CLONE_DEPTH:=0}"   # 0 = full history (chapter 6 needs it)
: "${CRACK_PYTHON:=}"         # python binary; discovered if unset
: "${CRACK_VENV:=}"           # virtualenv dir; defaults to <book dir>/.venv
: "${CRACK_KEEP_GOING:=1}"    # 1 = run every chapter even after one fails

DRY_RUN=0
LIST_ONLY=0
NO_CACHE=0
SKIP_INSTALL=0
TARGET=""
VERBOSE=0

# ---------------------------------------------------------------------------
# Output helpers. Colour only when stdout is a terminal, so logs stay readable
# when this runs under cron or CI.
# ---------------------------------------------------------------------------
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_DIM=$'\033[2m'; C_RED=$'\033[31m'; C_GRN=$'\033[32m'
  C_YEL=$'\033[33m'; C_BLD=$'\033[1m'; C_OFF=$'\033[0m'
else
  C_DIM=""; C_RED=""; C_GRN=""; C_YEL=""; C_BLD=""; C_OFF=""
fi

log()  { printf '%s\n' "$*" >&2; }
info() { printf '%s==>%s %s\n' "$C_BLD" "$C_OFF" "$*" >&2; }
warn() { printf '%swarning:%s %s\n' "$C_YEL" "$C_OFF" "$*" >&2; }
die()  { printf '%s%s: error:%s %s\n' "$C_RED" "$PROGRAM" "$C_OFF" "$*" >&2; exit 1; }
dbg()  { [ "$VERBOSE" -eq 1 ] && printf '%s  %s%s\n' "$C_DIM" "$*" "$C_OFF" >&2 || true; }

usage() {
  cat <<EOF
${C_BLD}$PROGRAM${C_OFF} -- run every Crack-Any-Codebase workflow over one repository.

${C_BLD}USAGE${C_OFF}
    $PROGRAM [options] <repo-url-or-path>

${C_BLD}ARGUMENTS${C_OFF}
    <repo-url-or-path>   A git URL, 'owner/name', or a directory already on
                         disk. A directory is used in place and never
                         written to.

${C_BLD}OPTIONS${C_OFF}
    -b, --book DIR       Checkout of $CRACK_BOOK_REPO.
                         Cloned into a cache directory when not given.
    -o, --out DIR        Output root.          [./crack-output/<repo-name>]
    -c, --chapters LIST  Comma-separated chapter ids. A bare prefix ('ch05')
                         or a wildcard ('ch0*') both work.
                         Default: every chapter discovered.
    -j, --jobs N         Chapters to run at once.                  [$CRACK_JOBS]
    -t, --timeout SEC    Kill a chapter after SEC seconds. 0 = none. [$CRACK_TIMEOUT]
    -d, --depth N        Clone depth. 0 = full history.       [$CRACK_CLONE_DEPTH]
                         Chapter 6 reads git history; a shallow clone
                         makes its output meaningless.
    -l, --list           List the chapters that would run, then exit.
    -n, --dry-run        Print the commands without running them.
        --no-cache       Set LLM_CACHE=0, forcing fresh LLM calls.
        --skip-install   Do not touch the virtualenv or install anything.
        --fail-fast      Stop at the first chapter that fails.
    -v, --verbose        Show resolution decisions.
    -h, --help           This text.

${C_BLD}ENVIRONMENT${C_OFF}
    Every option above has an environment variable: CRACK_BOOK_DIR,
    CRACK_OUT_DIR, CRACK_CHAPTERS, CRACK_JOBS, CRACK_TIMEOUT,
    CRACK_CLONE_DEPTH, CRACK_PYTHON, CRACK_VENV, CRACK_KEEP_GOING,
    CRACK_BOOK_REPO. A flag beats the variable.

    Exactly one provider key must be set. This script never names a model
    and never picks a provider; it only checks that the book's own
    resolution order will find something:
        ANTHROPIC_API_KEY | OPENAI_API_KEY | GEMINI_API_KEY
    Override with LLM_PROVIDER, and the model with ANTHROPIC_MODEL /
    OPENAI_MODEL / GEMINI_MODEL -- all read by the book, not by this script.

${C_BLD}EXIT STATUS${C_OFF}
    0  every chapter that ran succeeded
    1  usage or environment problem, nothing ran
    2  at least one chapter failed
EOF
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
while [ $# -gt 0 ]; do
  case "$1" in
    -b|--book)      [ $# -ge 2 ] || die "$1 needs a directory"; CRACK_BOOK_DIR=$2; shift 2 ;;
    -o|--out)       [ $# -ge 2 ] || die "$1 needs a directory"; CRACK_OUT_DIR=$2; shift 2 ;;
    -c|--chapters)  [ $# -ge 2 ] || die "$1 needs a list";      CRACK_CHAPTERS=$2; shift 2 ;;
    -j|--jobs)      [ $# -ge 2 ] || die "$1 needs a number";    CRACK_JOBS=$2; shift 2 ;;
    -t|--timeout)   [ $# -ge 2 ] || die "$1 needs seconds";     CRACK_TIMEOUT=$2; shift 2 ;;
    -d|--depth)     [ $# -ge 2 ] || die "$1 needs a number";    CRACK_CLONE_DEPTH=$2; shift 2 ;;
    -l|--list)      LIST_ONLY=1; shift ;;
    -n|--dry-run)   DRY_RUN=1; shift ;;
    --no-cache)     NO_CACHE=1; shift ;;
    --skip-install) SKIP_INSTALL=1; shift ;;
    --fail-fast)    CRACK_KEEP_GOING=0; shift ;;
    -v|--verbose)   VERBOSE=1; shift ;;
    -h|--help)      usage; exit 0 ;;
    --)             shift; break ;;
    -*)             die "unknown option: $1 (try --help)" ;;
    *)              [ -z "$TARGET" ] || die "more than one repository given: '$TARGET' and '$1'"
                    TARGET=$1; shift ;;
  esac
done
[ $# -gt 0 ] && [ -z "$TARGET" ] && { TARGET=$1; shift; }

case "$CRACK_JOBS"        in ''|*[!0-9]*) die "--jobs must be a whole number, got '$CRACK_JOBS'" ;; esac
case "$CRACK_TIMEOUT"     in ''|*[!0-9]*) die "--timeout must be a whole number, got '$CRACK_TIMEOUT'" ;; esac
case "$CRACK_CLONE_DEPTH" in ''|*[!0-9]*) die "--depth must be a whole number, got '$CRACK_CLONE_DEPTH'" ;; esac
[ "$CRACK_JOBS" -ge 1 ] || die "--jobs must be at least 1"

# ---------------------------------------------------------------------------
# Tool discovery. Nothing here assumes a path.
# ---------------------------------------------------------------------------
need() { command -v "$1" >/dev/null 2>&1 || die "'$1' is not on PATH and is required"; }

find_python() {
  if [ -n "$CRACK_PYTHON" ]; then
    command -v "$CRACK_PYTHON" >/dev/null 2>&1 || die "CRACK_PYTHON='$CRACK_PYTHON' is not executable"
    printf '%s' "$CRACK_PYTHON"; return
  fi
  local candidate
  for candidate in python3 python py; do
    if command -v "$candidate" >/dev/null 2>&1 &&
       "$candidate" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' 2>/dev/null; then
      printf '%s' "$candidate"; return
    fi
  done
  die "no python >= 3.9 found. Set CRACK_PYTHON to one."
}

# A cache directory that follows the XDG spec where it exists, so repeated runs
# under cron do not re-clone the book every time.
cache_root() {
  if [ -n "${XDG_CACHE_HOME:-}" ]; then printf '%s/crack-any-codebase' "$XDG_CACHE_HOME"
  elif [ -n "${LOCALAPPDATA:-}" ];   then printf '%s/crack-any-codebase' "$LOCALAPPDATA"
  else printf '%s/.cache/crack-any-codebase' "${HOME:-.}"
  fi
}

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------
[ -n "$TARGET" ] || { usage; exit 1; }
need git

PYTHON=$(find_python)
dbg "python          $PYTHON ($("$PYTHON" -c 'import sys;print(sys.version.split()[0])'))"

# Resolve the book checkout.
if [ -z "$CRACK_BOOK_DIR" ]; then
  CRACK_BOOK_DIR="$(cache_root)/book"
  dbg "book dir        $CRACK_BOOK_DIR (derived; override with --book)"
fi
if [ ! -d "$CRACK_BOOK_DIR/.git" ]; then
  if [ "$DRY_RUN" -eq 1 ]; then
    info "would clone $CRACK_BOOK_REPO into $CRACK_BOOK_DIR"
  else
    info "cloning the book into $CRACK_BOOK_DIR"
    mkdir -p "$(dirname "$CRACK_BOOK_DIR")"
    git clone --quiet "$CRACK_BOOK_REPO" "$CRACK_BOOK_DIR" \
      || die "could not clone $CRACK_BOOK_REPO"
  fi
fi
[ "$DRY_RUN" -eq 1 ] || [ -d "$CRACK_BOOK_DIR" ] \
  || die "book directory does not exist: $CRACK_BOOK_DIR"
BOOK_DIR=$(cd "$CRACK_BOOK_DIR" 2>/dev/null && pwd || printf '%s' "$CRACK_BOOK_DIR")

# ---------------------------------------------------------------------------
# Chapter discovery. This is the reason the script needs no chapter list: the
# book's own layout is the source of truth, so a chapter added upstream is
# picked up without touching this file.
# ---------------------------------------------------------------------------
discover_chapters() {
  local main_py chapter_dir
  [ -d "$BOOK_DIR" ] || return 0
  while IFS= read -r main_py; do
    chapter_dir=$(dirname "$(dirname "$main_py")")
    printf '%s\n' "$(basename "$chapter_dir")"
  done < <(find "$BOOK_DIR" -mindepth 3 -maxdepth 3 \
             -path '*/workflow/main.py' -type f 2>/dev/null | sort)
}

ALL_CHAPTERS=$(discover_chapters)
if [ -z "$ALL_CHAPTERS" ] && [ "$DRY_RUN" -eq 0 ]; then
  die "no chapters found under $BOOK_DIR (expected */workflow/main.py)"
fi

# Filter against --chapters. A bare 'ch05' matches 'ch05-product-intent', so
# callers never have to spell the full directory name.
select_chapters() {
  local wanted=$1 ch pattern matched any
  if [ -z "$wanted" ]; then printf '%s\n' "$ALL_CHAPTERS"; return; fi
  any=0
  while IFS= read -r ch; do
    [ -n "$ch" ] || continue
    matched=0
    # Unquoted expansion splits, but it also globs: a chapter argument
    # containing * would be matched against the current directory first.
    local old_ifs=$IFS reglob=0; IFS=','
    case $- in *f*) : ;; *) reglob=1; set -f ;; esac
    for pattern in $wanted; do
      pattern=$(printf '%s' "$pattern" | tr -d '[:space:]')
      [ -n "$pattern" ] || continue
      # Unquoted, so a wildcard in the argument works: 'ch0*' matches
      # ch03-workflow. Quoting these would make the pattern literal, which is
      # why --chapters 'ch0*' used to match nothing and report no such chapter.
      # set -f above stops the SHELL globbing $wanted against the filesystem;
      # it does not affect case matching, which is what we want here.
      case "$ch" in $pattern|$pattern-*) matched=1 ;; esac
    done
    IFS=$old_ifs
    [ "$reglob" -eq 1 ] && set +f
    if [ "$matched" -eq 1 ]; then printf '%s\n' "$ch"; any=1; fi
  done <<< "$ALL_CHAPTERS"
  [ "$any" -eq 1 ] || die "no chapter matches '$wanted'. Available: $(printf '%s' "$ALL_CHAPTERS" | tr '\n' ' ')"
}

CHAPTERS=$(select_chapters "$CRACK_CHAPTERS")

if [ "$LIST_ONLY" -eq 1 ]; then
  printf '%s\n' "$CHAPTERS"
  exit 0
fi

# ---------------------------------------------------------------------------
# Provider check. This script deliberately does not decide the provider; it
# only refuses to start a run that is certain to fail on the first LLM call.
#
# This happens before the clone and before any directory is created, so a run
# that cannot possibly succeed leaves nothing behind to clean up.
# ---------------------------------------------------------------------------
provider_hint() {
  if   [ -n "${LLM_PROVIDER:-}"      ]; then printf 'LLM_PROVIDER=%s' "$LLM_PROVIDER"
  elif [ -n "${ANTHROPIC_API_KEY:-}" ]; then printf 'ANTHROPIC_API_KEY'
  elif [ -n "${OPENAI_API_KEY:-}"    ]; then printf 'OPENAI_API_KEY'
  elif [ -n "${GEMINI_API_KEY:-}"    ]; then printf 'GEMINI_API_KEY'
  else printf ''
  fi
}
PROVIDER=$(provider_hint)
if [ -z "$PROVIDER" ] && [ "$DRY_RUN" -eq 0 ]; then
  die "no LLM provider key in the environment.
      Set one of ANTHROPIC_API_KEY, OPENAI_API_KEY or GEMINI_API_KEY,
      or LLM_PROVIDER if the book should pick differently.
      This script never stores or echoes a key."
fi

[ "$NO_CACHE" -eq 1 ] && export LLM_CACHE=0

# ---------------------------------------------------------------------------
# Resolve the target repository.
# ---------------------------------------------------------------------------
# A target that exists as a directory is used in place; anything else is
# remote. Checking the filesystem FIRST means a directory literally named
# 'owner/name' still wins, and it keeps this in step with the sibling
# pocketflow-automation script, which accepts the same forms.
is_url() {
  [ -d "$1" ] && return 1
  case "$1" in
    *://*|git@*:*|*.git) return 0 ;;
    */*)                 return 0 ;;   # owner/name
    *) return 1 ;;
  esac
}

# 'owner/name' is expanded to a GitHub URL; everything else is passed through.
normalise_repo() {
  case "$1" in
    *://*|git@*:*) printf '%s' "$1" ;;
    */*)           printf 'https://github.com/%s' "${1%.git}" ;;
    *)             printf '%s' "$1" ;;
  esac
}

repo_name_from() {
  local raw=$1
  raw=${raw%/}; raw=${raw%.git}
  printf '%s' "${raw##*[/:]}"
}

REPO_NAME=$(repo_name_from "$TARGET")
[ -n "$REPO_NAME" ] || die "could not derive a name from '$TARGET'"

if is_url "$TARGET"; then
  REPO_PATH="$(cache_root)/repos/$REPO_NAME"
  if [ -d "$REPO_PATH/.git" ]; then
    dbg "repo            reusing $REPO_PATH"
  elif [ "$DRY_RUN" -eq 1 ]; then
    info "would clone $(normalise_repo "$TARGET") into $REPO_PATH"
  else
    url=$(normalise_repo "$TARGET")
    info "cloning $url"
    mkdir -p "$(dirname "$REPO_PATH")"
    if [ "$CRACK_CLONE_DEPTH" -gt 0 ]; then
      warn "cloning at depth $CRACK_CLONE_DEPTH -- any git-history chapter will see a truncated past"
      git clone --quiet --depth "$CRACK_CLONE_DEPTH" "$url" "$REPO_PATH" || die "clone failed"
    else
      git clone --quiet "$url" "$REPO_PATH" || die "clone failed"
    fi
  fi
else
  [ -d "$TARGET" ] || die "not a directory and not a URL: $TARGET"
  REPO_PATH=$(cd "$TARGET" && pwd)
  # A shallow checkout already on disk is just as damaging to the history
  # chapter as one we made, so say so either way.
  if [ "$(git -C "$REPO_PATH" rev-parse --is-shallow-repository 2>/dev/null || echo false)" = "true" ]; then
    warn "$REPO_PATH is a shallow clone; run 'git -C \"$REPO_PATH\" fetch --unshallow' before trusting any git-history output"
  fi
fi

# ---------------------------------------------------------------------------
# Output root.
# ---------------------------------------------------------------------------
if [ -z "$CRACK_OUT_DIR" ]; then
  CRACK_OUT_DIR="$PWD/crack-output/$REPO_NAME"
  dbg "out dir         $CRACK_OUT_DIR (derived; override with --out)"
fi
OUT_DIR=$CRACK_OUT_DIR
[ "$DRY_RUN" -eq 1 ] || mkdir -p "$OUT_DIR"

# ---------------------------------------------------------------------------
# Virtualenv and dependencies.
# ---------------------------------------------------------------------------
REQUIREMENTS="$BOOK_DIR/utils/requirements.txt"
if [ "$SKIP_INSTALL" -eq 0 ] && [ "$DRY_RUN" -eq 0 ]; then
  [ -f "$REQUIREMENTS" ] || die "no requirements file at $REQUIREMENTS -- is --book pointing at the right checkout?"
  [ -n "$CRACK_VENV" ] || CRACK_VENV="$BOOK_DIR/.venv"
  if [ ! -d "$CRACK_VENV" ]; then
    info "creating virtualenv $CRACK_VENV"
    "$PYTHON" -m venv "$CRACK_VENV" || die "could not create a virtualenv"
  fi
  # Windows and POSIX layouts differ; pick whichever exists.
  for candidate in "$CRACK_VENV/bin/python" "$CRACK_VENV/Scripts/python.exe" "$CRACK_VENV/Scripts/python"; do
    [ -x "$candidate" ] && { PYTHON=$candidate; break; }
  done
  dbg "venv python     $PYTHON"
  info "installing dependencies"
  "$PYTHON" -m pip install --quiet --disable-pip-version-check -r "$REQUIREMENTS" \
    || die "dependency install failed"
fi

# ---------------------------------------------------------------------------
# Run
# ---------------------------------------------------------------------------
RUN_ID=$(date +%Y%m%dT%H%M%S)
LOG_DIR="$OUT_DIR/logs"
SUMMARY="$OUT_DIR/SUMMARY.md"
RESULTS=$(mktemp 2>/dev/null || printf '%s' "${TMPDIR:-/tmp}/crack.$$")
trap 'rm -f "$RESULTS"' EXIT INT TERM

[ "$DRY_RUN" -eq 1 ] || mkdir -p "$LOG_DIR"

info "repository      $REPO_PATH"
info "book            $BOOK_DIR"
info "output          $OUT_DIR"
info "provider        ${PROVIDER:-<none: dry run>}"
info "chapters        $(printf '%s' "$CHAPTERS" | tr '\n' ' ')"
info "jobs            $CRACK_JOBS"

run_chapter() {
  local chapter=$1
  local workflow_dir="$BOOK_DIR/$chapter/workflow"
  local chapter_out="$OUT_DIR/$chapter"
  local log="$LOG_DIR/$chapter.log"
  local started ended status

  if [ "$DRY_RUN" -eq 1 ]; then
    printf '  (cd %s && %s main.py %s --out %s)\n' \
      "$workflow_dir" "$PYTHON" "$REPO_PATH" "$chapter_out" >&2
    return 0
  fi

  mkdir -p "$chapter_out"
  started=$(date +%s)
  printf '%s%s  %s...%s\n' "$C_DIM" "$(date +%H:%M:%S)" "$chapter" "$C_OFF" >&2

  set +e
  if [ "$CRACK_TIMEOUT" -gt 0 ] && command -v timeout >/dev/null 2>&1; then
    ( cd "$workflow_dir" && timeout "$CRACK_TIMEOUT" \
        "$PYTHON" main.py "$REPO_PATH" --out "$chapter_out" ) >"$log" 2>&1
  else
    ( cd "$workflow_dir" && \
        "$PYTHON" main.py "$REPO_PATH" --out "$chapter_out" ) >"$log" 2>&1
  fi
  status=$?
  set -e
  ended=$(date +%s)

  local files=0
  [ -d "$chapter_out" ] && files=$(find "$chapter_out" -type f 2>/dev/null | wc -l | tr -d ' ')

  printf '%s\t%s\t%s\t%s\n' "$chapter" "$status" "$((ended - started))" "$files" >>"$RESULTS"

  if [ "$status" -eq 0 ]; then
    printf '%s  ok%s      %s  %ss, %s file(s)\n' "$C_GRN" "$C_OFF" "$chapter" "$((ended - started))" "$files" >&2
  elif [ "$status" -eq 124 ]; then
    printf '%s  timeout%s %s  after %ss -- see %s\n' "$C_RED" "$C_OFF" "$chapter" "$CRACK_TIMEOUT" "$log" >&2
  else
    printf '%s  FAILED%s  %s  exit %s -- see %s\n' "$C_RED" "$C_OFF" "$chapter" "$status" "$log" >&2
    [ "$VERBOSE" -eq 1 ] && tail -n 15 "$log" >&2
  fi
  return 0
}

failed=0
if [ "$CRACK_JOBS" -eq 1 ]; then
  while IFS= read -r chapter; do
    [ -n "$chapter" ] || continue
    run_chapter "$chapter"
    if [ "$CRACK_KEEP_GOING" -eq 0 ] && [ -s "$RESULTS" ] &&
       awk -F'\t' '$2 != 0 { found = 1 } END { exit found ? 0 : 1 }' "$RESULTS"; then
      warn "stopping at the first failure (--fail-fast)"
      break
    fi
  done <<< "$CHAPTERS"
else
  running=0
  while IFS= read -r chapter; do
    [ -n "$chapter" ] || continue
    run_chapter "$chapter" &
    running=$((running + 1))
    if [ "$running" -ge "$CRACK_JOBS" ]; then wait -n 2>/dev/null || wait; running=$((running - 1)); fi
  done <<< "$CHAPTERS"
  wait
fi

[ "$DRY_RUN" -eq 1 ] && { info "dry run: nothing was executed"; exit 0; }

# ---------------------------------------------------------------------------
# Summary. Written as a file so a scheduled run leaves evidence behind, and
# echoed so an interactive run does not need to open it.
# ---------------------------------------------------------------------------
{
  printf '# Crack-Any-Codebase run\n\n'
  printf '| Field | Value |\n| --- | --- |\n'
  printf '| Repository | `%s` |\n' "$REPO_PATH"
  printf '| Commit | `%s` |\n' "$(git -C "$REPO_PATH" rev-parse HEAD 2>/dev/null || echo 'not a git checkout')"
  printf '| Shallow | %s |\n' "$(git -C "$REPO_PATH" rev-parse --is-shallow-repository 2>/dev/null || echo 'n/a')"
  printf '| Book | `%s` @ `%s` |\n' "$BOOK_DIR" "$(git -C "$BOOK_DIR" rev-parse --short HEAD 2>/dev/null || echo '?')"
  printf '| Provider | %s |\n' "${PROVIDER:-unset}"
  printf '| LLM cache | %s |\n' "$([ "${LLM_CACHE:-1}" = "0" ] && echo disabled || echo enabled)"
  printf '| Run id | %s |\n' "$RUN_ID"
  printf '| Finished | %s |\n\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  printf '| Chapter | Result | Seconds | Files |\n| --- | --- | --- | --- |\n'
  if [ -s "$RESULTS" ]; then
    sort "$RESULTS" | while IFS=$'\t' read -r ch st secs files; do
      case "$st" in
        0)   printf '| %s | ok | %s | %s |\n' "$ch" "$secs" "$files" ;;
        124) printf '| %s | **timeout** | %s | %s |\n' "$ch" "$secs" "$files" ;;
        *)   printf '| %s | **failed (exit %s)** | %s | %s |\n' "$ch" "$st" "$secs" "$files" ;;
      esac
    done
  fi
  printf '\nLogs: `%s`\n' "$LOG_DIR"
} > "$SUMMARY"

failed=$(awk -F'\t' '$2 != 0' "$RESULTS" 2>/dev/null | wc -l | tr -d ' ')
total=$(wc -l < "$RESULTS" 2>/dev/null | tr -d ' ')

log ""
info "summary written to $SUMMARY"
if [ "${failed:-0}" -gt 0 ]; then
  printf '%s%s of %s chapter(s) failed%s\n' "$C_RED" "$failed" "$total" "$C_OFF" >&2
  exit 2
fi
printf '%sall %s chapter(s) succeeded%s\n' "$C_GRN" "$total" "$C_OFF" >&2
exit 0
