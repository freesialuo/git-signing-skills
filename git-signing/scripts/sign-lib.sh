#!/bin/bash
# sign-lib.sh - shared helpers for git-signing scripts (sign-commit.sh,
# sign-plan.sh, rehearse.sh, selftest.sh). Sourced, never executed directly.
# Written for bash 3.2 (macOS /bin/bash), Linux bash, and Git for Windows bash
# (whether launched from Git Bash, PowerShell, or cmd.exe).

unset CDPATH
die() { echo "Stop: $*" >&2; echo "Nothing further was changed." >&2; exit 1; }

# A bash started from PowerShell or cmd may not have the MSYS tools on PATH.
case ${OSTYPE:-} in
  msys*|cygwin*) command -v cygpath >/dev/null 2>&1 || PATH="/mingw64/bin:/usr/bin:$PATH" ;;
esac

# ---- paths -------------------------------------------------------------------
is_windows() { command -v cygpath >/dev/null 2>&1; }

posix_path() {   # C:\a\b or C:/a/b -> /c/a/b on Windows; unchanged elsewhere
  if is_windows; then cygpath -u -- "$1"; else printf '%s\n' "$1"; fi
}

native_path() {  # /c/a/b -> C:/a/b on Windows (every Windows shell and Git accept it)
  if is_windows; then cygpath -m -- "$1"; else printf '%s\n' "$1"; fi
}

abs_file() {     # absolute path of an existing file given in either style
  local p; p=$(posix_path "$1")
  [ -f "$p" ] || return 1
  printf '%s/%s\n' "$(cd "$(dirname "$p")" && pwd)" "$(basename "$p")"
}

canon_dir() {    # physical POSIX path of an existing directory (resolves symlinks)
  local p; p=$(posix_path "$1")
  [ -d "$p" ] || return 1
  (cd "$p" && pwd -P)
}

make_scratch_dir() {  # short executable temp dir on Unix (keeps gpg-agent socket under 104B)
  local base d
  if is_windows; then mktemp -d; return; fi
  for base in /tmp "${TMPDIR:-}" /var/tmp "${XDG_RUNTIME_DIR:-}" "${HOME:-}"; do
    [ -n "$base" ] && [ -d "$base" ] && [ -w "$base" ] || continue
    d=$(mktemp -d "${base%/}/git-signing.XXXXXX" 2>/dev/null) || continue
    printf '#!/bin/sh\nexit 0\n' >"$d/.exec_test" && chmod +x "$d/.exec_test" 2>/dev/null || true
    if [ -x "$d/.exec_test" ] && "$d/.exec_test" 2>/dev/null; then
      rm -f "$d/.exec_test"
      printf '%s\n' "$d"
      return 0
    fi
    rm -f "$d/.exec_test"
    rmdir "$d" 2>/dev/null || true
  done
  die "no writable executable temp directory found (set TMPDIR to an executable directory)"
}

# ---- the signer Git will use -------------------------------------------------
sign_format() { git config gpg.format 2>/dev/null || echo openpgp; }

sign_program() { # Git's OpenPGP program, as something bash can execute
  local p
  p=$(git config gpg.openpgp.program 2>/dev/null || git config gpg.program 2>/dev/null || echo gpg)
  case $p in */*|*\\*) posix_path "$p" ;; *) printf '%s\n' "$p" ;; esac
}

sign_companion() {  # NAME -> that GnuPG tool from the same installation as Git's gpg
  # Windows often has two GnuPG installs (Git's own and Gpg4win), each with
  # its own agent. Talking to the wrong agent does nothing useful.
  local prog dir c
  prog=$(sign_program)
  case $prog in */*)
    dir=$(dirname "$prog")
    for c in "$dir/$1" "$dir/$1.exe"; do
      if [ -x "$c" ]; then printf '%s\n' "$c"; return 0; fi
    done ;;
  esac
  command -v "$1" 2>/dev/null
}

sign_preflight() {  # stop before the first touch if signing cannot work at all
  local fmt prog key ssh_prog default_cmd allowed
  fmt=$(sign_format)
  if [ "$fmt" = ssh ]; then
    ssh_prog=$(git config gpg.ssh.program 2>/dev/null || echo ssh-keygen)
    case $ssh_prog in */*|*\\*) ssh_prog=$(posix_path "$ssh_prog") ;; esac
    command -v "$ssh_prog" >/dev/null 2>&1 ||
      die "Git's SSH signing program '$ssh_prog' was not found (see gpg.ssh.program)"
    key=$(git config user.signingkey 2>/dev/null || true)
    default_cmd=$(git config gpg.ssh.defaultKeyCommand 2>/dev/null || true)
    [ -n "$key" ] || [ -n "$default_cmd" ] ||
      die "gpg.format=ssh requires user.signingkey or gpg.ssh.defaultKeyCommand to be configured"
    case ${SIGN_ACCEPT:-G} in
      *N*) return 0 ;;
    esac
    command -v ssh-keygen >/dev/null 2>&1 ||
      die "ssh-keygen was not found (required to verify gpg.format=ssh signatures)"
    allowed=$(git config --path gpg.ssh.allowedSignersFile 2>/dev/null || true)
    [ -n "$allowed" ] && [ -f "$(posix_path "$allowed")" ] ||
      die "gpg.format=ssh requires gpg.ssh.allowedSignersFile to be set to an existing file so signatures can be verified"
    return 0
  fi
  [ "$fmt" = openpgp ] || return 0
  prog=$(sign_program)
  command -v "$prog" >/dev/null 2>&1 || die "Git's signing program '$prog' was not found (see gpg.program)"
  key=$(git config user.signingkey 2>/dev/null || true)
  [ -n "$key" ] || return 0
  "$prog" --list-secret-keys --with-colons "$key" >/dev/null 2>&1 ||
    die "gpg has no secret key or card stub for user.signingkey $key"
}

sign_tty() {     # point pinentry at this terminal, when there is one
  local t ca
  t=$(tty 2>/dev/null) || t=      # without a terminal, tty prints "not a tty"
  [ -n "$t" ] || return 0
  export GPG_TTY=$t
  [ "$(sign_format)" = openpgp ] || return 0
  ca=$(sign_companion gpg-connect-agent) || return 0
  # Disable MSYS2 arg conversion so '/bye' is never rewritten into '<Git>/bye',
  # and close stdin so gpg-connect-agent can never hang waiting for commands.
  MSYS2_ARG_CONV_EXCL='*' "$ca" updatestartuptty /bye </dev/null >/dev/null 2>&1 || true
}

sig_code() { git log --no-show-signature -1 --format=%G? "$1"; }

sig_ok() {       # COMMIT -> success if its %G? code is in $SIGN_ACCEPT
  local s; s=$(sig_code "$1")
  [ -n "$s" ] || return 1
  case ${SIGN_ACCEPT:-G} in *"$s"*) return 0 ;; esac
  return 1
}

sign_probe() {   # one real signature on a throwaway commit object; no ref, index or file changes
  local tree c
  sign_preflight; sign_tty
  echo "Probe: one signature (the PIN and a key touch may be requested)."
  tree=$(git mktree </dev/null)
  c=$(MSYS2_ARG_CONV_EXCL='*' git commit-tree -S -m 'signing probe' "$tree") ||
    die "the probe signature failed (timeout, missing card or wrong key)"
  sig_ok "$c" || die "probe signature status $(sig_code "$c") not in '${SIGN_ACCEPT:-G}'"
  echo "Probe passed: signature made and verified ($(sig_code "$c")). No ref was changed."
}

# ---- hand-over command -------------------------------------------------------
hq() {           # sh|ps WORD -> WORD, single-quoted for that shell when it needs it
  case $2 in ''|*[!A-Za-z0-9_-]*) ;; *) printf '%s' "$2"; return 0 ;; esac
  if [ "$1" = ps ]; then
    # PowerShell also treats Unicode curly single quotes (U+2018..U+201B) as string delimiters.
    printf "'%s'" "$(printf '%s' "$2" | sed "s/'/''/g; s/‘/‘‘/g; s/’/’’/g; s/‚/‚‚/g; s/‛/‛‛/g")"
  else
    printf "'%s'" "$(printf '%s' "$2" | sed "s/'/'\\\\''/g")"
  fi
}

git_bash_exe() { # Windows path of Git for Windows' bash launcher (it sets up PATH)
  local root b
  root=$(cygpath -m /); root=${root%/}
  if [ -f "$root/bin/bash.exe" ]; then printf '%s\n' "$root/bin/bash.exe"; return 0; fi
  b=$(cygpath -m "$(command -v bash)"); printf '%s\n' "${b%.exe}.exe"
}

print_handover() {  # SCRIPT ARG... -> the one-line command for each shell of this platform
  # Pass path arguments in native form. The line has no env prefix, no && and
  # no # comment, so PowerShell 5.1, PowerShell 7+, zsh and bash all run it unchanged.
  local script a sh ps=
  script=$(native_path "$1"); shift
  sh="bash $(hq sh "$script")"
  if is_windows; then ps="& $(hq ps "$(git_bash_exe)") $(hq ps "$script")"; fi
  for a in "$@"; do
    sh="$sh $(hq sh "$a")"
    if is_windows; then ps="$ps $(hq ps "$a")"; fi
  done
  if is_windows; then
    printf 'Hand over (PowerShell):\n%s\nHand over (Git Bash):\n%s\n' "$ps" "$sh"
  else
    printf 'Hand over (zsh or bash):\n%s\n' "$sh"
  fi
}

# ---- test support ------------------------------------------------------------
throwaway_signing_env() {  # TMP NAME -> isolated GnuPG home, key and Git config under TMP
  # Git reaches gpg only through $TMP/bin/gpg, which pins GNUPGHOME: on Windows
  # an exported GNUPGHOME is rewritten to C:/... on its way through git.exe and
  # MSYS gpg then misreads it. The same wrapper fails the Nth signature when
  # FAIL_AT=N, to simulate a touch timeout.
  local tmp=$1 name=$2 key tool real
  export GNUPGHOME="$tmp/g" GIT_CONFIG_NOSYSTEM=1
  export GIT_CONFIG_GLOBAL="$(native_path "$tmp/gitconfig")"
  export SIGN_COUNT="$tmp/count"
  mkdir -p "$GNUPGHOME" "$tmp/bin"
  chmod 700 "$GNUPGHOME" 2>/dev/null || true    # mkdir -m fails under Git for Windows
  gpg --batch -q --passphrase '' --quick-gen-key "$name <$name@invalid>" ed25519 sign never 2>/dev/null
  key=$(gpg --list-secret-keys --with-colons 2>/dev/null | awk -F: '/^fpr/ {print $10; exit}')
  [ -n "$key" ] || { echo "could not create a throwaway GPG key" >&2; return 1; }
  for tool in gpg gpg-connect-agent; do
    real=$(command -v "$tool")
    {
      echo '#!/bin/bash'
      echo "export GNUPGHOME=$(hq sh "$GNUPGHOME")"
      if [ "$tool" = gpg ]; then cat <<'EOF'
for a in "$@"; do
  if [ "$a" = -bsau ] && [ -n "${FAIL_AT:-}" ]; then
    c=$(( $(cat "$SIGN_COUNT" 2>/dev/null || echo 0) + 1 )); echo $c >"$SIGN_COUNT"
    [ "$c" = "$FAIL_AT" ] && { echo "simulated card timeout" >&2; exit 2; }
  fi
done
EOF
      fi
      echo "exec $(hq sh "$real") \"\$@\""
    } >"$tmp/bin/$tool"
    chmod +x "$tmp/bin/$tool"
  done
  cat >"$tmp/gitconfig" <<EOF
[user]
	name = $name
	email = $name@invalid
	signingkey = $key
[gpg]
	program = $(native_path "$tmp/bin/gpg")
[init]
	defaultBranch = main
[core]
	autocrlf = false
[advice]
	detachedHead = false
EOF
}

throwaway_cleanup() {      # TMP -> stop the throwaway agent and say where the scratch is
  if [ "${GNUPGHOME:-}" = "$1/g" ]; then
    gpgconf --kill gpg-agent >/dev/null 2>&1 || true
  fi
  echo "Scratch left at $(native_path "$1") (move it to the Trash when done)."
}

run_handover() {           # FILE [ps|sh] -> run a hand-over command printed in FILE, in that shell
  # Default: the platform's own terminal shell (PowerShell on Windows, zsh on macOS).
  local kind=${2:-} cmd
  if [ -z "$kind" ]; then
    if is_windows && command -v powershell.exe >/dev/null 2>&1; then kind=ps; else kind=sh; fi
  fi
  if [ "$kind" = ps ]; then
    cmd=$(grep -A1 '^Hand over (PowerShell)' "$1" | sed -n 2p)
    [ -n "$cmd" ] || return 3
    printf '%s\nexit $LASTEXITCODE\n' "$cmd" | powershell.exe -NoProfile -NonInteractive -Command -
  else
    cmd=$(grep -E -A1 '^Hand over \((Git Bash|zsh or bash)\)' "$1" | sed -n 2p)
    [ -n "$cmd" ] || return 3
    if ! is_windows && command -v zsh >/dev/null 2>&1; then zsh -c "$cmd"; else bash -c "$cmd"; fi
  fi
}
