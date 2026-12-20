#!/bin/bash
# Offline regression test for ai-housekeep (the clean-up facts view).
#
# Builds a throwaway HOME, TASKS_DIR and git repository, runs the script
# against them, and checks every section of its JSON output, plus that the
# run wrote nothing: not into the tree, not into the repository (no object,
# no ref, no index refresh). Never touches the live tree.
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
mkdir -p "$HOME" "$T"/{projects,inbox,run,review,done,suggestions,backlog-for-review,.precondition}

FAILURES=0
fail() { echo "FAIL: $*" >&2; FAILURES=$((FAILURES + 1)); }

# A copy of the script with an empty config: load_config reads the config
# beside the script, and the repository's own config is the user's.
APP="$tmp/app"
mkdir -p "$APP"
cp "$REPO_DIR/ai-housekeep" "$REPO_DIR/lib.sh" "$APP/"
: > "$APP/config"
HK="$APP/ai-housekeep"

# ── 0. An empty tree: exit 0, empty sections, nothing on stderr ────────────
out=$("$HK" --json 2>"$tmp/err") || fail "empty tree: non-zero exit"
[ ! -s "$tmp/err" ] || fail "empty tree: stderr not empty: $(cat "$tmp/err")"
[ "$(jq '[.repos,.branches,.suggestions,.review,.inbox.blocked]|map(length)|add' <<< "$out")" = 0 ] \
    || fail "empty tree: sections not empty"
"$HK" > /dev/null 2>&1 || fail "empty tree: text mode non-zero exit"

# ── Fixture repository ─────────────────────────────────────────────────────
REPO="$HOME/Projects/demo"
mkdir -p "$REPO"
git -C "$REPO" init -q -b main
printf 'base\n' > "$REPO/shared.txt"
printf 'one\n' > "$REPO/file.txt"
git -C "$REPO" add -A
git -C "$REPO" commit -q -m init
printf '## Working Directory\n`~/Projects/demo/`\n\n## Isolation: worktree\n\n## Base Branch: main\n' > "$T/projects/iso.md"
printf '## Working Directory\n`~/Projects/demo/`\n' > "$T/projects/plain.md"

branch() {  # branch <name> <file> <content>
    git -C "$REPO" checkout -q -b "ai/$1" main
    printf '%s\n' "$3" > "$REPO/$2"
    git -C "$REPO" add -A
    git -C "$REPO" commit -q -m "$1"
    git -C "$REPO" checkout -q main
}
branch ready-a shared.txt 'from a'     # conflicts with ready-b
branch ready-b shared.txt 'from b'
branch ready-c new-c.txt 'c'           # clean, alone
branch vs-base file.txt 'branch side'  # main changes file.txt below
branch merged-m new-m.txt 'm'
branch sibling new-s.txt 's'
branch wait-w new-w.txt 'w'
# main moves on: conflicts with vs-base, and takes merged-m and sibling by
# cherry-pick (patch-equivalent, a new hash, exactly like a pull --rebase).
printf 'main side\n' > "$REPO/file.txt"
git -C "$REPO" commit -q -am 'main edit'
git -C "$REPO" cherry-pick ai/merged-m >/dev/null
git -C "$REPO" cherry-pick ai/sibling >/dev/null
git -C "$REPO" worktree add -q "$HOME/Projects/demo-sibling" ai/sibling 2>/dev/null

# A branch built on work main later received under NEW hashes (the user
# pulls with --rebase): stale-r carries the old copy of 'early' plus its own
# commit. main then edits the same file again, so a plain merge of stale-r
# conflicts on rewrite.txt, while its own commit alone applies cleanly.
git -C "$REPO" checkout -q -b old-base main
printf 'early\n' > "$REPO/rewrite.txt"
git -C "$REPO" add -A && git -C "$REPO" commit -q -m early
git -C "$REPO" checkout -q -b ai/stale-r
printf 'r\n' > "$REPO/new-r.txt"
git -C "$REPO" add -A && git -C "$REPO" commit -q -m stale-r
git -C "$REPO" checkout -q main
# main moves first, so the cherry-pick below gets a NEW hash (onto the old
# parent it would recreate the identical commit).
printf 'unrelated\n' > "$REPO/other.txt"
git -C "$REPO" add -A && git -C "$REPO" commit -q -m 'main unrelated'
git -C "$REPO" cherry-pick old-base >/dev/null
printf 'later\n' > "$REPO/rewrite.txt"
git -C "$REPO" commit -q -am 'main moves rewrite.txt on'
git -C "$REPO" branch -q -D old-base
# fresh-f starts from the current main: merged raw against stale-r it would
# conflict on rewrite.txt, against stale-r's replay it must not.
branch fresh-f new-f.txt 'f'

# Queue state: wait-w has a task in flight; a review task with a proposal
# and a dependent that is therefore dead; a failing precondition, and a
# stale marker whose task left the inbox.
printf '# W\n\n## Project\niso\n' > "$T/inbox/2026-12-01_wait-w.md"
printf '# R\n\n## Project\nplain\n\n## Retries\n3\n' > "$T/review/2026-12-01_rev-r.md"
printf 'x\n' > "$T/review/2026-12-01_rev-r.proposal"
printf '# D\n\n## Project\nplain\n\n## Depends-on\nrev-r\n' > "$T/inbox/2026-12-02_dep-d.md"
printf '# P\n\n## Project\nplain\n' > "$T/inbox/2026-12-03_pre-p.md"
printf 'since: 2026-12-03 10:00\nchecked: 2026-12-04 10:00\ncommand: test -s /x\nexit: 1\n' > "$T/.precondition/2026-12-03_pre-p"
printf 'since: 2026-11-01 10:00\nexit: 1\n' > "$T/.precondition/2026-11-01_gone"

# Done tasks the suggestions name as their origin.
printf '# A\n\n## Project\niso\n' > "$T/done/2026-12-01_10-00_2026-12-01_ready-a.task.md"
printf '# M\n\n## Project\niso\n' > "$T/done/2026-12-01_10-00_2026-12-01_merged-m.task.md"
printf '# G\n\n## Project\niso\n' > "$T/done/2026-12-01_10-00_2026-12-01_gone-g.task.md"
printf '# S\n\n## Project\nplain\n' > "$T/done/2026-12-01_10-00_2026-12-01_shared-s.task.md"

sugg() {  # sugg <slug> <origin> [origin-project]
    printf '# Title %s\n\n## Project\niso\n\n## Origin\nSuggested after %s completed in %s.\n' \
        "$1" "'$2'" "'${3:-iso}'" > "$T/suggestions/$1.md"
}
sugg follow-a 2026-12-01_ready-a
sugg follow-m 2026-12-01_merged-m
sugg follow-g 2026-12-01_gone-g
sugg follow-s 2026-12-01_shared-s plain
sugg follow-x 2026-12-09_not-done-yet
sugg wait-w 2026-12-01_merged-m           # same slug as an inbox task
printf '# Hand written\n\n## Project\niso\n' > "$T/suggestions/hand.md"

# Snapshot of everything a run could write, taken AFTER the fixture is
# built, so any difference is the script's.
snapshot() {
    (cd "$tmp" && find home/Projects tasks -path '*/.git/logs' -prune -o -printf '%p %s %T@\n' | sort)
}
before=$(snapshot)
objects_before=$(git -C "$REPO" count-objects -v | grep -E '^(count|in-pack):')

out=$("$HK" --json 2>"$tmp/err") || fail "fixture: non-zero exit"
[ ! -s "$tmp/err" ] || fail "fixture: stderr not empty: $(cat "$tmp/err")"
"$HK" > "$tmp/text" 2>&1 || fail "fixture: text mode non-zero exit"

# ── 1. Read-only ───────────────────────────────────────────────────────────
[ "$before" = "$(snapshot)" ] || { fail "a run changed files in the tree or the repository";
    diff <(echo "$before") <(snapshot) | head -5 >&2; }
[ "$objects_before" = "$(git -C "$REPO" count-objects -v | grep -E '^(count|in-pack):')" ] \
    || fail "the conflict check left objects in the repository"

br() { jq -c --arg b "ai/$1" '.branches[] | select(.branch == $b)' <<< "$out"; }
field() { jq -r "$2" <<< "$(br "$1")"; }

# ── 2. Branch states ───────────────────────────────────────────────────────
[ "$(jq '.branches|length' <<< "$out")" = 9 ] || fail "expected 9 branches"
for b in ready-a ready-b ready-c vs-base stale-r fresh-f; do
    [ "$(field "$b" .state)" = merge ] || fail "$b should be ready to merge, got $(field "$b" .state)"
done
[ "$(field merged-m .state)" = done ] || fail "cherry-picked branch should read as merged (patch-equivalent)"
[ "$(field wait-w .state)" = wait ] || fail "branch with a task in inbox should be wait"
[ "$(field wait-w .tasks_in_flight)" = 1 ] || fail "wait-w should count 1 task in flight"
[ "$(field sibling .state)" = done ] || fail "sibling branch should read as merged"
[ "$(field sibling .checked_out_at)" = "$HOME/Projects/demo-sibling" ] || fail "sibling checkout not reported"
[ "$(field merged-m .checked_out_at)" = null ] || fail "unchecked-out branch reported as checked out"
[ "$(field ready-c .commits)" = 1 ] || fail "ready-c should count 1 commit"
[ "$(field ready-c '.files|join(",")')" = new-c.txt ] || fail "ready-c files wrong"
[ "$(field ready-c .base)" = main ] || fail "base should fall back to the project's Base Branch"

# ── 3. Conflicts ───────────────────────────────────────────────────────────
[ "$(field vs-base .conflicts_with_base)" = true ] || fail "vs-base should conflict with main"
[ "$(field vs-base '.conflict_files|join(",")')" = file.txt ] || fail "vs-base conflict file wrong"
[ "$(field ready-a .conflicts_with_base)" = false ] || fail "ready-a alone merges cleanly"
[ "$(field ready-a '.conflicts_with|join(",")')" = ai/ready-b ] || fail "ready-a/ready-b pair conflict missed"
[ "$(field ready-b '.conflicts_with|join(",")')" = ai/ready-a ] || fail "pair conflict not reported on both sides"
[ "$(field ready-c '.conflicts_with|length')" = 0 ] || fail "ready-c conflicts with nothing"
# A branch that conflicts with its base is left out of the pair check.
[ "$(field vs-base '.conflicts_with|length')" = 0 ] || fail "vs-base must not be pair-checked"

# Stale copies: counted apart, left out of files, and the conflict check is
# made on the replay of the branch's own commits, not on a plain merge.
[ "$(field stale-r .commits)" = 1 ] || fail "stale-r should count 1 own commit"
[ "$(field stale-r .stale_commits)" = 1 ] || fail "stale-r should count 1 stale commit"
[ "$(field stale-r '.files|join(",")')" = new-r.txt ] || fail "stale-r files must be its own commit's only"
[ "$(field stale-r .conflicts_with_base)" = false ] || fail "stale-r's own commit applies cleanly on main"
[ "$(field stale-r '.conflicts_with|length')" = 0 ] || fail "stale-r pair check must use its replay"
[ "$(field fresh-f '.conflicts_with|length')" = 0 ] || fail "fresh-f pair check must use stale-r's replay"
[ "$(field ready-c .stale_commits)" = 0 ] || fail "a branch with no stale copy reports 0"

# Recorded base wins over the project's.
git -C "$REPO" config branch.ai/ready-c.aiBase ai/ready-a
[ "$(jq -r '.branches[]|select(.branch=="ai/ready-c")|.base' <<< "$("$HK" --json)")" = ai/ready-a ] \
    || fail "branch.<b>.aiBase not honoured"
git -C "$REPO" config --unset branch.ai/ready-c.aiBase

# ── 4. Repositories ────────────────────────────────────────────────────────
[ "$(jq '.repos|length' <<< "$out")" = 1 ] || fail "two projects on one repository must give one row"
[ "$(jq -r '.repos[0].branch' <<< "$out")" = main ] || fail "current branch wrong"
[ "$(jq -r '.repos[0].upstream' <<< "$out")" = null ] || fail "no upstream should be null"

# ── 5. Suggestions ─────────────────────────────────────────────────────────
sg() { jq -r --arg f "$1.md" ".suggestions[] | select(.file == \$f) | $2" <<< "$out"; }
[ "$(jq '.suggestions|length' <<< "$out")" = 7 ] || fail "expected 7 suggestions"
[ "$(sg follow-a .origin_branch_state)" = unmerged ] || fail "follow-a should wait on an unmerged branch"
[ "$(sg follow-a .origin_branch)" = ai/ready-a ] || fail "follow-a origin branch wrong"
[ "$(sg follow-m .origin_branch_state)" = merged ] || fail "follow-m origin should be merged"
[ "$(sg follow-g .origin_branch_state)" = deleted ] || fail "follow-g origin branch should be deleted"
[ "$(sg follow-s .origin_branch_state)" = shared ] || fail "follow-s origin is a shared project"
[ "$(sg follow-x .origin_branch_state)" = origin-missing ] || fail "follow-x origin not done yet"
[ "$(sg wait-w .same_slug_in)" = inbox ] || fail "same slug in inbox not flagged"
[ "$(sg follow-a .same_slug_in)" = null ] || fail "follow-a flagged as duplicate"
[ "$(sg hand .origin)" = null ] || fail "a suggestion with no Origin line must have no origin"
[ "$(sg follow-a .title)" = 'Title follow-a' ] || fail "title not read"
[ "$(sg follow-a .project)" = iso ] || fail "project not read"

# ── 6. review/ and inbox/ ──────────────────────────────────────────────────
[ "$(jq -r '.review[0].task' <<< "$out")" = 2026-12-01_rev-r ] || fail "review task missing"
[ "$(jq -r '.review[0].proposal' <<< "$out")" = true ] || fail "proposal not detected"
[ "$(jq -r '.review[0].retries' <<< "$out")" = 3 ] || fail "retries not read"
[ "$(jq '.inbox.count' <<< "$out")" = 3 ] || fail "inbox count wrong"
[ "$(jq -r '.inbox.blocked[0] | .task + " " + .depends_on + " " + .location' <<< "$out")" = '2026-12-02_dep-d rev-r review' ] \
    || fail "dead dependency not reported"
[ "$(jq '.inbox.preconditions|length' <<< "$out")" = 1 ] || fail "stale precondition marker must be ignored"
[ "$(jq -r '.inbox.preconditions[0].since' <<< "$out")" = '2026-12-03 10:00' ] || fail "precondition since wrong"

# ── 7. Text form carries the same facts ────────────────────────────────────
grep -q 'ai/ready-a -> main.*conflicts with ai/ready-b' "$tmp/text" || fail "text: pair conflict missing"
grep -q 'ai/vs-base -> main.*CONFLICTS with main: file.txt' "$tmp/text" || fail "text: base conflict missing"
grep -q 'ai/stale-r -> main  (1 commit, 1 files, 1 stale: rebase before merging)$' "$tmp/text" || fail "text: stale note missing"
grep -q 'ai/sibling  (checked out at ~/Projects/demo-sibling, keep)' "$tmp/text" || fail "text: sibling keep missing"
grep -q 'follow-a.md .*waits on ai/ready-a' "$tmp/text" || fail "text: waits-on missing"
grep -q "follow-x.md .*origin task missing" "$tmp/text" || fail "text: origin task location missing"
grep -q 'wait-w.md .*SAME SLUG IN inbox' "$tmp/text" || fail "text: duplicate missing"
grep -q 'rev-r .*proposal ready' "$tmp/text" || fail "text: proposal missing"

# ── 8. Bad argument ────────────────────────────────────────────────────────
rc=0; "$HK" --bogus >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail "unknown argument should exit 2, got $rc"

if [ "$FAILURES" -eq 0 ]; then
    echo "PASS: test_housekeep.sh"
else
    echo "$FAILURES failure(s)" >&2
    exit 1
fi
