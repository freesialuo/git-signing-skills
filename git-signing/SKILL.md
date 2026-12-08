---
name: git-signing
description: >-
  Prepare, rehearse, and verify user-signed Git commits (one commit or an ordered
  sequence) when the user signs in their own terminal with a hardware key
  (YubiKey, GPG/OpenPGP smartcard, or SSH key with PIN / touch-to-sign) on
  macOS, Linux, or Windows (PowerShell, Git Bash, zsh, bash). Covers single
  commits (replacing signed-commit-script) and multi-commit plans, restacked PR
  branches, merge commits with resolved conflicts, and timeout resume
  (replacing continuous-signing).
compatibility: >-
  Requires git and bash (macOS/Linux bash 3.2+ or Git for Windows bash.exe).
  Designed for cross-agent use across Claude, ChatGPT/Codex, OpenCode, and
  Gemini/Antigravity on macOS, Linux, and Windows.
---

# Git Signing (User-Terminal Hand-Over)

The user signs in their own terminal; the agent prepares, rehearses, and verifies. One hand-over command signs cleanly (one touch per commit), stops on the first failure without losing earlier progress, and resumes idempotently when re-run. The same scripts run on macOS, Linux, and Windows.

## Non-Negotiable Rules

- **Never sign on the user's behalf:** Never run `git commit -S` with the user's key, never ask for a PIN, and never strip `-S` to "dry-run" in the real repository. Agent safety checks reject that, and it creates unsigned commits under real branches. Use `--predict`, `--check`, and `rehearse.sh` instead.
- **Never force-push or rewrite history.** Push or open a PR only under the condition in [Push and Pull Requests](#push-and-pull-requests). Repository rules (`AGENTS.md`, `CLAUDE.md`, `GEMINI.md`, `CONTRIBUTING.md`) always win; if they require confirmation before throwaway test signatures, ask before running `selftest.sh` or `rehearse.sh`.
- **One hand-over, no per-commit nagging:** When the user chose to sign in their own terminal, hand over one command instead of asking per commit. Do not send a single-option confirmation prompt (interactive question tools reject or stall on Yes-only prompts).
- **Never retype the hand-over line:** Copy the `Hand over (…)` line printed by `--predict` or `--check` verbatim.

## Choose a Path

| Situation | Path | Entrypoint |
|---|---|---|
| **One commit** on the current (or one new) branch in the user's checkout, with nothing to build or test (e.g., docs, config, rename) | **Path A: Single Commit** | `scripts/sign-commit.sh` |
| **Multiple commits**, restacked/stacked PR branches, merge commits with resolved conflicts, code whose tree must pass tests before signing, or resuming a multi-step plan | **Path B: Multi-Commit Plan** | `scripts/sign-plan.sh` + `scripts/rehearse.sh` |
| Smartcard / reader / stub errors (`Please insert card...`, wrong YubiKey, `gpg.program` setup) | Companion skill | `gpg-smartcard-git-signing` |

## Running Scripts Across Shells and Platforms

`<skill>` below is this skill's directory (the folder containing this `SKILL.md`). Every path argument may be POSIX (`/a/b`) or Windows style (`C:/a/b`, `C:\a\b`).

Use the launcher matching the **agent's own shell**:

| Agent's shell | Command shape |
|---|---|
| macOS / Linux (`zsh`, `bash`, `sh`) | `bash <skill>/scripts/<name>.sh ...` |
| Windows Git Bash | `bash <skill>/scripts/<name>.sh ...` |
| Windows PowerShell (5.1 or 7+) | `& '<Git>/bin/bash.exe' '<skill>/scripts/<name>.sh' ...` |
| Windows `cmd.exe` | `"<Git>\bin\bash.exe" "<skill>/scripts/<name>.sh" ...` |

PowerShell usually does not have `bash` on `PATH`, and Git may not live under `C:/Program Files/Git` (for example `D:/Program/Git` or a Scoop/custom path). In PowerShell, derive `<Git>` from `git --exec-path` by stripping `/<arch>/libexec/git-core`:

```powershell
$gitBash = ((git --exec-path) -replace '[/\\](mingw64|mingw32|clangarm64)[/\\]libexec[/\\]git-core$', '') + '/bin/bash.exe'
& $gitBash '<skill>/scripts/<name>.sh' ...
```

**Sandboxed agents:** If your execution environment restricts `.git` to read-only or blocks local Unix/IPC sockets, `--predict` (writes a temporary `.git/sign-commit.index.*` file, cleaned up on exit), `git worktree add` / `dry-*` tags, or `selftest.sh` / `rehearse.sh` (starts a throwaway `gpg-agent`) may require elevated/unsandboxed execution. They never touch the user's real keys or push to a remote.

---

## Path A: Single Commit (`scripts/sign-commit.sh`)

1. **Inspect the real index.** If you already staged changes (`git mv`, `git add`, `git rm`), the index differs from `HEAD`. Run `git status --short` and read it.
2. **Choose repo-relative pathspecs that match right now.** A pathspec matching nothing in the working tree *or* index makes `git add` abort. After `git mv old new`, stage `new` only. Never start a pathspec with `/` (use repo-relative paths such as `docs/guide.md` or `README.md`).
3. **Write the commit message to a file** in a temporary directory outside the repository working tree (e.g., from `mktemp -d` or your agent temp/scratch directory). No shell reads the file, so quotes, backticks, `!`, `$`, `#`, and `/paths` are preserved verbatim.
4. **Predict** (runs the exact `git add -A -- <pathspecs>` on a copy of the real index; changes no ref, index, or working file):
   ```bash
   bash <skill>/scripts/sign-commit.sh --predict -C <repo> -F <msg-file> -- docs/new-dir README.md
   ```
   - Add `-b <new-branch>` when the commit belongs on a new branch (e.g., when on the default branch or detached `HEAD`).
   - Add `--push <remote>` only under [Push and Pull Requests](#push-and-pull-requests).
   - Verify the diffstat lists **only** the intended files (including anything already staged), note `Tree:` and `Parent:`, and fix any `Stop:` error before handing over.
5. **Hand over** the `Hand over (…)` line printed by `--predict` verbatim (see [Hand-Over Format and Probe](#hand-over-format-and-probe)).
   - The command re-predicts and stops before staging if the tree or `HEAD` drifted; stages; creates `-b` if planned; signs; verifies tree, parent, and `%G?` = `G`; and is idempotent if re-run.
6. **Verify after the user reports completion:**
   - `git log -1 --format='%G? %H %s'` starts with `G`.
   - `git rev-parse 'HEAD^{tree}'` matches the predicted `Tree:`, parent matches `Parent:`, and `git status --short` shows nothing unexpected.
   - Move the temporary message file to the Trash.
   - If the commit is signed but the tree is wrong, explain why and offer a follow-up commit by default (`git commit -S --amend --no-edit` only if the user chooses it and the commit is unpushed).

---

## Path B: Multi-Commit Plan (`scripts/sign-plan.sh` + `scripts/rehearse.sh`)

For full TSV plan syntax, merge/restack examples, and script guarantees, read [references/plan-format.md](./references/plan-format.md).

1. **Build and test every tree in a detached scratch worktree:**
   - Create `git worktree add --detach <scratch>/sign-wt <base>` outside the main checkout. Because linked worktrees share refs with the main repository, never run `checkout -B`, `branch -f`, or `reset` on a real branch name there.
   - For each planned commit, build its exact final tree as an unsigned scratch commit and tag it `dry-<n>`. For a merge, run `git merge --no-commit --no-ff`, resolve conflicts, commit, and tag `dry-<n>`.
   - Run the test suite on every tree that becomes a branch tip; the signed commit reuses that tree byte for byte.
   - After `git fetch`, pin every external parent as a full SHA (`git rev-parse origin/<b>`), not a moving ref.
2. **Write the TSV plan file** (`BRANCH`, `FIRST_PARENT`, `MERGE_PARENT`, `TREE`, `SUBJECT`, `[BODY...]`, TAB-separated; see [references/plan-format.md](./references/plan-format.md)).
3. **Validate before handing over** (read every output):
   1. `bash <skill>/scripts/selftest.sh` — once per machine or session (proves both entrypoints and native-shell hand-over with a throwaway key).
   2. `bash <skill>/scripts/sign-plan.sh --check -C <wt> <plan>` — validates against real refs, changes nothing, prints signature count and the hand-over line. Add `--push <remote>` only under [Push and Pull Requests](#push-and-pull-requests).
   3. `bash <skill>/scripts/rehearse.sh <wt> <plan>` — runs the real plan end to end in a disposable mirror with a throwaway key, then re-runs to prove idempotency. Never pushes.
   - In the hand-over, explicitly state that the real key was not exercised.
4. **Hand over** the `Hand over (…)` line printed by `--check` verbatim (see [Hand-Over Format and Probe](#hand-over-format-and-probe)).
5. **Verify and clean up after completion:**
   - `bash <skill>/scripts/sign-plan.sh --check -C <wt> <plan>` must print `All N steps are already signed`.
   - For each branch, verify all outgoing commits start with `G` (`git log --format='%G? %h %s' <base>..<b>`) and remain a fast-forward (`git merge-base --is-ancestor <base> <b>`).
   - Delete `dry-*` tags (`git tag -d dry-...`, never push them), move the scratch worktree and temp directories to the Trash, and run `git worktree prune`.

---

## Hand-Over Format and Probe

Copy the exact line printed under the matching heading — never retype, re-quote, prepend `VAR=val`, chain `&&`, or put `#` comments inside the code block:

| User's terminal | Copy the line under | Shape (example with `<Git>` placeholder) |
|---|---|---|
| Windows PowerShell (default on Windows unless user specifies Git Bash) | `Hand over (PowerShell):` | `& '<Git>/bin/bash.exe' '<skill>/scripts/sign-….sh' ...` |
| Windows Git Bash | `Hand over (Git Bash):` | `bash '<skill>/scripts/sign-….sh' ...` |
| macOS or Linux | `Hand over (zsh or bash):` | `bash '<skill>/scripts/sign-….sh' ...` |

Always put the prose first, followed by **one** code block containing **only** the copied line:

> N signature(s), one touch each: [concise summary of commits/branches]. [For Path B: "They are made in a separate worktree; your checkout is untouched." Also note: "The real key was not exercised during validation."] Nothing is pushed.
>
> ```powershell
> & '<Git>/bin/bash.exe' '<skill>/scripts/sign-….sh' ...
> ```
>
> [Path A:] It should print a line starting `G`, then the tree hash. If it prints `Stop:` before signing, nothing was staged or committed: send me the output. If the PIN or touch times out, your files stay staged: re-run the same command.
> [Path B:] If a touch times out, the command stops at that step with its tree staged. Re-run the same command: finished steps are skipped. For any other `Stop:` message, send me the output.

When `--push` is included, replace "Nothing is pushed." with what is pushed and to which remote. A timeout usually means the user is away; never retry signing on their behalf.

### One-Signature Probe

If signing has not worked on this machine in this session, or a card error just occurred, hand over a `--probe` first. It makes one real signature on a throwaway commit object and changes no ref, index, or file, so PIN/pinentry/card issues cost one touch instead of a partial run. Build it from the printed hand-over line by keeping the launcher, script path, and `-C <path>`, and replacing the rest with `--probe`:

```powershell
& '<Git>/bin/bash.exe' '<skill>/scripts/sign-commit.sh' --probe -C '<repo>'
```
*(or `sign-plan.sh --probe -C '<wt>'` for Path B; on macOS/Linux use the `bash '...'` launcher).*

It must end with `Probe passed`. Skip the probe if the user signed successfully moments ago.

---

## Push and Pull Requests

Only push or open a PR if the user explicitly asked for it in this conversation, or the repository's written rules (`AGENTS.md`, `CLAUDE.md`, `GEMINI.md`, `CONTRIBUTING.md`) require it. Otherwise stop after verification and report.

- **Push:** Add `--push <remote>` to `--predict` (Path A) or `--check` (Path B) and hand over the printed line. Pushing runs in the user's terminal (where hardware-key SSH or credential prompts work), starts only after all commits are signed and verified, uses a plain push (never forced), and retries only remaining branches if re-run. If Path B commits were already signed without `--push`, run `sign-plan.sh --check --push <remote>` afterwards and hand over the printed line (it signs nothing and pushes every plan branch). If a Path A commit was already signed without `--push`, hand over `git -C '<repo>' push -u <remote> 'refs/heads/<branch>:refs/heads/<branch>'`.
- **Non-fast-forward restack:** A branch that is no longer a fast-forward of its remote cannot be pushed by this skill. Say so and let the user decide.
- **Pull request:** After the push and post-signing checks pass, create or update the PR with `gh pr create` or the project's tool. For stacked branches, set each PR's base to the branch below it.

## References

- [references/plan-format.md](./references/plan-format.md) — Multi-commit TSV schema, conflict-merge example, and `sign-plan.sh` safety guarantees.
- [references/troubleshooting.md](./references/troubleshooting.md) — `Stop:` message table, common mistakes, and cross-platform / sandbox troubleshooting.
