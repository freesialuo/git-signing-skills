#!/bin/bash
# sign-plan.sh - create a planned sequence of signed commits from pre-built,
# already-tested trees, one signature (PIN / hardware-key touch) per step.
#
# Usage: bash sign-plan.sh [--check] [-C WORKTREE] [--accept CODES] [--push REMOTE] PLAN_FILE
#        bash sign-plan.sh --probe [-C WORKTREE]
#   -C WORKTREE     the dedicated worktree on a detached HEAD to work in
#                   (default: $SIGN_WORKTREE, else the current directory).
#   --check         validate every step, print what would be signed and the
#                   hand-over command; change nothing.
#   --probe         make one real signature on a throwaway commit object, to
#                   prove PIN entry and touch work; change no ref.
#   --accept CODES  accepted %G? signature codes (default: $SIGN_ACCEPT, else G).
#   --push REMOTE   after every step is signed and verified, push each plan
#                   branch to REMOTE with a plain push (never forced).
# Paths may be POSIX or Windows style (C:/... or C:\...).
#
# PLAN_FILE: one step per line, fields separated by TABs; blank lines and
# lines starting with # are ignored; LF or CRLF line ends.
#   BRANCH  FIRST_PARENT  MERGE_PARENT  TREE  SUBJECT  [BODY...]
#   FIRST_PARENT, MERGE_PARENT: full SHA, tag, or @N (the commit step N made).
#   MERGE_PARENT '-' means an ordinary (non-merge) commit.
#   TREE: anything that resolves to a tree, usually a scratch tag (dry-3).
#   Each BODY field becomes one paragraph of the message.
#
# Safe to re-run: a step whose commit is already on BRANCH (same tree, same
# parents, accepted signature) is skipped. A branch is moved only after its
# new commit is signed, and only by compare-and-swap from the state that was
# checked.

set -euo pipefail
unset CDPATH
here=$(cd "$(dirname "${0//\\//}")" && pwd)
. "$here/sign-lib.sh"

usage() {
  echo "usage: bash sign-plan.sh [--check] [-C WORKTREE] [--accept CODES] [--push REMOTE] PLAN_FILE" >&2
  echo "       bash sign-plan.sh --probe [-C WORKTREE]" >&2
  exit 2
}

check=0; probe=0; push=
wt=${SIGN_WORKTREE:-.}
SIGN_ACCEPT=${SIGN_ACCEPT:-G}
while [ $# -gt 0 ]; do
  case $1 in
    --check) check=1 ;;
    --probe) probe=1 ;;
    -C|--worktree) [ $# -ge 2 ] || usage; wt=$2; shift ;;
    --accept) [ $# -ge 2 ] || usage; SIGN_ACCEPT=$2; shift ;;
    --push) [ $# -ge 2 ] || usage; push=$2; shift ;;
    --) shift; break ;;
    -*) usage ;;
    *) break ;;
  esac
  shift
done

plan=
if [ $probe = 0 ]; then
  [ $# -eq 1 ] || usage
  plan=$(abs_file "$1") || die "cannot read plan $1"
fi

cd "$(posix_path "$wt")" || die "cannot enter worktree $wt"
[ "$(git rev-parse --is-inside-work-tree 2>/dev/null || true)" = true ] || die "$(pwd) is not a Git worktree"
wt=$(pwd)

if [ $probe = 1 ]; then sign_probe; exit 0; fi
[ -z "$push" ] || git remote get-url "$push" >/dev/null 2>&1 || die "no remote named $push"

# ---- parse -------------------------------------------------------------------
S_BRANCH=(); S_FP=(); S_MP=(); S_TREE=(); S_MSG=()   # S_MSG: subject<US>body<US>...
total=0
US=$'\037'
first=1
while IFS= read -r line || [ -n "$line" ]; do
  if [ $first = 1 ]; then line=${line#$'\xef\xbb\xbf'}; first=0; fi   # UTF-8 BOM
  line=${line%$'\r'}                                                  # CRLF
  case $line in ''|'#'*) continue ;; esac
  f=(); rest=$line
  while :; do
    case $rest in
      *$'\t'*) f+=("${rest%%$'\t'*}"); rest=${rest#*$'\t'} ;;
      *) f+=("$rest"); break ;;
    esac
  done
  [ "${#f[@]}" -ge 5 ] || die "plan line needs 5+ TAB-separated fields: $line"
  [ -n "${f[0]}" ] && [ -n "${f[1]}" ] && [ -n "${f[2]}" ] && [ -n "${f[3]}" ] && [ -n "${f[4]}" ] ||
    die "step $((total + 1)): empty required field in plan line: $line"
  case ${f[1]} in -*) die "step $((total + 1)): invalid FIRST_PARENT '${f[1]}'" ;; esac
  case ${f[2]} in -) ;; -*) die "step $((total + 1)): invalid MERGE_PARENT '${f[2]}'" ;; esac
  case ${f[3]} in -*) die "step $((total + 1)): invalid TREE '${f[3]}'" ;; esac
  total=$((total + 1))
  S_BRANCH[total]=${f[0]}; S_FP[total]=${f[1]}; S_MP[total]=${f[2]}; S_TREE[total]=${f[3]}
  msg=${f[4]}; i=5
  while [ $i -lt ${#f[@]} ]; do msg=$msg$US${f[i]}; i=$((i + 1)); done
  S_MSG[total]=$msg
  git check-ref-format --branch "${f[0]}" >/dev/null 2>&1 || die "step $total: bad branch name ${f[0]}"
done <"$plan"
[ $total -gt 0 ] || die "plan has no steps"

# ---- helpers -----------------------------------------------------------------
RESULT=()        # RESULT[n] = commit made (or found) by step n; empty = pending
TREEID=()        # TREEID[n] = resolved tree of step n
PENDING_MARK=pending

resolve() {      # resolve SPEC STEP -> commit SHA, or 'pending'
  case $1 in
    @*)
      local i=${1#@}
      [[ $i =~ ^[0-9]+$ ]] && [ "$i" -ge 1 ] && [ "$i" -lt "$2" ] || die "step $2: $1 is not an earlier step"
      if [ -n "${RESULT[i]:-}" ]; then echo "${RESULT[i]}"; else echo $PENDING_MARK; fi ;;
    *) git rev-parse --verify -q "$1^{commit}" || die "step $2: $1 is not a commit" ;;
  esac
}

parent_tree() {  # SPEC -> the tree that first parent will have
  case $1 in
    @*) echo "${TREEID[${1#@}]}" ;;
    *) git rev-parse --verify -q "$1^{tree}" ;;
  esac
}

find_done() {    # find_done BRANCH WANT_PARENTS TREE FIRST_PARENT -> commit or nothing
  local c t p found=
  git rev-parse --verify -q "refs/heads/$1" >/dev/null || return 0
  git log --no-show-signature --first-parent --format='%H %T %P' "$4..refs/heads/$1" |
  while read -r c t p; do
    if [ -z "$found" ] && [ "$t" = "$3" ] && [ "$p" = "$2" ] && sig_ok "$c"; then
      found=$c; echo "$c"
    fi
  done
}

checked_out_elsewhere() {   # branch checked out in any worktree?
  git worktree list --porcelain | grep -Fqx "branch refs/heads/$1"
}

branch_precheck() {         # BRANCH FIRST_PARENT STEP -> prints current tip ('' if absent)
  local cur
  cur=$(git rev-parse --verify -q "refs/heads/$1" || true)
  if [ -n "$cur" ] && [ "$cur" != "$2" ] && ! git merge-base --is-ancestor "$cur" "$2"; then
    die "step $3: branch $1 is at ${cur:0:12}, which is neither ${2:0:12} nor an ancestor of it"
  fi
  if checked_out_elsewhere "$1"; then die "step $3: branch $1 is checked out in another worktree"; fi
  echo "$cur"
}

push_branches() {           # plain push of every plan branch, in plan order
  local n=1 b seen='|'
  while [ $n -le $total ]; do
    b=${S_BRANCH[n]}; n=$((n + 1))
    case $seen in *"|$b|"*) continue ;; esac
    seen="$seen$b|"
    echo "Pushing $b to $push (plain push, never forced)."
    git push "$push" "refs/heads/$b:refs/heads/$b" ||
      die "push of $b failed. The signed commits are kept; re-run the same command to retry"
  done
  echo "Pushed every plan branch to $push."
}

# ---- worktree guard ----------------------------------------------------------
if git symbolic-ref -q HEAD >/dev/null; then
  die "$wt has a branch checked out; use a dedicated worktree on a detached HEAD"
fi
[ -z "$(git ls-files --others --exclude-standard)" ] || die "untracked files in $wt"
if ! git diff --quiet || ! git diff --cached --quiet; then
  # Allowed only as the leftover of a step whose signature failed: the index
  # holds exactly one of the planned trees and the worktree matches it.
  git diff --quiet || die "unstaged changes in $wt"
  idx=$(git write-tree); ok=0; i=1
  while [ $i -le $total ]; do
    [ "$(git rev-parse --verify -q "${S_TREE[i]}^{tree}" || true)" = "$idx" ] && ok=1
    i=$((i + 1))
  done
  [ $ok = 1 ] || die "staged changes in $wt that no plan step produced"
  echo "Found the staged tree of an unfinished step; it will be rebuilt."
fi

# ---- pass 1: resolve and validate everything ---------------------------------
pending=0; seen='|'
n=1
while [ $n -le $total ]; do
  b=${S_BRANCH[n]}
  fp=$(resolve "${S_FP[n]}" $n)
  mp=; [ "${S_MP[n]}" = - ] || mp=$(resolve "${S_MP[n]}" $n)
  tree=$(git rev-parse --verify -q "${S_TREE[n]}^{tree}") || die "step $n: ${S_TREE[n]} is not a tree"
  TREEID[n]=$tree
  subject=${S_MSG[n]%%"$US"*}
  if [ -z "$mp" ] && [ "$(parent_tree "${S_FP[n]}")" = "$tree" ]; then
    die "step $n: ${S_TREE[n]} is the same tree as its parent; there is nothing to commit"
  fi
  done_c=
  if [ "$fp" != $PENDING_MARK ] && [ "$mp" != $PENDING_MARK ]; then
    done_c=$(find_done "$b" "$fp${mp:+ $mp}" "$tree" "$fp")
  fi
  if [ -n "$done_c" ]; then
    RESULT[n]=$done_c
    echo "[$n/$total] done     $b  ${done_c:0:12}  $subject"
  else
    pending=$((pending + 1))
    case $seen in *"|$b|"*) ;; *)
      # Fail before any touch if a target branch is checked out elsewhere, and
      # verify its tip whenever the first parent is already known.
      if checked_out_elsewhere "$b"; then die "step $n: branch $b is checked out in another worktree"; fi
      [ "$fp" = $PENDING_MARK ] || branch_precheck "$b" "$fp" $n >/dev/null
      seen="$seen$b|" ;;
    esac
    if [ -n "$mp" ] && [ "$mp" != $PENDING_MARK ] && [ "$fp" != $PENDING_MARK ] &&
       git merge-base --is-ancestor "$mp" "$fp"; then
      die "step $n: ${S_MP[n]} is already merged into ${S_FP[n]}"
    fi
    echo "[$n/$total] to sign  $b  $subject"
  fi
  n=$((n + 1))
done

if [ $pending -eq 0 ]; then
  echo "All $total steps are already signed. Nothing to sign."
else
  echo "$pending signature(s) needed; each may ask for the PIN and a key touch."
  sign_preflight
fi

if [ $check = 1 ]; then
  if [ $pending -gt 0 ] || [ -n "$push" ]; then
    [ -z "$push" ] || echo "After signing, every plan branch would be pushed to $push (plain push)."
    set -- -C "$(native_path "$wt")"
    [ "$SIGN_ACCEPT" = G ] || set -- "$@" --accept "$SIGN_ACCEPT"
    [ -z "$push" ] || set -- "$@" --push "$push"
    print_handover "$here/sign-plan.sh" "$@" "$(native_path "$plan")"
  fi
  echo "--check: nothing was changed."
  exit 0
fi

if [ $pending -eq 0 ]; then
  [ -z "$push" ] || push_branches
  exit 0
fi

# ---- pass 2: sign ------------------------------------------------------------
sign_tty

k=0; n=1
while [ $n -le $total ]; do
  if [ -n "${RESULT[n]:-}" ]; then n=$((n + 1)); continue; fi
  k=$((k + 1))
  b=${S_BRANCH[n]}
  fp=$(resolve "${S_FP[n]}" $n)
  mp=; [ "${S_MP[n]}" = - ] || mp=$(resolve "${S_MP[n]}" $n)
  tree=${TREEID[n]}
  want="$fp${mp:+ $mp}"
  cur=$(branch_precheck "$b" "$fp" $n)

  args=(); rest=${S_MSG[n]}
  while :; do
    args+=(-m "${rest%%"$US"*}")
    case $rest in *"$US"*) rest=${rest#*"$US"} ;; *) break ;; esac
  done

  git merge --abort >/dev/null 2>&1 || true
  git checkout -q -f --detach "$fp"
  if [ -n "$mp" ]; then
    git merge -q --no-commit --no-ff "$mp" >/dev/null 2>&1 || true
    [ "$(git rev-parse -q --verify MERGE_HEAD || true)" = "$mp" ] || die "step $n: merge of ${S_MP[n]} did not start"
  fi
  git read-tree --reset -u "$tree"

  echo "[$k/$pending] step $n: $b - ${args[1]}  (touch the key when it blinks)"
  # Disable MSYS2 arg conversion so message paragraphs like '/health',
  # 'root=/srv/app', or '--opt=/x' are never rewritten into Windows paths.
  if ! MSYS2_ARG_CONV_EXCL='*' git commit -q -S "${args[@]}"; then
    echo "Stop: signing failed at step $n ($b): a PIN or touch timeout, a missing card, or a" >&2
    echo "commit hook that rejected it. Earlier steps are kept; this step's tree is staged in" >&2
    echo "$(native_path "$wt"). Re-run the same command to resume from here." >&2
    exit 1
  fi
  new=$(git rev-parse HEAD)
  [ "$(git rev-parse "$new^{tree}")" = "$tree" ] || die "step $n: commit tree differs from ${S_TREE[n]} (a hook changed it?); $b not moved"
  [ "$(git log --no-show-signature -1 --format=%P "$new")" = "$want" ] || die "step $n: unexpected parents; $b not moved"
  sig_ok "$new" || die "step $n: signature status $(sig_code "$new") not in '$SIGN_ACCEPT'; $b not moved"
  git update-ref -m "sign-plan step $n" "refs/heads/$b" "$new" "$cur"
  RESULT[n]=$new
  n=$((n + 1))
done

echo "All $total steps signed ($pending new signature(s))."
if [ -n "$push" ]; then push_branches; else echo "Nothing was pushed."; fi
