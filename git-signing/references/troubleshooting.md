# Troubleshooting and Common Mistakes

Use this reference when `sign-commit.sh`, `sign-plan.sh`, `rehearse.sh`, or `selftest.sh` prints a `Stop:` message or behaves unexpectedly on macOS, Linux, or Windows.

## `Stop:` Messages

| Output | Meaning | Action |
|---|---|---|
| `signing failed at step N` or `the commit was not made` | PIN or touch timeout, missing hardware card, or a commit hook rejected the commit | Have the user re-run the **exact same** command (earlier steps are kept; current files/tree stay staged). For card/reader errors, use `gpg-smartcard-git-signing`. |
| `branch B is at X, which is neither …` | Branch `B` moved (user committed or someone pushed) | Inspect `B`, rebuild the plan from the new commit state, and never force-move refs. |
| `checked out in another worktree` | Branch `B` is currently checked out in the main checkout or another worktree | Ask the user to switch away from `B` (or plan around `B`). |
| `HEAD is at …, not the planned parent …` | `HEAD` moved between `--predict` and signing (`sign-commit.sh`) | Inspect `git status` / `git log`, re-run `--predict`, and hand over the new command. |
| `staging these pathspecs now gives tree …, not the planned …` | Working tree or index changed after `--predict` | Inspect the diff, re-run `--predict`, and hand over the new command. |
| `git add failed for these pathspecs` | One pathspec matches nothing in the working tree or index (e.g., old name after `git mv old new`, or leading `/`) | Fix pathspecs to repo-relative paths that exist now and re-run `--predict`. |
| `signature status U not in 'G'` | Signature is cryptographically valid, but the key is not locally trusted | Set ultimate trust in GPG, or pass `--accept GU` once the user confirms the key fingerprint. |
| `signature status N not in 'G'` with `gpg.format=ssh` | Git cannot verify SSH signatures locally yet | Configure `gpg.ssh.allowedSignersFile`. |
| `commit tree differs … (a hook changed it?)` | A pre-commit hook rewrote staged files | For `sign-plan.sh`, the branch was not moved; fix the tree, re-test, and rebuild the `dry-*` tag. For `sign-commit.sh`, nothing was pushed; inspect the diff and decide with the user. |
| `Git's signing program … was not found` or `gpg has no secret key or card stub` | Git's signer is misconfigured; no touch was spent | Fix `gpg.program` / `user.signingkey` (use `gpg-smartcard-git-signing` for smartcard stubs). |
| `push of B failed` or `the push failed` | Push rejected or network/auth error; signed commits are preserved locally | Read Git's error. Re-run the same command to retry just the push, or rebuild the plan if the remote moved. |

## Common Mistakes

| Mistake | What happens | Instead |
|---|---|---|
| Typing `cd … && git add … && git commit -S …` or `SIGN_WORKTREE=… bash …` by hand | PowerShell 5.1 rejects `&&` and `VAR=value` prefixes and lacks `bash` on `PATH`; shell quoting alters commit messages | Copy the `Hand over (…)` line printed by `--predict` or `--check` verbatim |
| Hardcoding `C:/Program Files/Git/bin/bash.exe` | Fails on machines where Git is installed elsewhere (e.g., `D:/Program/Git`, Scoop, custom path) | Derive `<Git>` from `git --exec-path` when invoking scripts, and always copy `--predict` / `--check`'s printed line |
| Putting `# comment` lines or a second command inside the hand-over code block | `zsh: command not found: #`; PowerShell executes lines separately | Put explanations in prose; keep **one** command per code block |
| Running `git checkout -B <b> origin/<b>` in a scratch worktree | Resets the shared ref and silently drops unpushed local commits | Always stay on detached `HEAD` and let `sign-plan.sh` update refs via compare-and-swap |
| Writing `origin/<b>` instead of a pinned SHA in `plan.tsv` | A remote push in between changes the parent away from the tested tree | Pin full SHAs with `git rev-parse origin/<b>` |
| Passing `-- old new` after `git mv old new` | `git add` fails on `old`; `--predict` stops | Stage only paths matching right now (`new`) |
| Passing a pathspec starting with `/` to `sign-commit.sh` | Rejected or mishandled across platforms | Use repo-relative pathspecs (e.g., `docs/file.md`, `README.md`) |
| Putting commit messages on the command line instead of `-F <file>` or `plan.tsv` | Backticks, `!`, `$`, and quotes behave differently in zsh, bash, and PowerShell | Use `-F <msg-file>` (Path A) or `plan.tsv` (Path B) |
| Pointing Windows users at the wrong GnuPG install | Git's bundled `gpg` and Gpg4win keep separate keyrings and agents | Leave `gpg.program` as configured; `sign-lib.sh` locates companion tools beside it |
| PIN prompt opens in another terminal or hangs | Signature waits and times out | Run the hand-over command in the active terminal; `sign_tty` updates `gpg-agent`'s startup TTY with `MSYS2_ARG_CONV_EXCL='*'` and `</dev/null` |
| CRLF line endings creeping into `scripts/*.sh` | Works in Git Bash on Windows, but macOS `/bin/bash` 3.2 fails with `set -euo pipefail\r` | Keep all `.sh` and `.md` files LF; `selftest.sh` checks for CR bytes automatically |
| Adding `--push` without being asked | Unexpected remote push | Include `--push` only when explicitly requested or required by repo rules |

## Platform and Agent Sandbox Notes

- **Windows PowerShell -> Git Bash (`MSYS2`):** Both `sign-lib.sh` (`gpg-connect-agent updatestartuptty /bye`) and `sign-plan.sh` / `sign-commit.sh` (`git commit`, `git add`) set `MSYS2_ARG_CONV_EXCL='*'` where non-path arguments or pathspecs are passed so MSYS2 never rewrites `/bye`, `root=/srv/app`, `/health`, or `--opt=/x` into Windows paths.
- **macOS `/bin/bash` 3.2 compatibility:** All scripts avoid Bash 4+ features (`declare -A`, `mapfile`, `${var,,}`, `&>>`, `local -n`) and GNU-only flags (`sed -i`, GNU `stat`/`date`/`readlink`), and use short `/tmp/git-signing.XXXXXX` scratch dirs so throwaway `gpg-agent` Unix sockets stay well under macOS's 104-byte path limit.
- **Restricted agent sandboxes:**
  - Read-only `.git` sandboxes block `--predict` (temporary `.git/sign-commit.index.*`, cleaned up on exit), `git worktree add`, and `dry-*` tag creation/deletion. Request permission / run unsandboxed for those commands.
  - Strict network/IPC sandboxes (such as macOS Seatbelt) can block `gpg` from connecting to a throwaway `gpg-agent` socket during `selftest.sh` or `rehearse.sh` (`IPC connect call failed`). Run `selftest.sh` / `rehearse.sh` outside the IPC sandbox; they only use throwaway keys inside a temp directory and never touch real keys or remotes.
