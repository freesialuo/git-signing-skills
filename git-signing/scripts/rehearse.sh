#!/bin/bash
# rehearse.sh - run a real plan end to end in a disposable mirror of the
# repository, signed with a throwaway GPG key. The user's refs, worktrees,
# Git config and hardware key are never used, and nothing is pushed.
# Usage: bash rehearse.sh SIGN_WORKTREE PLAN_FILE     (POSIX or Windows paths)
set -euo pipefail
unset CDPATH

here=$(cd "$(dirname "${0//\\//}")" && pwd)
. "$here/sign-lib.sh"
[ $# -eq 2 ] || { echo "usage: bash rehearse.sh SIGN_WORKTREE PLAN_FILE" >&2; exit 2; }
plan=$(abs_file "$2") || die "cannot read plan $2"
wt=$(cd "$(posix_path "$1")" && pwd) || die "cannot enter worktree $1"
common=$(cd "$wt" && cd "$(git rev-parse --git-common-dir)" && pwd)
head=$(git -C "$(native_path "$wt")" rev-parse HEAD)

tmp=$(make_scratch_dir)
trap 'throwaway_cleanup "$tmp"' EXIT
throwaway_signing_env "$tmp" rehearsal

# All refs (branches, tags, remote-tracking) of the real repository; objects shared read-only.
git clone -q --mirror --shared "$(native_path "$common")" "$(native_path "$tmp/repo.git")"
git -C "$(native_path "$tmp/repo.git")" worktree add -q --detach "$(native_path "$tmp/wt")" "$head"

bash "$here/sign-plan.sh" -C "$tmp/wt" "$plan"
echo "--- second run (must sign nothing)"
bash "$here/sign-plan.sh" -C "$tmp/wt" "$plan" | tee "$tmp/second.out"
grep -q 'already signed' "$tmp/second.out" || die "the second run did not find every step signed"
echo "Rehearsal passed with a throwaway key; the real key was not used."
