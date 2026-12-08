#!/bin/bash
# sign-commit.sh - stage the given pathspecs and make ONE signed commit in the
# user's own checkout, only if the result is exactly the tree that was planned.
#
# Usage:
#   bash sign-commit.sh --predict [-C REPO] [-b NEW_BRANCH] -F MSG_FILE [--push REMOTE] -- PATHSPEC...
#   bash sign-commit.sh [-C REPO] [-b NEW_BRANCH] -t TREE [-p PARENT] -F MSG_FILE [--push REMOTE] -- PATHSPEC...
#   bash sign-commit.sh --probe [-C REPO]
#
#   --predict       run the same `git add -A -- PATHSPEC...` on a copy of the
#                   real index; print the diffstat, the tree and the hand-over
#                   command. Changes no ref, index or working file.
#   -t TREE         the planned tree. Anything else stops before staging.
#   -p PARENT       the planned parent. HEAD anywhere else stops before staging.
#   -b NEW_BRANCH   commit on a new branch created from HEAD.
#   -F MSG_FILE     the commit message, read from a file so that no shell
#                   ever interprets quotes, backticks, !, $, or #.
#   --accept CODES  accepted %G? signature codes (default: $SIGN_ACCEPT, else G).
#   --push REMOTE   after the commit is signed and verified, push the branch
#                   to REMOTE with a plain push (never forced).
#   --probe         make one real signature on a throwaway commit object, to
#                   prove PIN entry and touch work; change no ref.
# Paths may be POSIX or Windows style (C:/... or C:\...).
# Pass repo-relative pathspecs after -- (never starting with /).
#
# Safe to re-run: after a PIN or touch timeout the files stay staged and the
# same command commits them; after a failed push it only pushes.

set -euo pipefail
unset CDPATH
here=$(cd "$(dirname "${0//\\//}")" && pwd)
. "$here/sign-lib.sh"

usage() {
  sed -n '6,8p' "$here/sign-commit.sh" | sed 's/^# *//' >&2
  exit 2
}

predict=0; probe=0; repo=.; newb=; want_tree=; want_parent=; msgfile=; push=
SIGN_ACCEPT=${SIGN_ACCEPT:-G}
while [ $# -gt 0 ]; do
  case $1 in
    --predict) predict=1 ;;
    --probe) probe=1 ;;
    -C) [ $# -ge 2 ] || usage; repo=$2; shift ;;
    -b) [ $# -ge 2 ] || usage; newb=$2; shift ;;
    -t) [ $# -ge 2 ] || usage; want_tree=$2; shift ;;
    -p) [ $# -ge 2 ] || usage; want_parent=$2; shift ;;
    -F) [ $# -ge 2 ] || usage; msgfile=$2; shift ;;
    --accept) [ $# -ge 2 ] || usage; SIGN_ACCEPT=$2; shift ;;
    --push) [ $# -ge 2 ] || usage; push=$2; shift ;;
    --) shift; break ;;
    *) usage ;;
  esac
  shift
done

msg=
if [ $probe = 0 ]; then
  [ $# -ge 1 ] || die "give at least one pathspec after --"
  for p in "$@"; do
    case $p in /*) die "pathspec '$p' starts with '/'; use repo-relative pathspecs" ;; esac
  done
  [ -n "$msgfile" ] || usage
  msg=$(abs_file "$msgfile") || die "cannot read message file $msgfile"
  [ -s "$msg" ] || die "message file $msgfile is empty"
  [ $predict = 1 ] || [ -n "$want_tree" ] || usage
fi

cd "$(posix_path "$repo")" || die "cannot enter $repo"
[ "$(git rev-parse --is-inside-work-tree 2>/dev/null || true)" = true ] || die "$(pwd) is not a Git worktree"
repo=$(pwd)

if [ $probe = 1 ]; then sign_probe; exit 0; fi

wt_root=$(canon_dir "$(git rev-parse --show-toplevel)")
msg_dir=$(canon_dir "$(dirname "$msg")")
wt_cmp=$wt_root; msg_cmp=$msg_dir
if [ "$(git config --bool core.ignorecase 2>/dev/null || echo false)" = true ]; then
  wt_cmp=$(printf '%s\n' "$wt_root" | tr '[:upper:]' '[:lower:]')
  msg_cmp=$(printf '%s\n' "$msg_dir" | tr '[:upper:]' '[:lower:]')
fi
case "$msg_cmp/" in
  "$wt_cmp/"*) die "message file $msgfile is inside the repository working tree; place it in a temporary directory outside the repository" ;;
esac

# ---- where we are ------------------------------------------------------------
head=$(git rev-parse -q --verify HEAD || true)
cur=$(git symbolic-ref -q --short HEAD || true)
subject=$(sed -n '/[^[:space:]]/{p;q;}' "$msg")
subject=${subject%$'\r'}
if [ -n "$newb" ]; then
  git check-ref-format --branch "$newb" >/dev/null 2>&1 || die "bad branch name $newb"
  branch=$newb
else
  [ -n "$cur" ] || die "HEAD is detached; pass -b NEW_BRANCH"
  branch=$cur
fi
[ -z "$push" ] || git remote get-url "$push" >/dev/null 2>&1 || die "no remote named $push"

push_branch() {
  echo "Pushing $branch to $push (plain push, never forced)."
  git push -u "$push" "refs/heads/$branch:refs/heads/$branch" ||
    die "the push failed. The signed commit is kept; re-run the same command to retry the push"
}

report() {       # the two lines the hand-over text promises
  git log --no-show-signature -1 --format='%G? %h %s' HEAD
  git rev-parse 'HEAD^{tree}'
}

# ---- already done? (re-run after success, for example to retry a push) -------
if [ $predict = 0 ] && [ -n "$head" ] && [ "$cur" = "$branch" ] &&
   [ "$(git rev-parse 'HEAD^{tree}')" = "$want_tree" ] &&
   [ "$(git log --no-show-signature -1 --format=%P HEAD)" = "$want_parent" ] && sig_ok HEAD; then
  echo "Already signed; nothing to sign."
  report
  if [ -n "$push" ]; then push_branch; fi
  exit 0
fi

# ---- preconditions -----------------------------------------------------------
for op in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD rebase-merge rebase-apply; do
  [ ! -e "$(git rev-parse --git-path "$op")" ] ||
    die "a merge, rebase or cherry-pick is in progress in $repo"
done
if [ -n "$newb" ] && [ "$cur" != "$newb" ] && git rev-parse -q --verify "refs/heads/$newb" >/dev/null; then
  die "branch $newb already exists"
fi
if [ -n "$want_parent" ] && [ "$head" != "$want_parent" ]; then
  die "HEAD is at ${head:0:12}, not the planned parent ${want_parent:0:12}"
fi

# ---- predict: the exact git add, on a copy of the real index -----------------
# The copy lives beside the real index (absolute path), so a split index still
# resolves and -C may point at a subdirectory. It is cleaned up on exit.
gitdir=$(posix_path "$(git rev-parse --absolute-git-dir)")
real_index="$gitdir/index"
copy_index=$(mktemp "$gitdir/sign-commit.index.XXXXXX")
trap 'rm -f "${copy_index:-}"' EXIT
if [ -f "$real_index" ]; then cp "$real_index" "$copy_index"; else rm -f "$copy_index"; fi
copy_index_native=$(native_path "$copy_index")
GIT_INDEX_FILE="$copy_index_native" MSYS2_ARG_CONV_EXCL='*' git add -A -- "$@" ||
  die "git add failed for these pathspecs (one of them matches nothing?)"
tree=$(GIT_INDEX_FILE="$copy_index_native" git write-tree)
if [ -n "$head" ]; then base=$head; else base=$(git mktree </dev/null); fi
[ "$tree" != "$(git rev-parse "$base^{tree}")" ] || die "these pathspecs add no change; there is nothing to commit"

sign_preflight

if [ $predict = 1 ]; then
  GIT_INDEX_FILE="$copy_index_native" git diff --cached --stat -M "$base"
  echo "Tree:    $tree"
  echo "Parent:  ${head:-none (first commit)}"
  if [ "$cur" = "$branch" ]; then echo "Branch:  $branch"; else echo "Branch:  $branch (new, from ${cur:-detached HEAD})"; fi
  echo "Subject: $subject"
  [ -z "$push" ] || echo "After signing, $branch would be pushed to $push (plain push)."
  set -- -- "$@"
  [ -z "$push" ] || set -- --push "$push" "$@"
  [ "$SIGN_ACCEPT" = G ] || set -- --accept "$SIGN_ACCEPT" "$@"
  set -- -F "$(native_path "$msg")" "$@"
  [ -z "$head" ] || set -- -p "$head" "$@"
  set -- -t "$tree" "$@"
  [ -z "$newb" ] || set -- -b "$newb" "$@"
  print_handover "$here/sign-commit.sh" -C "$(native_path "$repo")" "$@"
  echo "--predict: nothing was changed."
  exit 0
fi

[ "$tree" = "$want_tree" ] ||
  die "staging these pathspecs now gives tree $tree, not the planned $want_tree. Nothing was staged or committed"

# ---- stage, sign, verify -----------------------------------------------------
sign_tty
MSYS2_ARG_CONV_EXCL='*' git add -A -- "$@"
[ "$(git write-tree)" = "$want_tree" ] || die "the index changed while staging; nothing was committed"
if [ "$cur" != "$branch" ]; then
  if [ -n "$head" ]; then git switch -q -c "$branch"; else git symbolic-ref HEAD "refs/heads/$branch"; fi
fi

echo "Signing 1 commit on $branch: $subject  (touch the key when it blinks)"
if ! MSYS2_ARG_CONV_EXCL='*' git commit -q -S -F "$(native_path "$msg")"; then
  echo "Stop: the commit was not made: a PIN or touch timeout, a missing card, or a commit" >&2
  echo "hook that rejected it. Your files stay staged. Re-run the same command to try again." >&2
  exit 1
fi
[ "$(git rev-parse 'HEAD^{tree}')" = "$want_tree" ] ||
  die "the commit was made, but its tree differs from the planned one (a hook changed it?). Not pushed"
[ "$(git log --no-show-signature -1 --format=%P HEAD)" = "$head" ] || die "the commit was made, but with unexpected parents. Not pushed"
sig_ok HEAD || die "the commit was made, but its signature status $(sig_code HEAD) is not in '$SIGN_ACCEPT'. Not pushed"
report
if [ -n "$push" ]; then push_branch; else echo "Nothing was pushed."; fi
