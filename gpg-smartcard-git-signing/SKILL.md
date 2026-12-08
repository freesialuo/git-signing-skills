---
name: gpg-smartcard-git-signing
description: Manage GPG OpenPGP smartcards (such as YubiKey, Nitrokey, or OpenPGP cards) for querying, selecting, and switching active cards, and configure Git to sign commits and tags with the correct hardware key. Use when the user asks about GPG smartcard status, switching between multiple YubiKeys or smartcards, fixing "Please insert card with serial number" errors, or configuring Git signing with hardware tokens.
---
# GPG Smartcard Git Signing

Manage OpenPGP smartcards and hardware tokens (such as YubiKeys) across single-card and multi-card setups, resolve cached key stub conflicts, and configure Git to sign commits and tags reliably using the intended card and subkey.

## When to Use

- The user wants to query connected GPG smartcards, inspect card serial numbers, or verify which key stubs (`shadowed` keys) are bound to which hardware token.
- The user swaps between multiple smartcards (e.g., primary and backup YubiKeys sharing the same key, or separate work/personal cards) and encounters the `Please remove the current card and insert the one with serial number` error.
- The user wants to configure Git (`user.signingkey`, `gpg.program`, or `includeIf`) to sign commits and tags with the right smartcard.
- Multiple smartcards or virtual readers (e.g., Windows Hello) are connected simultaneously and the user needs to select or prioritize a specific reader/card.

## Steps

### 1. Query Connected Smartcards and Local Key Stubs

Run these commands to inspect connected readers, card serial numbers, and how local GPG key stubs map to hardware cards:

1. **List all connected cards (GnuPG 2.3+):**
   ```bash
   gpg-card --cards
   gpg --card-status all
   ```
   To inspect a specific card interactively or by index/serial number in `gpg-card`:
   ```bash
   gpg-card
   # Inside gpg/card> prompt:
   list          # Show current active card
   list --cards  # List all detected card serial numbers
   list 1        # Select and view card #1 (or pass serial number)
   ```

2. **Query `scdaemon` directly for active cards and readers:**
   ```bash
   gpg-connect-agent 'scd getinfo card_list' /bye
   gpg-connect-agent 'scd getinfo reader_list' /bye
   ```

3. **Check which card serial number is bound to local private key stubs:**
   ```bash
   gpg -K --with-keygrip --with-subkey-fingerprints
   gpg-connect-agent 'keyinfo --list' /bye
   ```
   In `gpg -K`, `ssb>` indicates a subkey stored on a smartcard (a key stub), whereas `ssb#` indicates an offline key and `ssb` indicates an on-disk key. In `keyinfo --list`, lines with `T` (token) in column 4 show the exact card serial number bound to each `keygrip`.

### 2. Switch or Select Smartcards (Same Key on Multiple Backup Cards)

GnuPG stores the smartcard's serial number inside `~/.gnupg/private-keys-v1.d/<KEYGRIP>.key`. When the same subkey is loaded onto two cards (primary + backup), GPG remembers the last bound card serial number and prompts for it even when the backup card is inserted.

**Manual Switch (One-liner):**
When inserting a different card holding the same subkeys, force `scdaemon` and `gpg-agent` to overwrite the key stub with the currently inserted card's serial number:
```bash
gpg-connect-agent "scd serialno" "learn --force" /bye
```

**Automated Switch via Git GPG Wrapper:**
To make Git automatically re-bind to whichever card is currently plugged in before signing:

1. Create an executable wrapper script (e.g., `/usr/local/bin/gpg-smartcard-wrapper`):
   ```bash
   #!/usr/bin/env bash
   gpg-connect-agent "scd serialno" "learn --force" /bye >/dev/null 2>&1
   exec gpg "$@"
   ```
2. Make it executable and point Git to it:
   ```bash
   chmod +x /usr/local/bin/gpg-smartcard-wrapper
   git config --global gpg.program /usr/local/bin/gpg-smartcard-wrapper
   ```

### 3. Select the Right Card When Using Distinct Keys or Multiple Simultaneous Cards

**Scenario A: Separate Subkeys per Card Under One Master Key (Recommended)**
Instead of cloning the same signing subkey onto multiple cards, generate a dedicated signing subkey (`[S]`) for each card under the same Master Key. Each subkey has its own `keygrip` and points to its own card serial number without stub collisions.

**Scenario B: Multiple Cards or Readers Connected Simultaneously**
- If `pcscd` conflicts with GnuPG's internal CCID driver on Linux and prevents seeing multiple cards, either stop `pcscd` or configure `~/.gnupg/scdaemon.conf` to lock a specific reader:
  ```text
  # In ~/.gnupg/scdaemon.conf
  reader-port "Yubico YubiKey"
  ```
- Reload `scdaemon` after changing configuration:
  ```bash
   gpgconf --kill scdaemon
  ```

### 4. Configure Git to Sign with the Exact Card and Subkey

1. **Identify the exact signing subkey fingerprint:**
   ```bash
   gpg -K --with-subkey-fingerprints
   ```
   Copy the 40-character fingerprint of the `[S]` (Signing) subkey located on the target smartcard (`ssb>`).

2. **Bind Git to the exact subkey using the trailing `!` syntax:**
   Append an exclamation mark (`!`) to the subkey fingerprint so GPG uses that exact smartcard subkey rather than defaulting to the newest subkey on the master key:
   ```bash
   git config --global user.signingkey <40-CHAR-SUBKEY-FINGERPRINT>!
   git config --global commit.gpgSign true
   git config --global tag.gpgSign true
   ```

3. **Auto-select different smartcard keys per directory (`includeIf`):**
   When using different smartcards for work and personal repositories, configure `~/.gitconfig`:
   ```ini
   [includeIf "gitdir:~/work/"]
       path = ~/.gitconfig-work
   [includeIf "gitdir:~/personal/"]
       path = ~/.gitconfig-personal
   ```
   In `~/.gitconfig-work`, set `user.signingkey = <WORK_CARD_SUBKEY_FINGERPRINT>!`.

4. **Verify Git signing:**
   ```bash
   git commit --allow-empty -S -m "Test smartcard signature"
   git log --show-signature -1
   ```

## Gotchas

- **Missing trailing `!` on subkey ID:** If you have multiple signing subkeys under one master key (e.g., Card 1 and Card 2) and omit the `!` at the end of `user.signingkey`, GPG ignores your specific subkey selection and defaults to the most recently created subkey.
- **Stale `scdaemon` lock:** If a card is not detected after swapping USB ports or waking from sleep, run `gpgconf --kill scdaemon` (or `gpgconf --kill all`) before running `gpg --card-status`.
- **Windows Hello / Virtual Smartcard interference:** On Windows, built-in virtual smartcard readers often hijacks index 0 in `scdaemon`. Set `reader-port` in `%APPDATA%\gnupg\scdaemon.conf` to match the exact hardware token name from `gpg-connect-agent 'scd getinfo reader_list' /bye`.
