# Git Signing Skills

Two Claude Code skills for signing Git commits with hardware keys (YubiKey, OpenPGP smartcards, or SSH keys with PIN / touch-to-sign).

| Skill | What it does |
|---|---|
| [`git-signing`](./git-signing/SKILL.md) | Prepare, rehearse, and verify commits that the user signs in their own terminal. Covers single commits and multi-commit plans (restacked branches, merge commits). Works on macOS, Linux, and Windows (PowerShell, Git Bash, zsh, bash). |
| [`gpg-smartcard-git-signing`](./gpg-smartcard-git-signing/SKILL.md) | Query, select, and switch between GPG OpenPGP smartcards, fix "Please insert card with serial number" errors, and configure Git to sign with the right hardware key. |

## Install

Copy one or both folders into your Claude Code skills directory:

```bash
git clone https://github.com/freesialuo/git-signing-skills.git
cp -r git-signing-skills/git-signing git-signing-skills/gpg-smartcard-git-signing ~/.claude/skills/
```

On Windows, the skills directory is `%USERPROFILE%\.claude\skills`.
