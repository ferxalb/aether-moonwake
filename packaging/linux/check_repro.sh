#!/bin/sh
# Check that the release archive is reproducible: build it twice from two separate copies of the committed sources
# (different absolute paths, empty Zig caches) and compare the SHA-256 of the archives.
#
#   sh packaging/linux/check_repro.sh
set -eu
REPO=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT INT TERM
SOURCE_DATE_EPOCH=$(git -C "$REPO" log -1 --format=%ct)
export SOURCE_DATE_EPOCH
OPENDIVE_COMMIT=$(git -C "$REPO" rev-parse --short=12 HEAD)
[ -z "$(git -C "$REPO" status --porcelain)" ] || OPENDIVE_COMMIT="$OPENDIVE_COMMIT-dirty"
export OPENDIVE_COMMIT
for n in a b; do
    mkdir -p "$WORK/$n/src-$n"
    # The working tree (tracked and new, non-ignored files) so uncommitted release changes are included.
    (cd "$REPO" && git ls-files -z --cached --others --exclude-standard | xargs -0 tar -cf - ) | tar -xf - -C "$WORK/$n/src-$n"
    ZIG_GLOBAL_CACHE_DIR="$WORK/$n/zig-cache" ZIG_LOCAL_CACHE_DIR="$WORK/$n/zig-local" \
        sh "$WORK/$n/src-$n/packaging/linux/dist.sh" "" "$WORK/$n/out" > "$WORK/$n/log" 2>&1 || { cat "$WORK/$n/log"; exit 1; }
done
a=$(cd "$WORK/a/out" && sha256sum ./*.tar.gz | cut -d' ' -f1)
b=$(cd "$WORK/b/out" && sha256sum ./*.tar.gz | cut -d' ' -f1)
echo "build a: $a"
echo "build b: $b"
[ "$a" = "$b" ] && echo "REPRODUCIBLE" || {
    echo "NOT REPRODUCIBLE; differing files:"
    for n in a b; do mkdir -p "$WORK/$n/x" && tar -xzf "$WORK/$n/out/"*.tar.gz -C "$WORK/$n/x"; done
    (cd "$WORK/a/x" && find . -type f) | while IFS= read -r f; do
        cmp -s "$WORK/a/x/$f" "$WORK/b/x/$f" || {
            echo "  $f"
            case $f in *.a) for n in a b; do mkdir -p "$WORK/$n/m" && (cd "$WORK/$n/m" && rm -f ./* && zig ar x "$WORK/$n/x/$f"); done
                for m in "$WORK/a/m/"*; do cmp -s "$m" "$WORK/b/m/${m##*/}" || echo "    member ${m##*/}"; done ;; esac
        }
    done
    exit 1
}
if [ -f "$REPO/dist/SHA256SUMS" ]; then
    if grep -q "$a" "$REPO/dist/SHA256SUMS"; then echo "matches dist/SHA256SUMS"; else echo "differs from dist/SHA256SUMS (rebuild dist/ from the same tree)"; exit 1; fi
fi
