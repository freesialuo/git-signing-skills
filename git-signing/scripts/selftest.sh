#!/bin/bash
# selftest.sh - exercise both entrypoints (sign-commit.sh and sign-plan.sh) plus
# rehearse.sh and file hygiene in throwaway repositories with a throwaway GPG
# key. Never touches the user's repositories, Git config, or keys.
# Runs printed hand-over commands in the platform's own terminal shell
# (PowerShell on Windows, zsh on macOS, bash on Linux), exactly as the user will.
# Usage: bash selftest.sh        (prints PASS/FAIL per check, exits 1 on failure)
set -euo pipefail
unset CDPATH

here=$(cd "$(dirname "${0//\\//}")" && pwd)
skill_root=$(cd "$here/.." && pwd)
. "$here/sign-lib.sh"
tmp=$(make_scratch_dir)
trap 'throwaway_cleanup "$tmp"' EXIT
throwaway_signing_env "$tmp" selftest

fails=0
pass() { echo "PASS $*"; }
fail() { echo "FAIL $*"; fails=$((fails + 1)); }
expect() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }

# ---- 0. skill hygiene (LF line endings, preflight key formats) ---------------
CR=$'\r'
cr_files=()
for f in "$here"/*.sh "$skill_root/SKILL.md" "$skill_root"/references/*.md; do
  [ -f "$f" ] || continue
  if LC_ALL=C grep -q "$CR" "$f"; then cr_files+=("$f"); fi
done
expect "all skill scripts and docs use LF line endings (no CR)" '[ ${#cr_files[@]} -eq 0 ]'

key_fpr=$(git config --global user.signingkey)
expect "sign_preflight accepts plain key fingerprint" 'sign_preflight'
git config --global user.signingkey "${key_fpr}!"
expect "sign_preflight accepts exact subkey syntax (trailing !)" 'sign_preflight'
git config --global user.signingkey "$key_fpr"

expect "hq ps escapes ASCII and Unicode curly single quotes" \
  '[ "$(hq ps "it'\''s ‘a’ ‚b‚ ‛c‛")" = "'\''it'\'''\''s ‘‘a’’ ‚‚b‚‚ ‛‛c‛‛'\''" ]'
if command -v ssh-keygen >/dev/null 2>&1; then
  git config --global gpg.format ssh
  git config --global --unset user.signingkey
  expect "sign_preflight refuses gpg.format=ssh without signingkey or defaultKeyCommand" '! (sign_preflight >/dev/null 2>&1)'
  git config --global user.signingkey "key::ssh-ed25519 AAAA"
  expect "sign_preflight refuses gpg.format=ssh without allowedSignersFile" '! (sign_preflight >/dev/null 2>&1)'
  touch "$tmp/allowed_signers"
  git config --global gpg.ssh.allowedSignersFile "$tmp/allowed_signers"
  expect "sign_preflight accepts gpg.format=ssh with signingkey and allowedSignersFile" 'sign_preflight'
  git config --global --unset gpg.format
  git config --global --unset gpg.ssh.allowedSignersFile
  git config --global user.signingkey "$key_fpr"
fi
# Enable log.showSignature=true globally so every test proves --no-show-signature safety.
git config --global log.showSignature true

# ==============================================================================
# PART A: sign-commit.sh (single commit in the user's checkout)
# ==============================================================================
sc() { bash "$here/sign-commit.sh" "$@" >"$tmp/out" 2>&1; }
sc_state() { echo "$(git rev-parse HEAD) $(git symbolic-ref -q HEAD) $(git write-tree)"; git status --porcelain; }
sc_field() { sed -n "s/^$1: *//p" "$tmp/out" | sed -n 1p; }

repo_a="$tmp/my repo"
git init -q "$repo_a"; cd "$repo_a"
mkdir -p docs/old; echo one >docs/old/a.md; echo readme >README.md
git add -A; git commit -q -m base; A_B0=$(git rev-parse HEAD)
git init -q --bare "$tmp/remote-a.git"; git remote add origin "$tmp/remote-a.git"

# A1. rename already staged with git mv, plus unstaged edit, plus tricky message
git mv docs/old 'docs/new dir'; echo more >>README.md; echo stray >untracked.txt
cat >"$tmp/msg 1.txt" <<'EOF'
docs: move `old` to "new dir" (root=/srv/app)!

/health
--opt=/x
It's a body with $HOME, a 'quote' and a trailing bang!
EOF
before=$(sc_state)
sc --predict -F "$tmp/msg 1.txt" --push origin -- 'docs/new dir' README.md && cp "$tmp/out" "$tmp/predict1.out" \
  && T1=$(sc_field Tree) && [ -n "$T1" ] && [ "$(sc_state)" = "$before" ] \
  && pass "[single] --predict prints the tree and changes nothing" || { fail "[single] --predict"; cat "$tmp/out"; }
expect "[single] --predict lists the rename and the edit only" \
  'grep -q "docs/{old => new dir}/a.md" "$tmp/predict1.out" && grep -q "README.md" "$tmp/predict1.out" && ! grep -q untracked "$tmp/predict1.out"'
expect "[single] --predict cleans up temporary sign-commit.index files" \
  '[ -z "$(find "$(posix_path "$(git rev-parse --absolute-git-dir)")" -maxdepth 1 -name "sign-commit.index*" -print)" ]'

sc -t "$(git rev-parse 'HEAD^{tree}')" -p "$A_B0" -F "$tmp/msg 1.txt" -- 'docs/new dir' README.md \
  && fail "[single] a wrong planned tree must stop" \
  || { [ "$(sc_state)" = "$before" ] && pass "[single] a wrong planned tree stops before staging" || fail "[single] wrong tree changed the checkout"; }

echo 0 >"$SIGN_COUNT"
(cd "$tmp" && FAIL_AT=1 run_handover "$tmp/predict1.out" sh >"$tmp/out" 2>&1) && fail "[single] signature failure must exit non-zero" \
  || pass "[single] signature failure exits non-zero"
expect "[single] after failure: no commit, files staged, re-run advised" \
  '[ "$(git rev-parse HEAD)" = "$A_B0" ] && [ "$(git write-tree)" = "$T1" ] && grep -q "Re-run the same command" "$tmp/out"'

(cd "$tmp" && run_handover "$tmp/predict1.out" >"$tmp/out" 2>&1) \
  && pass "[single] hand-over command runs in the native shell" || { fail "[single] hand-over"; cat "$tmp/predict1.out" "$tmp/out"; }
C1=$(git rev-parse HEAD)
expect "[single] commit is signed, with planned tree and parent" \
  '[ "$(git log --no-show-signature -1 --format=%G?)" = G ] && [ "$(git rev-parse "HEAD^{tree}")" = "$T1" ] && [ "$(git rev-parse HEAD^)" = "$A_B0" ]'
expect "[single] message matches file verbatim (paths, quotes, backticks, \$ and ! kept)" \
  '[ "$(git log --no-show-signature -1 --format=%B)" = "$(cat "$tmp/msg 1.txt")" ]'
expect "[single] output shows the G line and the tree" 'grep -q "^G .* docs: move" "$tmp/out" && grep -qx "$T1" "$tmp/out"'
expect "[single] --push pushed the branch" '[ "$(git ls-remote "$tmp/remote-a.git" refs/heads/main | cut -f1)" = "$C1" ]'
expect "[single] untracked file was left alone" '[ "$(git status --porcelain)" = "?? untracked.txt" ]'

(cd "$tmp" && run_handover "$tmp/predict1.out" sh >"$tmp/out" 2>&1) && grep -q 'Already signed' "$tmp/out" \
  && [ "$(git rev-parse HEAD)" = "$C1" ] && pass "[single] re-running after success signs nothing" || { fail "[single] idempotent"; cat "$tmp/out"; }

# A2. new branch, signature fails once, then resumes
echo two >>'docs/new dir/a.md'; printf 'config: tune\r\n' >"$tmp/msg2.txt"
sc --predict -b docs/tune -F "$tmp/msg2.txt" -- docs && cp "$tmp/out" "$tmp/predict2.out" && T2=$(sc_field Tree) \
  && grep -q 'docs/tune (new' "$tmp/out" && pass "[single] --predict with a new branch" || { fail "[single] --predict -b"; cat "$tmp/out"; }
echo 0 >"$SIGN_COUNT"
(cd "$tmp" && FAIL_AT=1 run_handover "$tmp/predict2.out" sh >"$tmp/out" 2>&1) || true
(cd "$tmp" && run_handover "$tmp/predict2.out" >"$tmp/out" 2>&1) || { fail "[single] resume on new branch"; cat "$tmp/out"; }
expect "[single] new branch holds signed commit; main did not move; nothing pushed" \
  '[ "$(git symbolic-ref --short HEAD)" = docs/tune ] && [ "$(git log --no-show-signature -1 --format=%G?)" = G ] &&
   [ "$(git rev-parse "HEAD^{tree}")" = "$T2" ] && [ "$(git rev-parse main)" = "$C1" ] &&
   [ -z "$(git ls-remote "$tmp/remote-a.git" refs/heads/docs/tune)" ]'

# A3. refusals
echo three >>README.md
before=$(sc_state)
sc --predict -F "$tmp/msg2.txt" -- no/such/path && fail "[single] missing pathspec must stop" \
  || pass "[single] a pathspec that matches nothing stops"
sc --predict -F "$tmp/msg2.txt" -- /README.md && fail "[single] leading / pathspec must stop" \
  || pass "[single] leading / pathspec stops"
printf 'inside repo\n' >"$repo_a/tmp-msg.txt"
sc --predict -F "$repo_a/tmp-msg.txt" -- README.md && fail "[single] message file inside repo must stop" \
  || pass "[single] message file inside repo stops"
rm -f "$repo_a/tmp-msg.txt"
sc --predict -F "$tmp/msg2.txt" -- docs && fail "[single] nothing to commit must stop" || pass "[single] nothing to commit stops"
sc --predict -F "$tmp/msg2.txt" --push nowhere -- docs && fail "[single] unknown remote must stop" || pass "[single] unknown remote stops"
sc --predict -b main -F "$tmp/msg2.txt" -- README.md && fail "[single] existing branch must stop" || pass "[single] existing branch name stops"
sc -t "$T2" -p "$A_B0" -F "$tmp/msg2.txt" -- README.md && fail "[single] moved HEAD must stop" || pass "[single] moved HEAD stops"
git checkout -q --detach
sc --predict -F "$tmp/msg2.txt" -- README.md && fail "[single] detached HEAD must stop" || pass "[single] detached HEAD without -b stops"
sc --predict -C "$repo_a/.git" -F "$tmp/msg2.txt" -- README.md && fail "[single] .git dir must stop" \
  || { grep -q "not a Git worktree" "$tmp/out" && pass "[single] refuses .git directory as worktree" || fail "[single] .git error message"; }
git switch -q docs/tune
expect "[single] refusals changed nothing" '[ "$(sc_state)" = "$before" ]'

# A4. unborn repository (first commit, no .git/index yet, with -b NEW_BRANCH)
repo_u="$tmp/unborn"
git init -q "$repo_u"; cd "$repo_u"
echo hello >README.md
printf 'chore: initial commit\n' >"$tmp/msg-unborn.txt"
sc --predict -b init/first -F "$tmp/msg-unborn.txt" -- README.md && cp "$tmp/out" "$tmp/predict-unborn.out" \
  && grep -q 'Parent:  none (first commit)' "$tmp/out" \
  && (cd "$tmp" && CDPATH=".:/tmp" run_handover "$tmp/predict-unborn.out" >"$tmp/out" 2>&1) \
  && [ "$(git symbolic-ref --short HEAD)" = init/first ] \
  && [ "$(git log --no-show-signature -1 --format=%G?)" = G ] \
  && [ -z "$(git log --no-show-signature -1 --format=%P)" ] \
  && pass "[single] unborn repository first commit with -b signs cleanly (and tolerates CDPATH)" \
  || { fail "[single] unborn repository -b"; cat "$tmp/out"; }
cd "$repo_a"

# A5. probe
snap=$(git for-each-ref)
sc --probe && grep -q 'Probe passed' "$tmp/out" && [ "$(git for-each-ref)" = "$snap" ] \
  && pass "[single] --probe signs once and changes no ref" || { fail "[single] --probe"; cat "$tmp/out"; }
echo 0 >"$SIGN_COUNT"
FAIL_AT=1 sc --probe && fail "[single] --probe must fail when signature fails" \
  || pass "[single] --probe fails when signature fails"

# ==============================================================================
# PART B: sign-plan.sh + rehearse.sh (multi-commit plan in detached worktree)
# ==============================================================================
git init -q "$tmp/repo-b"; cd "$tmp/repo-b"
echo base >a.txt; git add a.txt; git commit -q -m base; B0=$(git rev-parse HEAD)
git switch -q -c feat/a; echo a1 >a.txt; git commit -qam a1; A1=$(git rev-parse HEAD)
git switch -q -c feat/b "$B0"; echo b1 >a.txt; echo b >b.txt; git add -A; git commit -qm b1; B1=$(git rev-parse HEAD)
git switch -q main
git init -q --bare "$tmp/remote-b.git"; git remote add origin "$tmp/remote-b.git"

# Build tested trees as dry-* tags in a detached scratch worktree
git worktree add -q --detach "$tmp/wt" "$B0"; cd "$tmp/wt"
git checkout -q --detach "$A1"; echo a2 >a.txt; git commit -qam 'dry 1'; git tag dry-1
git checkout -q --detach "$B1"; git merge -q --no-commit --no-ff dry-1 >/dev/null 2>&1 || true
echo resolved >a.txt; git add a.txt; git commit -qm 'dry 2'; git tag dry-2
echo b2 >b.txt; git commit -qam 'dry 3'; git tag dry-3
echo c >c.txt; git add c.txt; git commit -qm 'dry 4'; git tag dry-4
git checkout -q --detach "$B0"

# Plan with UTF-8 BOM, CRLF line ends, and MSYS2-sensitive tokens (root=/srv/app, /health, --opt=/x)
T=$'\t'
{
  printf '\xef\xbb\xbf'
  printf '%s\r\n' "# branch${T}first parent${T}merge parent${T}tree${T}subject${T}body" \
    "feat/a${T}$A1${T}-${T}dry-1${T}fix: root=/srv/app${T}/health${T}--opt=/x" \
    "feat/b${T}$B1${T}@1${T}dry-2${T}Merge branch 'feat/a' into feat/b${T}Resolve a.txt." \
    "feat/b${T}@2${T}-${T}dry-3${T}fix: b2" \
    "feat/c${T}@3${T}-${T}dry-4${T}feat: c${T}First paragraph.${T}Second \`paragraph\` \"quoted\"!"
} >"$tmp/plan.tsv"
sp() { bash "$here/sign-plan.sh" "$@" "$tmp/plan.tsv" >"$tmp/out" 2>&1; }
refs() { git for-each-ref --format='%(refname) %(objectname)' refs/heads; }

before=$(refs)
sp --check && grep -q '4 signature(s) needed' "$tmp/out" && [ "$(refs)" = "$before" ] \
  && pass "[plan] --check counts 4 pending and changes nothing" || { fail "[plan] --check"; cat "$tmp/out"; }

# Probe
bash "$here/sign-plan.sh" --probe >"$tmp/out" 2>&1 && grep -q 'Probe passed' "$tmp/out" && [ "$(refs)" = "$before" ] \
  && pass "[plan] --probe signs once and changes no ref" || { fail "[plan] --probe"; cat "$tmp/out"; }
echo 0 >"$SIGN_COUNT"
FAIL_AT=1 bash "$here/sign-plan.sh" --probe >"$tmp/out" 2>&1 && fail "[plan] --probe must fail when signature fails" \
  || pass "[plan] --probe fails when signature fails"

# Rehearsal in disposable mirror (must pass and leave real refs untouched)
(unset FAIL_AT; bash "$here/rehearse.sh" "$tmp/wt" "$tmp/plan.tsv") >"$tmp/rehearse.out" 2>&1 \
  && grep -q 'Rehearsal passed' "$tmp/rehearse.out" && [ "$(refs)" = "$before" ] \
  && pass "[plan] rehearse.sh passes in disposable mirror without touching real refs" \
  || { fail "[plan] rehearse.sh"; cat "$tmp/rehearse.out"; }

# Failure at step 2, then resume through hand-over command in native shell
echo 0 >"$SIGN_COUNT"
FAIL_AT=2 sp && fail "[plan] signature failure must exit non-zero" || pass "[plan] signature failure exits non-zero"
expect "[plan] step 1 kept after failure" '[ "$(git rev-parse feat/a^{tree})" = "$(git rev-parse dry-1^{tree})" ]'
expect "[plan] feat/b untouched after failure" '[ "$(git rev-parse feat/b)" = "$B1" ]'
expect "[plan] failed step left its tree staged" '[ "$(git write-tree)" = "$(git rev-parse dry-2^{tree})" ]'
expect "[plan] failure message says re-run" 'grep -q "Re-run the same command" "$tmp/out"'

bash "$here/sign-plan.sh" --check -C "$tmp/wt" "$tmp/plan.tsv" >"$tmp/check.out" 2>&1 || true
(cd "$tmp" && run_handover "$tmp/check.out" >"$tmp/out" 2>&1) \
  && grep -q 'done     feat/a' "$tmp/out" && grep -q '3 new signature' "$tmp/out" \
  && pass "[plan] hand-over command resumes in native shell: 1 skipped, 3 signed" \
  || { fail "[plan] hand-over resume"; cat "$tmp/check.out" "$tmp/out"; }

ok=1
for p in feat/a:dry-1 feat/b:dry-3 feat/c:dry-4; do
  b=${p%%:*}; t=${p##*:}
  [ "$(git rev-parse "$b^{tree}")" = "$(git rev-parse "$t^{tree}")" ] || ok=0
done
for c in $(git rev-list "$B0..feat/c" "^$A1" "^$B1"); do [ "$(git log --no-show-signature -1 --format=%G? "$c")" = G ] || ok=0; done
[ "$(git log --no-show-signature -1 --format=%P feat/b^)" = "$B1 $(git rev-parse feat/a)" ] || ok=0
[ "$(git rev-parse feat/c^)" = "$(git rev-parse feat/b)" ] || ok=0
expect "[plan] trees, parents and signatures match plan" '[ $ok = 1 ]'
expect "[plan] MSYS2-sensitive message preserved verbatim (root=/srv/app, /health, --opt=/x)" \
  '[ "$(git log --no-show-signature -1 --format=%B feat/a)" = "fix: root=/srv/app

/health

--opt=/x" ]'
expect "[plan] multi-paragraph message exact (no CR, quotes and backticks kept)" \
  '[ "$(git log --no-show-signature -1 --format=%B feat/c)" = "feat: c

First paragraph.

Second \`paragraph\` \"quoted\"!" ]'

sp && grep -q 'already signed' "$tmp/out" && pass "[plan] another run signs nothing" || { fail "[plan] idempotent"; cat "$tmp/out"; }

if is_windows; then
  (cd "$tmp" && run_handover "$tmp/check.out" sh >"$tmp/out" 2>&1) && grep -q 'already signed' "$tmp/out" \
    && pass "[plan] hand-over command also runs from Git Bash" || { fail "[plan] Git Bash hand-over"; cat "$tmp/out"; }
fi

# Push: only on request, plain, repeatable
sp --check --push origin && grep -q -- '--push origin' "$tmp/out" && [ -z "$(git ls-remote "$tmp/remote-b.git")" ] \
  && pass "[plan] --check --push prints push hand-over and pushes nothing" || { fail "[plan] --check --push"; cat "$tmp/out"; }
sp --push origin && ok=1 || ok=0
for b in feat/a feat/b feat/c; do
  [ "$(git ls-remote "$tmp/remote-b.git" "refs/heads/$b" | cut -f1)" = "$(git rev-parse "$b")" ] || ok=0
done
expect "[plan] --push pushes every plan branch once all steps are signed" '[ $ok = 1 ]'
sp --push nowhere && fail "[plan] --push to unknown remote must stop" || pass "[plan] --push to unknown remote stops"

# Later user commit on top of a signed step is tolerated
(cd "$tmp/repo-b" && git switch -q feat/c && echo more >>c.txt && git add c.txt && git -c commit.gpgsign=false commit -qm later && git switch -q main)
sp && grep -q 'already signed' "$tmp/out" && pass "[plan] user commit on top is tolerated" || { fail "[plan] commit on top"; cat "$tmp/out"; }

# Refusals
refuse() {
  local name=$1 line=$2
  printf '%s\n' "$line" >"$tmp/p2.tsv"
  local snap; snap=$(refs)
  if bash "$here/sign-plan.sh" "$tmp/p2.tsv" >"$tmp/out" 2>&1; then fail "[plan] $name (ran)"; cat "$tmp/out"
  elif [ "$(refs)" != "$snap" ]; then fail "[plan] $name (refs changed)"
  else pass "[plan] $name"; fi
}
git branch feat/d "$A1"
refuse "refuses branch at unexpected commit" "feat/d${T}$B0${T}-${T}dry-1${T}x"
git -C "$tmp/repo-b" worktree add -q -b feat/e "$tmp/wt-e" "$B0"
refuse "refuses branch checked out in another worktree" "feat/e${T}$B0${T}-${T}dry-1${T}x"
# Also check --check catches a branch checked out elsewhere even when its first parent is @1 pending
{
  printf '%s\n' "feat/i${T}$B0${T}-${T}dry-1${T}first"
  printf '%s\n' "feat/e${T}@1${T}-${T}dry-3${T}second"
} >"$tmp/p-pending-wt.tsv"
if bash "$here/sign-plan.sh" --check "$tmp/p-pending-wt.tsv" >"$tmp/out" 2>&1; then
  fail "[plan] --check must refuse @1 branch checked out in another worktree"
else
  pass "[plan] --check refuses @1 branch checked out in another worktree"
fi
refuse "refuses empty required field (consecutive TABs)" "feat/i${T}$B0${T}-${T}dry-1${T}${T}body"
refuse "refuses option-like FIRST_PARENT starting with -" "feat/i${T}--bad${T}-${T}dry-1${T}x"
refuse "refuses option-like MERGE_PARENT starting with -" "feat/i${T}$B0${T}--bad${T}dry-1${T}x"
refuse "refuses option-like TREE starting with -" "feat/i${T}$B0${T}-${T}--bad${T}x"
refuse "refuses merge parent already merged" "feat/f${T}$A1${T}$B0${T}dry-1${T}x"
refuse "refuses step whose tree equals parent" "feat/f${T}dry-1${T}-${T}dry-1${T}x"
echo stray >a.txt; git add a.txt
refuse "refuses staged changes no step produced" "feat/g${T}$B0${T}-${T}dry-1${T}x"
git reset -q --hard
(cd "$tmp/repo-b" && printf 'feat/h\t%s\t-\tdry-1\tx\n' "$B0" >"$tmp/p3.tsv" &&
  if bash "$here/sign-plan.sh" "$tmp/p3.tsv" >"$tmp/out" 2>&1; then exit 1; fi) \
  && pass "[plan] refuses worktree with branch checked out" || fail "[plan] attached HEAD"
bash "$here/sign-plan.sh" -C "$tmp/repo-b/.git" "$tmp/p3.tsv" >"$tmp/out" 2>&1 \
  && fail "[plan] .git dir must stop" \
  || { grep -q "not a Git worktree" "$tmp/out" && pass "[plan] refuses .git directory as worktree" || fail "[plan] .git error message"; }

echo
[ $fails = 0 ] && echo "selftest: all checks passed" || { echo "selftest: $fails check(s) failed"; exit 1; }
