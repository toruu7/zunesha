#!/bin/sh
# Regression test for scripts/bump-version.sh. Runs against a throwaway git
# repo seeded with copies of the real version files, so the checkout is never
# touched.
#
# Usage: sh scripts/test-bump-version.sh
set -eu

REPO=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
ROOT=$(mktemp -d 2>/dev/null || mktemp -d /tmp/zou-bump-test.XXXXXX)
PASS=0
FAIL=0

cleanup() { rm -rf "$ROOT"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

ok() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1" >&2; }

CURRENT=$(awk '/^\[workspace\.package\]/ { p = 1; next } /^\[/ { p = 0 }
    p && /^version = "/ { gsub(/^version = "|"$/, ""); print; exit }' "$REPO/Cargo.toml")
MAJOR=${CURRENT%%.*}
REST=${CURRENT#*.}
MINOR=${REST%%.*}
PATCH=${REST#*.}

# Fresh fixture repo: $W
fixture() {
    W="$ROOT/w$1"
    mkdir -p "$W/scripts" "$W/web"
    cp "$REPO/scripts/bump-version.sh" "$W/scripts/"
    cp "$REPO/Cargo.toml" "$REPO/Cargo.lock" "$W/"
    cp "$REPO/web/package.json" "$REPO/web/package-lock.json" "$W/web/"
    git -C "$W" init -q -b master
    # Keep the developer's global autocrlf/safecrlf from rewriting fixtures.
    git -C "$W" config core.autocrlf false
    git -C "$W" config core.safecrlf false
    git -C "$W" -c user.name=t -c user.email=t@example.invalid add -A
    git -C "$W" -c user.name=t -c user.email=t@example.invalid commit -q -m init
}
bump() { sh "$W/scripts/bump-version.sh" "$@" > "$W.out" 2>&1; }
expect_ok() { # $1=label, rest=args
    label=$1; shift
    if bump "$@"; then ok "$label"; else bad "$label"; sed 's/^/    | /' "$W.out" >&2; fi
}
expect_fail() { # $1=label $2=message fragment, rest=args
    label=$1; msg=$2; shift 2
    before=$(cd "$W" && cksum Cargo.toml Cargo.lock web/package.json web/package-lock.json)
    if bump "$@"; then
        bad "$label (succeeded)"
    elif ! grep -Fq "$msg" "$W.out"; then
        bad "$label (missing '$msg')"; sed 's/^/    | /' "$W.out" >&2
    elif [ "$before" != "$(cd "$W" && cksum Cargo.toml Cargo.lock web/package.json web/package-lock.json)" ]; then
        bad "$label (files changed)"
    else
        ok "$label"
    fi
}
has_version() { # $1=label $2=version
    v=$2
    if grep -Fxq "version = \"$v\"" "$W/Cargo.toml" \
        && [ "$(grep -Fxc "  \"version\": \"$v\"," "$W/web/package.json")" = 1 ] \
        && [ "$(grep -Ec "^ +\"version\": \"$v\",$" "$W/web/package-lock.json")" -ge 2 ] \
        && [ "$(awk -v v="version = \"$v\"" '/^name = "zunesha-/ { getline l; if (l == v) c++ } END { print c + 0 }' "$W/Cargo.lock")" = 3 ]; then
        ok "$1"
    else
        bad "$1"
    fi
}

# --- bumps -------------------------------------------------------------------
fixture 1
expect_ok "patch bump succeeds" patch
has_version "patch bump updates all four files" "$MAJOR.$MINOR.$((PATCH + 1))"
if [ "$(git -C "$W" diff --numstat | awk '{ s += $1 } END { print s }')" = 7 ]; then
    ok "patch bump changes exactly 7 lines"
else
    bad "patch bump changed unexpected lines"; git -C "$W" diff --stat >&2
fi

fixture 2
expect_ok "minor bump succeeds" minor
has_version "minor bump updates all four files" "$MAJOR.$((MINOR + 1)).0"

fixture 3
expect_ok "major bump succeeds" major
has_version "major bump updates all four files" "$((MAJOR + 1)).0.0"

fixture 4
expect_ok "explicit v-prefixed version succeeds" "v$((MAJOR + 7)).0.0"
has_version "explicit version is applied" "$((MAJOR + 7)).0.0"

# --- rejected input ------------------------------------------------------------
fixture 5
expect_fail "rejects two-part version" "invalid version" "$((MAJOR + 1)).0"
expect_fail "rejects four-part version" "invalid version" "$((MAJOR + 1)).0.0.0"
expect_fail "rejects leading zeros" "invalid version" "0$((MAJOR + 1)).0.0"
expect_fail "rejects same version" "already" "$CURRENT"
expect_fail "rejects downgrade" "not greater" "0.0.1"
expect_fail "rejects unknown flag" "Usage" --frobnicate

# --- pre-flight --------------------------------------------------------------
fixture 6
git -C "$W" tag "v$MAJOR.$MINOR.$((PATCH + 1))"
expect_fail "rejects existing tag" "already exists" patch

fixture 7
printf '\n' >> "$W/web/package.json"
expect_fail "rejects dirty version files" "uncommitted changes" patch

fixture 8
awk '{ printf "%s\r\n", $0 }' "$W/web/package.json" > "$W/pj" && mv "$W/pj" "$W/web/package.json"
git -C "$W" -c user.name=t -c user.email=t@example.invalid commit -qam crlf
expect_fail "rejects CRLF files" "CRLF" patch

fixture 9
sed "s/\"version\": \"$CURRENT\"/\"version\": \"9.9.9\"/" "$W/web/package.json" > "$W/pj" && mv "$W/pj" "$W/web/package.json"
git -C "$W" -c user.name=t -c user.email=t@example.invalid commit -qam drift
expect_fail "rejects drifted package.json, leaves files untouched" "web/package.json" patch

# --- --release -----------------------------------------------------------------
fixture 10
git -C "$W" config user.name t
git -C "$W" config user.email t@example.invalid
expect_ok "--release succeeds" --release patch
NEXT="$MAJOR.$MINOR.$((PATCH + 1))"
if [ "$(git -C "$W" log -1 --format=%s)" = "release: v$NEXT" ] \
    && git -C "$W" rev-parse -q --verify "refs/tags/v$NEXT" >/dev/null \
    && git -C "$W" diff --quiet HEAD; then
    ok "--release commits and tags"
else
    bad "--release did not commit and tag"
fi

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ] || exit 1
