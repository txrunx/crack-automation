# crack-automation

`crack.sh` runs the [Crack Any Codebase with AI](https://github.com/zachary62/Crack-Any-Codebase-with-AI)
workflows over a repository, unattended.

The book's README asks you to clone it, install the requirements, export a
provider key, then `cd` into each chapter and follow its own README one at a
time. Every chapter turns out to expose the same CLI:

    python main.py <repo_path> --out <dir>

so the chapters do not have to be listed anywhere. `crack.sh` finds them by
looking for `*/workflow/main.py`, which is why a chapter added upstream is
picked up with no change here — there is a test for exactly that.

## Nothing is hardcoded

| Setting | Flag | Variable | Default |
| --- | --- | --- | --- |
| Target repo | positional | — | required |
| Book checkout | `--book` | `CRACK_BOOK_DIR` | cloned into the OS cache dir |
| Output root | `--out` | `CRACK_OUT_DIR` | `./crack-output/<repo-name>` |
| Chapters | `--chapters` | `CRACK_CHAPTERS` | every chapter discovered |
| Parallelism | `--jobs` | `CRACK_JOBS` | 1 |
| Per-chapter timeout | `--timeout` | `CRACK_TIMEOUT` | 0 (none) |
| Clone depth | `--depth` | `CRACK_CLONE_DEPTH` | 0 (full history) |
| Python | — | `CRACK_PYTHON` | first `python3`/`python`/`py` ≥ 3.9 |
| Virtualenv | — | `CRACK_VENV` | `<book>/.venv` |
| Provider | — | the book's own vars | whichever key is set |
| Model | — | the book's own vars | the book's default |

A flag beats a variable; a variable beats the derived default. The resolved
values are printed at startup, so a scheduled run records what it actually did.

**The script never names a model or picks a provider.** It only checks that one
of `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GEMINI_API_KEY` or `LLM_PROVIDER` is
set, so that a long run does not die on its first call. Keys are never echoed,
logged or written to the summary — only which *variable* was used.

The one unavoidable literal is the upstream repository URL, and it is still
overridable with `CRACK_BOOK_REPO`.

## Use

    ./crack.sh https://github.com/karpathy/micrograd        # everything
    ./crack.sh --chapters ch05,ch09 --jobs 2 ~/code/my-app  # two chapters
    ./crack.sh --list ~/code/my-app                         # what would run
    ./crack.sh --dry-run https://github.com/foo/bar         # no API calls

Output lands in `<out>/<chapter>/`, logs in `<out>/logs/`, and a `SUMMARY.md`
records the target commit, the book commit, the provider variable, and each
chapter's result, duration and file count.

Exit status is `0` all good, `1` nothing ran (usage or environment), `2` at
least one chapter failed — so a scheduler can tell "broken setup" from "one
chapter failed", which is the distinction that matters at 3am.

### Clone depth matters

Chapter 6 reads git history. A shallow clone makes its output confidently
wrong rather than absent, so the default is a full clone, and a shallow target
that is already on disk earns a warning rather than silent nonsense.

## Automation

`.github/workflows/crack.yml` drives the same script three ways: manually
against any repo, on a schedule against the `REPOS_TO_CRACK` variable, or via
`workflow_call` from another workflow. It caches the book checkout and the
book's own LLM response cache between runs, writes `SUMMARY.md` to the run
page, and uploads the output as an artifact. Set `ANTHROPIC_API_KEY` (or
`OPENAI_API_KEY` / `GEMINI_API_KEY`) as a repository secret.

With no scheduled target configured it exits early with a notice instead of
guessing at one.

For cron instead:

    0 3 * * 1  cd /path/to/crack-automation && \
      ANTHROPIC_API_KEY=$(cat ~/.secrets/anthropic) \
      ./crack.sh --timeout 1800 https://github.com/owner/name \
      >> ~/logs/crack.log 2>&1

On Windows, the same line as a Task Scheduler action through
`"C:\Program Files\Git\bin\bash.exe" -lc "..."`.

## Tests

    ./test_crack.sh [path-to-a-book-checkout]

48 tests, no API key and no LLM calls. The orchestration is tested against a
fixture book of stub `workflow/main.py` files that honour the real CLI and can
be told to succeed, fail, hang or write files — which is how timeout handling,
`--fail-fast`, parallelism, exit codes and the summary are checked without
spending anything.

Two things a fixture cannot prove are checked against a real checkout: that
discovery finds the actual chapters, and that every real workflow declares
`repo_path` and `--out`. That second one is read out of the source with `ast`
rather than by running `main.py --help`, because `--help` never reaches
argparse — the module imports `pocketflow` first, so it fails before printing
anything unless the dependencies are already installed.

### What the tests caught

- **A failed preflight left a directory behind.** The output root was created
  before the provider check, so a run that could not start still littered. The
  check now happens before the clone and before any `mkdir`.
- **The `--fail-fast` test could not fail.** The fixture's broken chapter
  sorted last, so stopping early and not stopping early produced identical
  results. With a chapter that sorts first, the test tells them apart: 1
  chapter row with the flag, 5 without.
- **`--chapters 'ch0*'` matched nothing.** The `case` pattern was quoted,
  which makes a shell pattern literal, so a wildcard could never match and the
  run stopped with "no chapter matches". Wildcards now work. Separately the
  comma split is done under `set -f`, so a pattern can never be replaced by a
  local filename — the sibling script had that bug for real, with
  `--exclude '*test*'` arriving as `test_pf.sh`.
- **One test asserted a path form, not a behaviour**, and broke under Git
  Bash's POSIX-to-Windows path rewriting while the script was working fine.

Separately, parsing the workflow YAML (not a shell test) caught `chapters:{`
in the `workflow_call` block — YAML needs a space before a flow mapping, so
GitHub would have rejected the file on push. Worth running a parser over any
workflow before committing it; the error is invisible by eye.

## Limits

- **No chapter has been run end to end here.** That needs a provider key and
  spends money per run. What is tested is everything around the call: the CLI
  contract, discovery, filtering, logging, failure handling, timeouts,
  parallelism, exit codes and the summary.
- Chapters 11–18 ship prompts only, with no `workflow/main.py`, so discovery
  correctly finds seven runnable chapters, not eighteen.
- `ch14` exists twice upstream (`ch14-data-ml-pipelines` and `ch14-ml-pipelines`);
  neither has a workflow, so neither is discovered.
- The book's README shows `ch05 --out ...prd.md` as if `--out` were a file,
  but its `main.py` treats it as a directory. This script always passes a
  directory, which is what the code expects.
