#!/bin/bash
# Offline regression test for ai-cleanup (carry out an approved clean-up).
#
# Builds a throwaway HOME, TASKS_DIR and five git repositories, writes a
# routine snapshot by hand, and checks the plan, the refusal of a changed
# plan, a dry run that changes nothing, and a real run: merges with passing
# and failing tests, a stale branch rebased first, a dirty repository, a
# project with no test command, a busy project lock, suggestions promoted,
# skipped and deleted, a merged branch and an orphan proposal removed.
# Never touches the live tree.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_DIR=$(dirname "$SCRIPT_DIR")

tmp=$(mktemp -d)
cleanup() { [ -n "${KEEP:-}" ] && echo "kept $tmp" >&2 && return; rm -rf "$tmp"; }
trap cleanup EXIT

export HOME="$tmp/home"
export TASKS_DIR="$tmp/tasks"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
T="$TASKS_DIR"
mkdir -p "$HOME" "$T"/{projects,inbox,run,review,done,suggestions,backlog-for-review,scheduled/.state,.locks}

FAILURES=0
fail() { echo "FAIL: $*" >&2; FAILURES=$((FAILURES + 1)); }

APP="$tmp/app"
mkdir -p "$APP"
cp "$REPO_DIR/ai-cleanup" "$REPO_DIR/ai-housekeep" "$REPO_DIR/lib.sh" "$APP/"
: > "$APP/config"
AC="$APP/ai-cleanup"

# ── 0. An empty tree: exit 0, nothing to carry out ─────────────────────────
out=$("$AC" 2>"$tmp/err") || fail "empty tree: non-zero exit"
[ ! -s "$tmp/err" ] || fail "empty tree: stderr: $(cat "$tmp/err")"
grep -q '(nothing)' <<< "$out" || fail "empty tree: should have nothing to carry out"

# ── Fixture ────────────────────────────────────────────────────────────────
mkrepo() {  # mkrepo <project> [test-command]
    local r="$HOME/Projects/$1"
    mkdir -p "$r/tests"
    git -C "$r" init -q -b main
    printf 'base\n' > "$r/app.txt"
    printf '#!/bin/sh\nexit 0\n' > "$r/tests/test_base.sh"
    git -C "$r" add -A && git -C "$r" commit -q -m init
    {
        printf '## Working Directory\n`~/Projects/%s/`\n\n## Isolation: worktree\n\n## Base Branch: main\n' "$1"
        if [ -n "${2:-}" ]; then printf '\n## Merge Test Command: %s\n' "$2"; fi
    } > "$T/projects/$1.md"
}
branch() {  # branch <project> <name> <file> <content>
    local r="$HOME/Projects/$1"
    git -C "$r" checkout -q -b "ai/$2" main
    mkdir -p "$(dirname "$r/$3")"
    printf '%s\n' "$4" > "$r/$3"
    git -C "$r" add -A && git -C "$r" commit -q -m "$2"
    git -C "$r" checkout -q main
}
TESTCMD='sh {path}'
PASS=$'#!/bin/sh\nexit 0'
FAILT=$'#!/bin/sh\necho boom\nexit 1'

mkrepo p1 "$TESTCMD"
branch p1 a-good tests/test_good.sh "$PASS"
branch p1 b-bad tests/test_bad.sh "$FAILT"
branch p1 c-after feature-c.txt 'c'
branch p1 merged-m feature-m.txt 'm'
git -C "$HOME/Projects/p1" cherry-pick ai/merged-m >/dev/null   # merged, new hash
git -C "$HOME/Projects/p1" config branch.ai/merged-m.aiBase main

# p2: a stale branch (carries an old copy of 'early', which main received
# under a new hash and then edited again).
mkrepo p2 "$TESTCMD"
R2="$HOME/Projects/p2"
git -C "$R2" checkout -q -b old main
printf 'early\n' > "$R2/rewrite.txt"; git -C "$R2" add -A; git -C "$R2" commit -q -m early
git -C "$R2" checkout -q -b ai/stale-s
printf '#!/bin/sh\nexit 0\n' > "$R2/tests/test_stale.sh"; git -C "$R2" add -A; git -C "$R2" commit -q -m stale-s
git -C "$R2" checkout -q main
printf 'x\n' > "$R2/other.txt"; git -C "$R2" add -A; git -C "$R2" commit -q -m unrelated
git -C "$R2" cherry-pick old >/dev/null
printf 'later\n' > "$R2/rewrite.txt"; git -C "$R2" commit -q -am later
git -C "$R2" branch -q -D old

mkrepo p3 "$TESTCMD"; branch p3 dirty-d feature-d.txt 'd'
printf 'local edit\n' > "$HOME/Projects/p3/app.txt"               # uncommitted
mkrepo p4; branch p4 notest-n feature-n.txt 'n'                    # no test command
mkrepo p5 "$TESTCMD"; branch p5 locked-l feature-l.txt 'l'

# Suggestions and the routine's snapshot.
sugg() { printf '# %s\n\n## Project\np1\n' "$1" > "$T/suggestions/$1.md"; }
sugg go-now; sugg go-changed; sugg wait-good; sugg wait-bad; sugg drop-me; sugg ask-me
sha() { sha256sum "$T/suggestions/$1.md" | cut -c1-8; }
SNAP="$T/scheduled/.state/pipeline-cleanup-prep.snapshot.md"
{
    printf 's:%s | v=%s | since=2026-12-20 | checked=2026-12-20 | sha=%s\n' \
        go-now launch "$(sha go-now)" \
        go-changed launch "$(sha go-changed)" \
        wait-good after-merge:ai/a-good "$(sha wait-good)" \
        wait-bad after-merge:ai/b-bad "$(sha wait-bad)" \
        drop-me delete "$(sha drop-me)" \
        ask-me ask "$(sha ask-me)"
} > "$SNAP"
printf '\nedited after judging\n' >> "$T/suggestions/go-changed.md"
printf 'x\n' > "$T/review/2026-12-01_gone-task.proposal"
printf 'x\n' > "$T/review/2026-12-01_live-task.proposal"
printf '# L\n\n## Project\np1\n' > "$T/review/2026-12-01_live-task.md"

# ── 1. The plan ────────────────────────────────────────────────────────────
plan=$("$AC" 2>"$tmp/err") || fail "plan: non-zero exit"
[ ! -s "$tmp/err" ] || fail "plan: stderr: $(cat "$tmp/err")"
id=$(sed -n 's/.*  plan \([0-9a-f]\{8\}\)$/\1/p' <<< "$plan")
[ -n "$id" ] || fail "plan: no plan id"
num() { grep -E "^  [0-9]+\. $1" <<< "$plan" | sed -E 's/^  ([0-9]+)\..*/\1/'; }
for x in 'merge .*ai/a-good' 'merge .*ai/b-bad' 'merge .*ai/c-after' 'merge .*ai/stale-s.*rebase first: 1 stale' \
         'merge .*ai/dirty-d' 'merge .*ai/notest-n' 'merge .*ai/locked-l' 'launch +go-now' 'launch +go-changed' \
         'after-merge +wait-good' 'after-merge +wait-bad' 'delete +drop-me' 'delete-branch .*ai/merged-m' \
         'orphan .*gone-task'; do
    [ -n "$(num "$x")" ] || fail "plan: missing '$x'"
done
grep -q 'ask-me: ask' <<< "$plan" || fail "plan: ask item not listed for the human"
grep -qE '^  [0-9]+\. .*live-task' <<< "$plan" && fail "plan: a live task's proposal is not an orphan"
[ "$(num 'merge .*ai/a-good')" = 1 ] || fail "plan: merges must come first, sorted"

# ── 2. A changed plan is refused ───────────────────────────────────────────
rc=0; "$AC" --plan deadbeef --apply all >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 1 ] || fail "a wrong plan id must be refused (rc $rc)"
rc=0; "$AC" --apply all >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail "--apply without --plan must exit 2"

# ── 3. A dry run changes nothing ───────────────────────────────────────────
state() {
    (cd "$tmp" && find home/Projects tasks -path '*/.git/logs' -prune -o -path '*/.git/objects' -prune \
        -o -printf '%p %s\n' | sort)
    for r in "$HOME"/Projects/*/; do git -C "$r" for-each-ref --format='%(refname) %(objectname)'; done
}
before=$(state)
"$AC" --plan "$id" --apply all --dry-run > "$tmp/dry" 2>&1 || true
[ "$before" = "$(state)" ] || { fail "dry run changed something"; diff <(echo "$before") <(state) | head >&2; }
grep -q 'would run: git -C .*p2 rebase' "$tmp/dry" || fail "dry run: rebase not shown"
grep -q 'would test: sh tests/test_good.sh' "$tmp/dry" || fail "dry run: test command not shown"

# ── 4. The real run ────────────────────────────────────────────────────────
exec 9>"$T/.locks/p5.lock"; flock -n 9                  # a task is running on p5
rc=0; "$AC" --plan "$id" --apply all > "$tmp/run" 2>&1 || rc=$?
exec 9>&-
[ "$rc" -eq 1 ] || fail "a run with skipped items must exit 1 (rc $rc)"
R1="$HOME/Projects/p1"
# Capture first: `git log | grep -q` under pipefail fails at random, when grep
# exits on its match before git log has finished writing (SIGPIPE, 141).
has() { local subjects; subjects=$(git -C "$1" log --format=%s main); grep -qx "$2" <<< "$subjects"; }
has "$R1" a-good || fail "a-good should be merged"
has "$R1" b-bad && fail "b-bad failed its test and must not be merged"
[ -z "$(git -C "$R1" status --porcelain)" ] || fail "a failed test must leave the tree clean"
[ ! -e "$R1/.git/MERGE_HEAD" ] || fail "a failed test must abort the merge"
grep -q 'b-bad: test tests/test_bad.sh failed (exit 1); merge aborted' "$tmp/run" || fail "failed test not reported"
grep -q 'boom' "$tmp/run" || fail "failing test output not shown"
has "$R1" c-after && fail "c-after must stop after b-bad failed in the same repository"
grep -q 'c-after: p1 stopped earlier (test tests/test_bad.sh failed)' "$tmp/run" || fail "stop reason not reported"
has "$R2" stale-s || fail "stale-s should be merged after its rebase"
[ "$(git -C "$R2" log --format=%s main | grep -cx early)" = 1 ] || fail "the stale copy must not come back"
grep -q 'dirty-d: p3 has uncommitted changes' "$tmp/run" || fail "dirty repository not refused"
grep -q 'notest-n: project p4 has no ## Merge Test Command' "$tmp/run" || fail "missing test command not refused"
grep -q 'locked-l: project p5 is busy' "$tmp/run" || fail "busy project lock not respected"
has "$HOME/Projects/p5" locked-l && fail "locked-l merged under a busy lock"

ls "$T/inbox/"*_go-now.md >/dev/null 2>&1 || fail "go-now should be promoted"
[ -f "$T/suggestions/go-changed.md" ] || fail "go-changed was edited after judging and must stay"
ls "$T/inbox/"*_wait-good.md >/dev/null 2>&1 || fail "wait-good: its branch merged in this run"
[ -f "$T/suggestions/wait-bad.md" ] || fail "wait-bad: its branch did not merge"
[ ! -e "$T/suggestions/drop-me.md" ] || fail "drop-me should be deleted"
[ -f "$T/suggestions/ask-me.md" ] || fail "ask-me must never be touched"
git -C "$R1" show-ref --quiet refs/heads/ai/merged-m && fail "merged-m should be deleted"
[ -z "$(git -C "$R1" config --get branch.ai/merged-m.aiBase || true)" ] || fail "merged-m's config section should go"
[ ! -e "$T/review/2026-12-01_gone-task.proposal" ] || fail "orphan proposal should be removed"
[ -f "$T/review/2026-12-01_live-task.proposal" ] || fail "a live task's proposal must stay"
grep -q 'plan '"$id"' | 1 | done |' "$T/.cleanup/log" || fail "log line missing"
grep -q 'push:' "$tmp/run" && grep -q '  p1: main' "$tmp/run" || fail "pushes not listed"

# ── 5. --no-tests merges a project with no test command ────────────────────
plan2=$("$AC")
id2=$(sed -n 's/.*  plan \([0-9a-f]\{8\}\)$/\1/p' <<< "$plan2")
n=$(grep -E '^  [0-9]+\. merge .*ai/notest-n' <<< "$plan2" | sed -E 's/^  ([0-9]+)\..*/\1/')
"$AC" --plan "$id2" --apply "$n" --no-tests > "$tmp/run2" 2>&1 || fail "--no-tests run failed: $(cat "$tmp/run2")"
has "$HOME/Projects/p4" notest-n || fail "--no-tests should merge notest-n"

# ── 6. An old snapshot: suggestions are left out of the plan ───────────────
touch -d '3 days ago' "$SNAP"
plan3=$("$AC")
grep -qE '^  [0-9]+\. (launch|after-merge|delete) ' <<< "$plan3" && fail "stale snapshot: suggestions must not be carried out"
grep -q 'verdict is .*h old' <<< "$plan3" || fail "stale snapshot: not explained"

if [ "$FAILURES" -eq 0 ]; then
    echo "PASS: test_cleanup.sh"
else
    echo "$FAILURES failure(s)" >&2
    exit 1
fi
