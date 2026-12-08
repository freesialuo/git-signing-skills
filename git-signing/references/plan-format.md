# Multi-Commit Plan Format (`sign-plan.sh`)

Use this reference when running **Path B (Multi-Commit Plan)** in `SKILL.md`.

## TSV Schema

Write one step per line, with fields separated by **TAB** characters (`\t`). Blank lines and lines starting with `#` are ignored. Both LF and CRLF line endings (and an optional UTF-8 BOM) are accepted.

```text
BRANCH	FIRST_PARENT	MERGE_PARENT	TREE	SUBJECT	[BODY...]
```

- **`BRANCH`**: Local branch name (validated with `git check-ref-format --branch`).
- **`FIRST_PARENT` / `MERGE_PARENT`**: A pinned full commit SHA, a tag, or `@N` referencing the signed commit created by step `N` (`1 <= N < current step`). Use `-` for `MERGE_PARENT` on ordinary (non-merge) commits.
- **`TREE`**: Any Git object resolving to a tree, normally a scratch tag (`dry-3`) built and tested in the detached scratch worktree.
- **`SUBJECT` / `BODY...`**: Column 5 is the commit subject; each additional TAB-separated column becomes a separate body paragraph (passed as `-m` to `git commit`).
  - Messages cannot contain literal TABs or embedded newlines inside a single field.
  - Quotes (`'`, `"`), backticks (`` ` ``), `$`, `!`, `#`, and Unix-like path tokens (`root=/srv/app`, `/health`, `--opt=/x`) are all safe: no shell evaluates the plan file, and `sign-plan.sh` disables MSYS2 argument path conversion (`MSYS2_ARG_CONV_EXCL='*'`) during `git commit`.

## Worked Example

Restack two PR branches onto an updated fix branch, then add a review fix on top of the upper branch. Replace `<…>` with the full SHAs pinned after `git fetch`:

```tsv
# branch	first_parent	merge_parent	tree	subject	body
feature/77-auth	<origin/feature/77-auth>	<origin/fix/117-locks>	dry-1	Merge branch 'fix/117-locks' into feature/77-auth
feature/78-writes	<origin/feature/78-writes>	@1	dry-2	Merge branch 'feature/77-auth' into feature/78-writes
feature/78-writes	@2	-	dry-3	fix: reject blank names (#78)	Body paragraph explaining the fix.
```

## Building `dry-*` Trees Safely

1. Create a dedicated detached scratch worktree outside the user's main checkout:
   ```bash
   git worktree add --detach <scratch>/sign-wt <base-sha>
   ```
2. For an ordinary commit:
   ```bash
   git -C <scratch>/sign-wt checkout --detach <parent-sha>
   # apply edits and run tests
   git -C <scratch>/sign-wt add -A
   git -C <scratch>/sign-wt commit --no-gpg-sign -m "dry 1"
   git -C <scratch>/sign-wt tag dry-1
   ```
   *(Notice `--no-gpg-sign` is used ONLY on detached scratch commits tagged `dry-*`, never on any real branch name!)*
3. For a merge commit with conflict resolution:
   ```bash
   git -C <scratch>/sign-wt checkout --detach <first-parent-sha>
   git -C <scratch>/sign-wt merge --no-commit --no-ff <merge-parent-sha> || true
   # resolve conflicts, stage resolved files, and run tests
   git -C <scratch>/sign-wt commit --no-gpg-sign -m "dry 2"
   git -C <scratch>/sign-wt tag dry-2
   ```
4. Reset the scratch worktree back to a clean detached commit (`git -C <scratch>/sign-wt checkout --detach <base-sha>`) before running `--check` and `rehearse.sh`.

## Guarantees of `sign-plan.sh`

- **Detached commit + compare-and-swap:** Commits on a detached `HEAD`, verifies `HEAD^{tree}`, exact parents (`%P`), and signature status (`%G?` in `$SIGN_ACCEPT`, default `G`), and only then advances `refs/heads/<branch>` via `git update-ref` compare-and-swap from the verified old tip.
- **Stateless idempotency:** Treats a step as already done only when `refs/heads/<branch>`'s first-parent history from `FIRST_PARENT` contains a commit with the exact planned tree, exact parents, and an accepted signature. No marker files are used.
- **Fail-closed guards:** Stops without modifying any ref if a branch tip is unexpected, a target branch is checked out in another worktree, a merge parent is already merged, a non-merge step's tree equals its parent, or the scratch worktree contains untracked/unstaged changes or staged changes not matching any planned tree.
- **Pre-touch preflight:** Verifies Git's OpenPGP signing program exists and GnuPG knows `user.signingkey` before asking the user for a single touch.
