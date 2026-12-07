#!/bin/sh
# bump-version.sh — bump the one version shared by the Rust workspace and the
# dashboard, using semantic versioning.
#
# Usage:
#   sh scripts/bump-version.sh [--release] major|minor|patch
#   sh scripts/bump-version.sh [--release] X.Y.Z
#
# The source of truth is [workspace.package].version in Cargo.toml. This
# script also keeps Cargo.lock and the web package manifests in sync. All
# four files are rewritten to temp files and checked first, then moved into
# place together, so a failed run leaves nothing half-bumped.
#
# Without --release it prints the commit/tag/push commands. With --release it
# also commits "release: vX.Y.Z" and creates the tag. It never pushes.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
CARGO="$ROOT/Cargo.toml"
PACKAGE_JSON="$ROOT/web/package.json"
PACKAGE_LOCK="$ROOT/web/package-lock.json"
CARGO_LOCK="$ROOT/Cargo.lock"
FILES="Cargo.toml Cargo.lock web/package.json web/package-lock.json"
RELEASE_BRANCH=master

TMPS=""
cleanup() { for t in $TMPS; do rm -f "$t"; done; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

die() { printf 'bump-version.sh: error: %s\n' "$1" >&2; exit 1; }
warn() { printf 'bump-version.sh: warning: %s\n' "$1" >&2; }

usage() {
    cat <<'EOF'
Usage: sh scripts/bump-version.sh [--release] major|minor|patch
       sh scripts/bump-version.sh [--release] X.Y.Z

major  breaking changes
minor  new features / behavior
patch  fixes, docs, tests, housekeeping

--release  also commit "release: vX.Y.Z" and create the tag (never pushes)
EOF
}

RELEASE=0
BUMP=""
for arg do
    case "$arg" in
        -h|--help) usage; exit 0 ;;
        --release) RELEASE=1 ;;
        -*) usage >&2; exit 2 ;;
        *) [ -z "$BUMP" ] || { usage >&2; exit 2; }; BUMP=$arg ;;
    esac
done
[ -n "$BUMP" ] || { usage >&2; exit 2; }

for f in "$CARGO" "$PACKAGE_JSON" "$PACKAGE_LOCK" "$CARGO_LOCK"; do
    [ -f "$f" ] || die "missing $f"
    # Every match below is on exact lines; CRLF would make them all miss.
    if ! tr -d '\r' < "$f" | cmp -s - "$f"; then
        die "$f has CRLF line endings; run: git add --renormalize . && git checkout -- ."
    fi
done

# Strict X.Y.Z: three dot-separated numbers, no leading zeros (semver).
is_semver() {
    printf '%s\n' "$1" | grep -Eq '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
}
# Succeeds when $1 > $2 (both X.Y.Z).
version_gt() {
    awk -v a="$1" -v b="$2" 'BEGIN {
        split(a, x, "."); split(b, y, ".")
        for (i = 1; i <= 3; i++) {
            if (x[i] + 0 > y[i] + 0) exit 0
            if (x[i] + 0 < y[i] + 0) exit 1
        }
        exit 1
    }'
}

# --- current and new version -----------------------------------------------
CURRENT=$(awk '
    /^\[workspace\.package\][ \t]*$/ { in_package = 1; next }
    /^\[/ { in_package = 0 }
    in_package && /^version = "/ {
        value = $0
        sub(/^version = "/, "", value)
        sub(/"$/, "", value)
        print value
        exit
    }
' "$CARGO")
[ -n "$CURRENT" ] || die "could not find [workspace.package].version in $CARGO"
is_semver "$CURRENT" || die "current version is not X.Y.Z: $CURRENT"

OLD_MAJOR=${CURRENT%%.*}
REST=${CURRENT#*.}
OLD_MINOR=${REST%%.*}
OLD_PATCH=${REST#*.}

case "$BUMP" in
    major) NEW="$((OLD_MAJOR + 1)).0.0" ;;
    minor) NEW="$OLD_MAJOR.$((OLD_MINOR + 1)).0" ;;
    patch) NEW="$OLD_MAJOR.$OLD_MINOR.$((OLD_PATCH + 1))" ;;
    *)
        BUMP=${BUMP#v}
        is_semver "$BUMP" || die "invalid version or bump: $BUMP (use major|minor|patch|X.Y.Z)"
        NEW=$BUMP
        ;;
esac
[ "$NEW" != "$CURRENT" ] || die "version is already $CURRENT"
version_gt "$NEW" "$CURRENT" || die "new version $NEW is not greater than $CURRENT"

# --- git pre-flight ----------------------------------------------------------
IN_GIT=0
if git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    IN_GIT=1
    # shellcheck disable=SC2086
    git -C "$ROOT" diff --quiet HEAD -- $FILES \
        || die "uncommitted changes in the version files; commit or stash them first"
    if git -C "$ROOT" rev-parse -q --verify "refs/tags/v$NEW" >/dev/null; then
        die "tag v$NEW already exists"
    fi
    BRANCH=$(git -C "$ROOT" symbolic-ref --short -q HEAD || echo "(detached)")
    if [ "$BRANCH" != "$RELEASE_BRANCH" ]; then
        warn "on branch $BRANCH, not $RELEASE_BRANCH; release tags are pushed from $RELEASE_BRANCH"
    fi
    if [ "$RELEASE" = 1 ] && ! git -C "$ROOT" diff --cached --quiet; then
        die "--release needs an empty index (other staged changes would be committed)"
    fi
elif [ "$RELEASE" = 1 ]; then
    die "--release needs a git checkout"
fi

# --- rewrite into temp files -------------------------------------------------
tmp_for() { t="$1.bump.$$"; TMPS="$TMPS $t"; printf '%s' "$t"; }
# Number of lines that differ between two files (lines only in $2).
changed_lines() { diff "$1" "$2" | grep -c '^>' || true; }

CARGO_TMP=$(tmp_for "$CARGO")
awk -v old="version = \"$CURRENT\"" -v new="version = \"$NEW\"" '
    /^\[workspace\.package\][ \t]*$/ { in_package = 1; print; next }
    /^\[/ { in_package = 0 }
    in_package && !done && $0 == old { print new; done = 1; next }
    { print }
' "$CARGO" > "$CARGO_TMP" || die "could not rewrite $CARGO"

PACKAGE_JSON_TMP=$(tmp_for "$PACKAGE_JSON")
awk -v old="  \"version\": \"$CURRENT\"," -v new="  \"version\": \"$NEW\"," '
    !done && $0 == old { print new; done = 1; next }
    { print }
' "$PACKAGE_JSON" > "$PACKAGE_JSON_TMP" || die "could not rewrite $PACKAGE_JSON"

# package-lock.json has the version twice: the top-level metadata and the
# root package entry under `"packages": { "": { ... } }`. Target those two
# positions so a dependency that happens to share the version is not changed.
PACKAGE_LOCK_TMP=$(tmp_for "$PACKAGE_LOCK")
awk -v old="$CURRENT" -v new="$NEW" '
    !top && $0 == "  \"version\": \"" old "\"," {
        print "  \"version\": \"" new "\","
        top = 1
        next
    }
    /^    "": \{/ { in_root = 1; print; next }
    in_root && $0 == "      \"version\": \"" old "\"," {
        print "      \"version\": \"" new "\","
        in_root = 0
        next
    }
    { print }
' "$PACKAGE_LOCK" > "$PACKAGE_LOCK_TMP" || die "could not rewrite $PACKAGE_LOCK"

# Cargo.lock: bump every workspace package without invoking a build.
# Workspace (path) packages are the [[package]] blocks with no `source =`
# line; registry and git dependencies always have one.
CARGO_LOCK_TMP=$(tmp_for "$CARGO_LOCK")
awk -v old="version = \"$CURRENT\"" -v new="version = \"$NEW\"" '
    function flush(   i) {
        for (i = 1; i <= n; i++) {
            if (!has_source && block[i] == old) block[i] = new
            print block[i]
        }
        n = 0; has_source = 0
    }
    /^\[\[package\]\]$/ { flush(); in_block = 1 }
    in_block {
        block[++n] = $0
        if ($0 ~ /^source = /) has_source = 1
        if ($0 == "") { flush(); in_block = 0 }
        next
    }
    { print }
    END { flush() }
' "$CARGO_LOCK" > "$CARGO_LOCK_TMP" || die "could not rewrite $CARGO_LOCK"

# --- verify before touching anything ----------------------------------------
n=$(changed_lines "$CARGO" "$CARGO_TMP")
[ "$n" = 1 ] || die "expected 1 changed line in Cargo.toml, got $n"
n=$(changed_lines "$PACKAGE_JSON" "$PACKAGE_JSON_TMP")
[ "$n" = 1 ] || die "expected 1 changed line in web/package.json (is its version $CURRENT?), got $n"
n=$(changed_lines "$PACKAGE_LOCK" "$PACKAGE_LOCK_TMP")
[ "$n" = 2 ] || die "expected 2 changed lines in web/package-lock.json (is its version $CURRENT?), got $n"
n=$(changed_lines "$CARGO_LOCK" "$CARGO_LOCK_TMP")
CRATES=$(awk '/^members = \[/ { m = 1; next } m && /^\]/ { exit } m && /"/ { c++ } END { print c + 0 }' "$CARGO")
[ "$n" = "$CRATES" ] || die "expected $CRATES changed lines in Cargo.lock (one per workspace member), got $n; run cargo update --workspace first"

mv "$CARGO_TMP" "$CARGO"
mv "$PACKAGE_JSON_TMP" "$PACKAGE_JSON"
mv "$PACKAGE_LOCK_TMP" "$PACKAGE_LOCK"
mv "$CARGO_LOCK_TMP" "$CARGO_LOCK"

printf '✔ bumped %s → %s\n' "$CURRENT" "$NEW"

if [ "$RELEASE" = 1 ]; then
    # shellcheck disable=SC2086
    git -C "$ROOT" add -- $FILES
    git -C "$ROOT" commit -q -m "release: v$NEW"
    git -C "$ROOT" tag "v$NEW"
    printf '✔ committed and tagged v%s\n' "$NEW"
    printf '\nNext:\n'
    printf '  git push origin %s v%s\n' "$RELEASE_BRANCH" "$NEW"
    exit 0
fi

printf '\nNext:\n'
if [ "$IN_GIT" = 1 ]; then
    printf '  git add %s\n' "$FILES"
fi
printf '  git commit -m "release: v%s"\n' "$NEW"
printf '  git tag v%s\n' "$NEW"
printf '  git push origin %s v%s\n' "$RELEASE_BRANCH" "$NEW"
