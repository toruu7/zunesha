#!/bin/sh
# Installer PATH-integration regression test. Uses a fake prebuilt tarball so
# the real network/source-build paths are never touched.
#
# Covers the shell startup edits added to avoid the "installed but not on
# PATH" trap: bash/zsh/fish files, idempotent re-runs, --no-modify-path,
# spaces/quotes in --prefix and $HOME, CRLF dotfiles, dotfile symlinks,
# failure paths, and uninstall cleanup.
#
# Every installer run happens in a scrubbed environment (env -i) with a fake
# HOME under a temp dir, so the developer's real ZDOTDIR, XDG_CONFIG_HOME and
# dotfiles can never be read or edited.
#
# Usage: sh scripts/test-install.sh
set -eu

REPO=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
I="$REPO/install.sh"
ROOT=$(mktemp -d 2>/dev/null || mktemp -d /tmp/zou-install-test.XXXXXX)
SAFE_PATH=$PATH
PASS=0
FAIL=0
SKIP=0

cleanup() { rm -rf "$ROOT"; }
trap cleanup EXIT
# dash does not run the EXIT trap on signals; turn them into an exit.
trap 'exit 130' INT
trap 'exit 143' TERM

ok() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1" >&2; }
skip() { SKIP=$((SKIP + 1)); printf 'SKIP %s\n' "$1"; }
summary() { printf '\n%s passed, %s failed, %s skipped\n' "$PASS" "$FAIL" "$SKIP"; }
fail() { # $1=label [$2=log file] — fatal: show the installer output, then stop
    bad "$1"
    if [ -n "${2:-}" ] && [ -f "$2" ]; then
        printf -- '--- %s ---\n' "$2" >&2
        sed 's/^/    | /' "$2" >&2
    fi
    summary
    exit 1
}
check() { # $1=label, rest=test command
    label=$1
    shift
    if "$@"; then ok "$label"; else bad "$label"; fi
}

assert_file_has() { # $1=file $2=fixed string $3=label
    if [ -f "$1" ] && grep -Fq "$2" "$1"; then ok "$3"; else bad "$3 ($1 missing: $2)"; fi
}
assert_file_lacks() {
    if [ ! -e "$1" ] || ! grep -Fq "$2" "$1"; then ok "$3"; else bad "$3 ($1 still has: $2)"; fi
}
assert_count() { # $1=file $2=fixed string $3=expected $4=label
    n=$(grep -Fxc "$2" "$1" 2>/dev/null || true)
    if [ "${n:-0}" = "$3" ]; then ok "$4"; else bad "$4 (count ${n:-0}, want $3 in $1)"; fi
}
assert_exists() { if [ -x "$1" ]; then ok "$2"; else bad "$2 ($1 not executable)"; fi }

# Run a command with only the variables the installer needs. Callers may add
# VAR=value overrides before the command; env applies them after the defaults.
#   sandbox HOME [VAR=value ...] command [args ...]
sandbox() {
    home=$1
    shift
    env -i HOME="$home" PATH="$SAFE_PATH" SHELL=/bin/bash \
        XDG_CONFIG_HOME="$home/.config" "$@"
}
run_install() { # $1=home, extra installer flags...
    home=$1
    shift
    sandbox "$home" SHELL="${TEST_SHELL:-/bin/bash}" \
        sh "$I" --tarball "$TARBALL" --prefix "$home/.local" "$@"
}
run_uninstall() { # $1=home, [VAR=value ...]
    home=$1
    shift
    sandbox "$home" "$@" sh "$I" --uninstall --prefix "$home/.local"
}

# Resolve zou from a fresh bash that sources the given startup file(s).
HAVE_BASH=0
command -v bash >/dev/null 2>&1 && HAVE_BASH=1
bash_probe() { # $1=home $2=script; prints the script's output
    env -i HOME="$1" PATH=/usr/bin:/bin bash --noprofile --norc -c "$2" 2>/dev/null || true
}
check_resolves() { # $1=home $2=startup file (relative to home) $3=expected path $4=label
    if [ "$HAVE_BASH" = 0 ]; then skip "$4 (bash not installed)"; return; fi
    found=$(bash_probe "$1" ". \"\$HOME/$2\"; command -v zou")
    if [ "$found" = "$3" ]; then ok "$4"; else bad "$4 (got '$found', want '$3')"; fi
}

# --- fake release ----------------------------------------------------------
PKG="$ROOT/pkg"
mkdir -p "$PKG/web/out"
cat > "$PKG/zou" <<'FAKE'
#!/bin/sh
if [ "${1:-}" = "--version" ]; then
    echo "zou 9.9.9-test"
    exit 0
fi
echo "fake zou $*"
FAKE
chmod 0755 "$PKG/zou"
printf '<!doctype html><title>fake dashboard</title>\n' > "$PKG/web/out/index.html"
tar -czf "$ROOT/zou.tar.gz" -C "$PKG" .
TARBALL="file://$ROOT/zou.tar.gz"

# --- 1. bash: adds both startup files, idempotent, sources cleanly ----------
H="$ROOT/h1"
mkdir -p "$H"
run_install "$H" > "$ROOT/h1.out" 2>&1 || fail "bash install failed" "$ROOT/h1.out"
assert_exists "$H/.local/bin/zou" "bash binary installed"
assert_file_has "$H/.bashrc" "# zou: PATH entry for $H/.local/bin (managed by install.sh)" "bash .bashrc marker"
assert_file_has "$H/.profile" "# zou: PATH entry for $H/.local/bin (managed by install.sh)" "bash .profile marker"
assert_file_has "$H/.bashrc" "$H/.local/bin" "bash .bashrc path"
assert_file_has "$H/.profile" "$H/.local/bin" "bash .profile path"
assert_file_has "$ROOT/h1.out" "added PATH entry to $H/.bashrc" "bash reports .bashrc update"
assert_file_has "$ROOT/h1.out" "reload this shell" "bash reports reload"
assert_file_has "$H/.local/share/zou/install.json" '"version": "9.9.9-test"' "install record records version"
assert_file_has "$H/.local/share/zou/install.json" "\"prefix\": \"$H/.local\"" "install record records prefix"

# Sourcing both files must leave exactly one copy of the directory.
if [ "$HAVE_BASH" = 1 ]; then
    PATH_OUT=$(bash_probe "$H" '. "$HOME/.bashrc"; . "$HOME/.profile"; printf "%s" "$PATH"')
    COUNT=$(printf '%s' "$PATH_OUT" | tr ':' '\n' | grep -Fxc "$H/.local/bin" || true)
    if [ "$COUNT" = 1 ]; then ok "bash startup files are idempotent"; else bad "bash PATH duplicated $COUNT times"; fi
else
    skip "bash startup files are idempotent (bash not installed)"
fi
check_resolves "$H" .profile "$H/.local/bin/zou" "bash .profile resolves zou"

run_install "$H" > "$ROOT/h1b.out" 2>&1 || fail "bash re-install failed" "$ROOT/h1b.out"
assert_count "$H/.bashrc" "# zou: PATH entry for $H/.local/bin (managed by install.sh)" 1 "bash re-run does not duplicate .bashrc"
assert_count "$H/.profile" "# zou: PATH entry for $H/.local/bin (managed by install.sh)" 1 "bash re-run does not duplicate .profile"

run_uninstall "$H" > "$ROOT/h1-un.out" 2>&1 || fail "bash uninstall failed" "$ROOT/h1-un.out"
check "bash uninstall removes binary" test ! -e "$H/.local/bin/zou"
assert_file_lacks "$H/.bashrc" "# zou: PATH entry for $H/.local/bin" "bash uninstall cleans .bashrc"
assert_file_lacks "$H/.profile" "# zou: PATH entry for $H/.local/bin" "bash uninstall cleans .profile"

# --- 2. already on PATH: no startup edit -----------------------------------
H="$ROOT/h2"
mkdir -p "$H"
sandbox "$H" PATH="$H/.local/bin:$SAFE_PATH" \
    sh "$I" --tarball "$TARBALL" --prefix "$H/.local" > "$ROOT/h2.out" 2>&1 || fail "on-PATH install failed" "$ROOT/h2.out"
check "on-PATH install creates no rc files" sh -c '[ ! -e "$1/.bashrc" ] && [ ! -e "$1/.profile" ]' _ "$H"

# --- 3. --no-modify-path ---------------------------------------------------
H="$ROOT/h3"
mkdir -p "$H"
run_install "$H" --no-modify-path > "$ROOT/h3.out" 2>&1 || fail "no-modify-path install failed" "$ROOT/h3.out"
check "--no-modify-path leaves rc files alone" sh -c '[ ! -e "$1/.bashrc" ] && [ ! -e "$1/.profile" ]' _ "$H"
assert_file_has "$ROOT/h3.out" "skipping shell startup edits" "--no-modify-path reports skip"

# --- 4. zsh: both zsh files ------------------------------------------------
H="$ROOT/h4"
mkdir -p "$H"
printf 'existing-zshrc\n' > "$H/.zshrc"
TEST_SHELL=/usr/bin/zsh run_install "$H" > "$ROOT/h4.out" 2>&1 || fail "zsh install failed" "$ROOT/h4.out"
assert_file_has "$H/.zshrc" "existing-zshrc" "zsh preserves existing .zshrc"
assert_file_has "$H/.zshrc" "$H/.local/bin" "zsh .zshrc path"
assert_file_has "$H/.zprofile" "$H/.local/bin" "zsh .zprofile path"
run_uninstall "$H" SHELL=/usr/bin/zsh > "$ROOT/h4-un.out" 2>&1 || fail "zsh uninstall failed" "$ROOT/h4-un.out"
assert_file_lacks "$H/.zshrc" "# zou: PATH entry" "zsh uninstall cleans .zshrc"
assert_file_lacks "$H/.zprofile" "# zou: PATH entry" "zsh uninstall cleans .zprofile"
assert_file_has "$H/.zshrc" "existing-zshrc" "zsh uninstall preserves existing .zshrc"

# --- 4b. zsh ZDOTDIR -------------------------------------------------------
H="$ROOT/h4b"
mkdir -p "$H/zdot"
printf 'existing-zdot-zshrc\n' > "$H/zdot/.zshrc"
sandbox "$H" SHELL=/usr/bin/zsh ZDOTDIR="$H/zdot" \
    sh "$I" --tarball "$TARBALL" --prefix "$H/.local" > "$ROOT/h4b.out" 2>&1 || fail "zsh ZDOTDIR install failed" "$ROOT/h4b.out"
assert_file_has "$H/zdot/.zshrc" "$H/.local/bin" "zsh ZDOTDIR .zshrc path"
assert_file_has "$H/zdot/.zprofile" "$H/.local/bin" "zsh ZDOTDIR .zprofile path"
check "zsh ZDOTDIR does not touch home .zshrc" test ! -e "$H/.zshrc"
run_uninstall "$H" SHELL=/usr/bin/zsh ZDOTDIR="$H/zdot" > "$ROOT/h4b-un.out" 2>&1 || fail "zsh ZDOTDIR uninstall failed" "$ROOT/h4b-un.out"
assert_file_lacks "$H/zdot/.zshrc" "# zou: PATH entry" "zsh ZDOTDIR uninstall cleans .zshrc"
assert_file_has "$H/zdot/.zshrc" "existing-zdot-zshrc" "zsh ZDOTDIR uninstall preserves existing .zshrc"

# --- 5. fish: config.fish uses fish syntax ---------------------------------
H="$ROOT/h5"
mkdir -p "$H/.config/fish"
printf 'set -gx EDITOR vim\n' > "$H/.config/fish/config.fish"
TEST_SHELL=/usr/bin/fish run_install "$H" > "$ROOT/h5.out" 2>&1 || fail "fish install failed" "$ROOT/h5.out"
assert_file_has "$H/.config/fish/config.fish" "set -gx EDITOR vim" "fish preserves existing config"
assert_file_has "$H/.config/fish/config.fish" "contains '$H/.local/bin' \$PATH" "fish config guards PATH"
assert_file_has "$H/.config/fish/config.fish" "set -gx PATH '$H/.local/bin' \$PATH" "fish config prepends PATH"
run_uninstall "$H" SHELL=/usr/bin/fish > "$ROOT/h5-un.out" 2>&1 || fail "fish uninstall failed" "$ROOT/h5-un.out"
assert_file_lacks "$H/.config/fish/config.fish" "# zou: PATH entry" "fish uninstall cleans config.fish"
assert_file_has "$H/.config/fish/config.fish" "set -gx EDITOR vim" "fish uninstall preserves existing config"

# --- 5b. fish XDG_CONFIG_HOME ---------------------------------------------
H="$ROOT/h5b"
XDG="$H/xdg"
mkdir -p "$XDG/fish"
printf 'set -gx EDITOR nano\n' > "$XDG/fish/config.fish"
sandbox "$H" SHELL=/usr/bin/fish XDG_CONFIG_HOME="$XDG" \
    sh "$I" --tarball "$TARBALL" --prefix "$H/.local" > "$ROOT/h5b.out" 2>&1 || fail "fish XDG install failed" "$ROOT/h5b.out"
assert_file_has "$XDG/fish/config.fish" "contains '$H/.local/bin' \$PATH" "fish XDG config guards PATH"
assert_file_has "$XDG/fish/config.fish" "set -gx PATH '$H/.local/bin' \$PATH" "fish XDG config prepends PATH"
check "fish XDG does not touch home config" test ! -e "$H/.config/fish/config.fish"
run_uninstall "$H" SHELL=/usr/bin/fish XDG_CONFIG_HOME="$XDG" > "$ROOT/h5b-un.out" 2>&1 || fail "fish XDG uninstall failed" "$ROOT/h5b-un.out"
assert_file_lacks "$XDG/fish/config.fish" "# zou: PATH entry" "fish XDG uninstall cleans config"
assert_file_has "$XDG/fish/config.fish" "set -gx EDITOR nano" "fish XDG uninstall preserves existing config"

# --- 5c. fish with no config yet: file and directory are created ----------
H="$ROOT/h5c"
mkdir -p "$H"
TEST_SHELL=/usr/bin/fish run_install "$H" > "$ROOT/h5c.out" 2>&1 || fail "fish fresh install failed" "$ROOT/h5c.out"
assert_file_has "$H/.config/fish/config.fish" "set -gx PATH '$H/.local/bin' \$PATH" "fish creates config.fish"

# --- 6. prefix with spaces -------------------------------------------------
H="$ROOT/h6"
mkdir -p "$H"
P="$H/my zou"
sandbox "$H" sh "$I" --tarball "$TARBALL" --prefix "$P" > "$ROOT/h6.out" 2>&1 || fail "space-prefix install failed" "$ROOT/h6.out"
assert_exists "$P/bin/zou" "space-prefix binary installed"
check_resolves "$H" .profile "$P/bin/zou" "space-prefix PATH resolves zou"

# --- 7. prefix with a single quote ----------------------------------------
H="$ROOT/h7"
mkdir -p "$H"
P="$H/o'brien"
sandbox "$H" sh "$I" --tarball "$TARBALL" --prefix "$P" > "$ROOT/h7.out" 2>&1 || fail "quote-prefix install failed" "$ROOT/h7.out"
assert_exists "$P/bin/zou" "quote-prefix binary installed"
check_resolves "$H" .profile "$P/bin/zou" "quote-prefix PATH resolves zou"

# --- 7b. HOME with spaces --------------------------------------------------
H="$ROOT/home with space"
mkdir -p "$H"
run_install "$H" > "$ROOT/h7b.out" 2>&1 || fail "space-HOME install failed" "$ROOT/h7b.out"
assert_exists "$H/.local/bin/zou" "space-HOME binary installed"
check_resolves "$H" .profile "$H/.local/bin/zou" "space-HOME PATH resolves zou"
run_uninstall "$H" > "$ROOT/h7b-un.out" 2>&1 || fail "space-HOME uninstall failed" "$ROOT/h7b-un.out"
assert_file_lacks "$H/.bashrc" "# zou: PATH entry" "space-HOME uninstall cleans .bashrc"

# --- 8. .bash_profile is preferred over .profile ---------------------------
H="$ROOT/h8"
mkdir -p "$H"
printf 'existing-profile\n' > "$H/.profile"
printf 'existing-bash-profile\n' > "$H/.bash_profile"
run_install "$H" > "$ROOT/h8.out" 2>&1 || fail "bash_profile install failed" "$ROOT/h8.out"
assert_file_has "$H/.bash_profile" "$H/.local/bin" "login line goes to .bash_profile"
assert_file_lacks "$H/.profile" "$H/.local/bin" ".profile untouched when .bash_profile exists"
assert_file_has "$H/.bashrc" "$H/.local/bin" ".bashrc still gets the line"

# --- 9. symlinked rc stays a symlink --------------------------------------
H="$ROOT/h9"
mkdir -p "$H/dotfiles"
printf 'existing\n' > "$H/dotfiles/bashrc"
ln -s dotfiles/bashrc "$H/.bashrc"
run_install "$H" > "$ROOT/h9.out" 2>&1 || fail "symlink install failed" "$ROOT/h9.out"
check "symlinked .bashrc stays a symlink" test -L "$H/.bashrc"
assert_file_has "$H/dotfiles/bashrc" "$H/.local/bin" "symlink target gets the path"
run_uninstall "$H" > "$ROOT/h9-un.out" 2>&1 || fail "symlink uninstall failed" "$ROOT/h9-un.out"
check "symlink survives uninstall" test -L "$H/.bashrc"
assert_file_lacks "$H/dotfiles/bashrc" "# zou: PATH entry" "symlink target cleaned on uninstall"

# --- 9b. CRLF startup file without a trailing newline ----------------------
H="$ROOT/h9b"
mkdir -p "$H"
printf '# edited on Windows\r\nexport EDITOR=vi\r\n# no newline at end' > "$H/.profile"
run_install "$H" > "$ROOT/h9b.out" 2>&1 || fail "CRLF install failed" "$ROOT/h9b.out"
assert_file_has "$H/.profile" "# no newline at end" "CRLF .profile keeps its last line"
assert_count "$H/.profile" "# zou: PATH entry for $H/.local/bin (managed by install.sh)" 1 "CRLF .profile marker is on its own line"
check_resolves "$H" .profile "$H/.local/bin/zou" "CRLF .profile resolves zou"
run_uninstall "$H" > "$ROOT/h9b-un.out" 2>&1 || fail "CRLF uninstall failed" "$ROOT/h9b-un.out"
assert_file_lacks "$H/.profile" "# zou: PATH entry" "CRLF uninstall cleans .profile"
assert_file_has "$H/.profile" "export EDITOR=vi" "CRLF uninstall preserves content"

# --- 10. install record includes the requested release tag -----------------
H="$ROOT/h10"
mkdir -p "$H"
run_install "$H" --version v9.9.9 > "$ROOT/h10.out" 2>&1 || fail "tagged install failed" "$ROOT/h10.out"
assert_file_has "$H/.local/share/zou/install.json" '"tag": "v9.9.9"' "install record records tag"
run_uninstall "$H" > "$ROOT/h10-un.out" 2>&1 || fail "tagged uninstall failed" "$ROOT/h10-un.out"
check "uninstall removes install record" test ! -e "$H/.local/share/zou/install.json"

# --- 11. help mentions the opt-out ----------------------------------------
if sh "$I" --help | grep -Fq "no-modify-path"; then ok "help documents --no-modify-path"; else bad "help lacks --no-modify-path"; fi

# --- 12. corrupt tarball fails cleanly (no partial install) ----------------
H="$ROOT/h12"
mkdir -p "$H"
printf 'not a tarball\n' > "$ROOT/garbage.tar.gz"
if sandbox "$H" sh "$I" --tarball "file://$ROOT/garbage.tar.gz" --repo "$ROOT/no-such-repo" \
    --prefix "$H/.local" > "$ROOT/h12.out" 2>&1; then
    bad "corrupt tarball install should fail"
else
    ok "corrupt tarball install exits non-zero"
fi
assert_file_has "$ROOT/h12.out" "not a gzip tarball" "corrupt tarball is reported"
check "corrupt tarball leaves no binary" test ! -e "$H/.local/bin/zou"
check "corrupt tarball leaves rc files alone" test ! -e "$H/.bashrc"

# --- 13. unwritable prefix fails instead of claiming success ---------------
if [ "$(id -u)" = 0 ]; then
    skip "unwritable prefix (running as root)"
else
    H="$ROOT/h13"
    mkdir -p "$H/ro"
    chmod 0555 "$H/ro"
    if sandbox "$H" sh "$I" --tarball "$TARBALL" --repo "$ROOT/no-such-repo" \
        --prefix "$H/ro/p" > "$ROOT/h13.out" 2>&1; then
        bad "unwritable prefix install should fail"
    else
        ok "unwritable prefix install exits non-zero"
    fi
    assert_file_lacks "$ROOT/h13.out" "installed prebuilt binary" "unwritable prefix is not reported as installed"
    chmod 0755 "$H/ro"
fi

summary
[ "$FAIL" = 0 ] || exit 1
