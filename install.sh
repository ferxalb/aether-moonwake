#!/bin/sh
# AETHER Moonwake Installer & Self-Updater (POSIX sh; zero dependencies beyond curl/wget + tar)
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/ferxalb/aether-moonwake/main/install.sh | sh
#   sh install.sh [OPTIONS]
#
# Options:
#   --channel <preview|stable>  Release channel (default: preview)
#   --version <ver>             Install exact version (e.g. v0.0.1.rc-01 or 0.0.1)
#   --prefix <dir>              Install prefix (default: ~/.local or $MOONWAKE_PREFIX)
#   --app-dir <dir>             macOS: folder for Moonwake.app (default: ~/Applications with the default prefix)
#   --arch <arm64|x86_64>       Override detected CPU architecture
#   --repo <owner/name>         GitHub repository (default: ferxalb/aether-moonwake)
#   --from-archive <file>       Install offline from a local .tar.gz archive
#   --sha256sums <file>         Optional local SHA256SUMS file for --from-archive
#   --update                    Update existing installation (self-updates installer first)
#   --check                     Check if an update is available (exit 0=current, 10=available)
#   --rollback                  Restore the previous version saved before the last upgrade
#   --force                     Reinstall even if already on the target version
#   --quiet, -q                 Reduce output
#   --yes, -y                   Non-interactive mode
#   -h, --help                  Show this help message
set -eu
umask 022

REPO="${MOONWAKE_REPO:-ferxalb/aether-moonwake}"
PREFIX="${MOONWAKE_PREFIX:-${HOME:-}/.local}"
CHANNEL="${MOONWAKE_CHANNEL:-preview}"
VERSION="${MOONWAKE_VERSION:-}"
ARCH_OVERRIDE="${MOONWAKE_ARCH:-}"
FROM_ARCHIVE="" ; LOCAL_SUMS="" ; MODE="install"
FORCE=0 ; QUIET=0 ; YES=0 ; REEXEC=0 ; CHANNEL_SET=0 ; REPO_SET=0

log()  { [ "$QUIET" -eq 1 ] && return 0; printf '%s\n' "$*"; }
info() { [ "$QUIET" -eq 1 ] && return 0; printf '==> %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in --*=*) o="${1%%=*}"; v="${1#*=}"; shift; set -- "$o" "$v" "$@" ;; esac # --opt=value -> --opt value
    case "$1" in
        --channel)        [ $# -ge 2 ] || die "--channel requires a value"; CHANNEL="$2"; CHANNEL_SET=1; shift 2 ;;
        --version)        [ $# -ge 2 ] || die "--version requires a value"; VERSION="$2"; shift 2 ;;
        --prefix)         [ $# -ge 2 ] || die "--prefix requires a directory"; PREFIX="$2"; shift 2 ;;
        --app-dir)        [ $# -ge 2 ] || die "--app-dir requires a directory"; MOONWAKE_APP_DIR="$2"; export MOONWAKE_APP_DIR; shift 2 ;;
        --arch)           [ $# -ge 2 ] || die "--arch requires a value"; ARCH_OVERRIDE="$2"; shift 2 ;;
        --repo)           [ $# -ge 2 ] || die "--repo requires owner/name"; REPO="$2"; REPO_SET=1; shift 2 ;;
        --from-archive)   [ $# -ge 2 ] || die "--from-archive requires a path"; FROM_ARCHIVE="$2"; shift 2 ;;
        --sha256sums)     [ $# -ge 2 ] || die "--sha256sums requires a path"; LOCAL_SUMS="$2"; shift 2 ;;
        --update)         MODE="update"; shift ;;
        --check)          MODE="check"; shift ;;
        --rollback)       MODE="rollback"; shift ;;
        --force)          FORCE=1; shift ;;
        --quiet|-q)       QUIET=1; shift ;;
        --yes|-y)         YES=1; shift ;;
        --_reexec)        REEXEC=1; shift ;;
        -h|--help)        sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)                die "unknown argument: $1 (try --help)" ;;
    esac
done

case "$PREFIX" in /*) ;; *) die "--prefix must be an absolute path (got '$PREFIX')" ;; esac
case "$CHANNEL" in preview|stable) ;; *) die "--channel must be 'preview' or 'stable'" ;; esac
case "${MOONWAKE_APP_DIR:-/}" in /*) ;; *) die "--app-dir must be an absolute path (got '$MOONWAKE_APP_DIR')" ;; esac

MANIFEST_DIR="$PREFIX/share/moonwake"
MANIFEST="$MANIFEST_DIR/install-manifest.txt"
META_FILE="$MANIFEST_DIR/install-meta.env"
ROLLBACK_DIR="$MANIFEST_DIR/.rollback"
LEGACY_APP_DIR="$PREFIX/lib/moonwake/Moonwake.app" # where earlier installers put the bundle (hidden from Spotlight)
INSTALLED_SELF="$MANIFEST_DIR/install.sh"

META_VERSION="" ; META_CHANNEL="" ; META_REPO="" ; META_APP_DIR=""
load_meta() {
    [ -f "$META_FILE" ] && while IFS='=' read -r k v; do
        case "$k" in VERSION) META_VERSION="$v" ;; CHANNEL) META_CHANNEL="$v" ;; REPO) META_REPO="$v" ;; APP_DIR) META_APP_DIR="$v" ;; esac
    done < "$META_FILE"
    [ "$CHANNEL_SET" -eq 0 ] && [ -n "$META_CHANNEL" ] && CHANNEL="$META_CHANNEL"
    [ "$REPO_SET" -eq 0 ] && [ -n "$META_REPO" ] && REPO="$META_REPO"
    # macOS: the binary lives in APP_DIR and bin/moonwake links to it. ~/Applications is indexed by Spotlight and Launchpad.
    if [ -n "${MOONWAKE_APP_DIR:-}" ]; then APP_DIR="${MOONWAKE_APP_DIR%/}/Moonwake.app"
    elif case "$META_APP_DIR" in /*/Moonwake.app) true ;; *) false ;; esac; then APP_DIR="$META_APP_DIR"
    elif [ "$PREFIX" = "${HOME:-}/.local" ]; then APP_DIR="$HOME/Applications/Moonwake.app"
    else APP_DIR="$LEGACY_APP_DIR"; fi
}

detect_target() {
    case "$(uname -s)" in
        Darwin) OS="macos" ;;
        Linux)  OS="linux" ;;
        *)      die "unsupported OS: $(uname -s) (supported: macOS, Linux)" ;;
    esac
    [ -n "$ARCH_OVERRIDE" ] && ARCH="$ARCH_OVERRIDE" || {
        case "$(uname -m)" in
            arm64|aarch64) ARCH="arm64" ;;
            x86_64|amd64)  ARCH="x86_64" ;;
            *)             die "unsupported architecture: $(uname -m)" ;;
        esac
        # On Apple Silicon under Rosetta 2, prefer native arm64 unless --arch was given.
        if [ "$OS" = "macos" ] && [ "$ARCH" = "x86_64" ] && command -v sysctl >/dev/null 2>&1; then
            [ "$(sysctl -n sysctl.proc_translated 2>/dev/null || echo 0)" = "1" ] && ARCH="arm64"
        fi
    }
    case "$OS-$ARCH" in
        macos-arm64|macos-x86_64|linux-x86_64) TARGET="$OS-$ARCH" ;;
        *) die "no prebuilt release for $OS-$ARCH (supported: macos-arm64, macos-x86_64, linux-x86_64)" ;;
    esac
}

sha256_file() {
    if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print $1}'
    elif command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'
    elif command -v openssl >/dev/null 2>&1; then openssl dgst -sha256 "$1" | awk '{print $NF}'
    else die "need shasum, sha256sum, or openssl for SHA-256 verification"
    fi
}

http_get() { # http_get <url> <out_file> [accept]
    url="$1"; out="$2"; accept="${3:-application/octet-stream}"
    tok="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
    if command -v curl >/dev/null 2>&1; then
        set -- --proto '=https' --tlsv1.2 -sSfL --connect-timeout 15 --max-time 300 --retry 3 --retry-delay 2 \
            -H "Accept: $accept" -H "User-Agent: moonwake-installer" -o "$out"
        [ -n "$tok" ] && set -- "$@" -H "Authorization: Bearer $tok"
        curl "$@" "$url"
    elif command -v wget >/dev/null 2>&1; then
        set -- -q --https-only --timeout=30 --tries=3 \
            --header="Accept: $accept" --header="User-Agent: moonwake-installer" -O "$out"
        [ -n "$tok" ] && set -- "$@" --header="Authorization: Bearer $tok"
        wget "$@" "$url"
    else
        die "neither curl nor wget is installed"
    fi
}

# Pure POSIX awk parser for GitHub Releases JSON (no jq/python required).
parse_release_tag() { # parse_release_tag <json_file> <channel>
    awk -v ch="$2" '
    BEGIN { RS = ","; tag = ""; draft = ""; pre = ""; found = 0 }
    {
        if (match($0, /"tag_name"[[:space:]]*:[[:space:]]*"[^"]+"/)) {
            s = substr($0, RSTART, RLENGTH)
            sub(/^"tag_name"[[:space:]]*:[[:space:]]*"/, "", s); sub(/"$/, "", s)
            if (tag != "" && draft != "true" && (ch == "preview" || pre != "true")) {
                print tag; found = 1; exit 0
            }
            tag = s; draft = ""; pre = ""
        }
        if (match($0, /"(draft|prerelease)"[[:space:]]*:[[:space:]]*(true|false)/)) {
            s = substr($0, RSTART, RLENGTH); v = (s ~ /true$/) ? "true" : "false"; if (s ~ /^"draft"/) draft = v; else pre = v
        }
    }
    END { if (!found && tag != "" && draft != "true" && (ch == "preview" || pre != "true")) print tag }' "$1"
}

valid_version_token() {
    case "$1" in
        ""|*..*|*/*|*\\*|*[!A-Za-z0-9._+-]*) return 1 ;;
        *) return 0 ;;
    esac
}

resolve_version() {
    if [ -n "$VERSION" ]; then
        TAG="v${VERSION#v}"; VER="${VERSION#v}"
        valid_version_token "$VER" || die "invalid version string: '$VERSION'"
        return 0
    fi
    api_json="$WORK/releases.json"
    [ "$CHANNEL" = "stable" ] && api_url="https://api.github.com/repos/$REPO/releases/latest" \
        || api_url="https://api.github.com/repos/$REPO/releases?per_page=20"
    http_get "$api_url" "$api_json" "application/vnd.github+json" \
        || die "failed to query GitHub releases for $REPO ($CHANNEL channel)"
    TAG=$(parse_release_tag "$api_json" "$CHANNEL")
    [ -n "$TAG" ] || die "no published release found on '$CHANNEL' channel for $REPO"
    VER="${TAG#v}"
    valid_version_token "$VER" || die "unsafe release tag from API: '$TAG'"
}

lookup_checksum() { awk -v f="$2" '($2 == f || $2 == ("*" f) || $2 == ("./" f)) { print $1; exit }' "$1"; }

verify_sha256() { # verify_sha256 <file> <sums_file> <expected_name>
    expected=$(lookup_checksum "$2" "$3")
    [ -n "$expected" ] || die "checksum entry for '$3' not found in SHA256SUMS"
    actual=$(sha256_file "$1")
    [ "$actual" = "$expected" ] || die "SHA-256 mismatch for $3 (expected $expected, got $actual)"
}

check_tar_safety() {
    tar -tzf "$1" | awk '
        /^\// { print "unsafe absolute path: " $0 > "/dev/stderr"; exit 1 }
        /(^|\/)\.\.(\/|$)/ { print "unsafe traversal path: " $0 > "/dev/stderr"; exit 1 }
    ' || die "archive failed safety check: $1"
    tar -tvzf "$1" | awk '
        /^[bcps]/ { print "unsafe special file in archive: " $0 > "/dev/stderr"; exit 1 }
        /^[lh]/ {
            if ($0 ~ /->[[:space:]]*\// || $0 ~ /link to[[:space:]]*\//) {
                print "unsafe absolute link target: " $0 > "/dev/stderr"; exit 1
            }
            if ($0 ~ /->[[:space:]]*([^[:space:]]*\/)?\.\.\/.*\.\./) {
                print "unsafe deep traversal link target: " $0 > "/dev/stderr"; exit 1
            }
        }
    ' || die "archive failed safety check: $1"
}

installed_version() {
    if [ -x "$PREFIX/bin/moonwake" ]; then "$PREFIX/bin/moonwake" version 2>/dev/null | awk '{print $2}' || true
    elif [ -n "$META_VERSION" ]; then printf '%s\n' "$META_VERSION"
    fi
}

# The bundle bin/moonwake links into now, wherever an earlier install put it (empty if none).
linked_app() {
    l=$(readlink "$PREFIX/bin/moonwake" 2>/dev/null || true)
    case "$l" in /*/Moonwake.app/Contents/MacOS/moonwake) printf '%s\n' "${l%/Contents/MacOS/moonwake}" ;; esac
}

# atomic_copy <mode> <src> <dst>: replace dst in one rename, so a reader never sees a partial file.
atomic_copy() { cp "$2" "$3.tmp.$$" && chmod "$1" "$3.tmp.$$" && mv -f "$3.tmp.$$" "$3"; }

# install_app <src.app> [old.app]: swap the bundle whole (a partial copy breaks its signature), link it, drop old.app.
# APP_DIR becomes a physical path first, and old.app is compared physically: "~/Applications/." is the same folder.
install_app() {
    mkdir -p "$(dirname -- "$APP_DIR")" "$PREFIX/bin" && APP_DIR="$(cd -- "$(dirname -- "$APP_DIR")" && pwd -P)/Moonwake.app" || return 1
    rm -rf -- "$APP_DIR.tmp.$$" "$APP_DIR.old.$$" && cp -Rp "$1" "$APP_DIR.tmp.$$" || return 1; xattr -dr com.apple.quarantine "$APP_DIR.tmp.$$" 2>/dev/null || true
    if [ -d "$APP_DIR" ]; then mv "$APP_DIR" "$APP_DIR.old.$$"; fi
    mv "$APP_DIR.tmp.$$" "$APP_DIR" && rm -rf -- "$APP_DIR.old.$$"
    ln -sfn "$APP_DIR/Contents/MacOS/moonwake" "$PREFIX/bin/moonwake.tmp.$$" && mv -f "$PREFIX/bin/moonwake.tmp.$$" "$PREFIX/bin/moonwake" || return 1
    [ -d "${2:-}" ] && [ "$(cd -- "$2" && pwd -P)" != "$(cd -- "$APP_DIR" && pwd -P)" ] || return 0
    case "$2" in /*/Moonwake.app) rm -rf -- "$2"; rmdir -- "$PREFIX/lib/moonwake" 2>/dev/null || true ;; esac
}

restore_rollback_files() {
    if [ -d "$ROLLBACK_DIR/Moonwake.app" ]; then
        install_app "$ROLLBACK_DIR/Moonwake.app" "$(linked_app)" || return 1
    else # the restored release predates the app bundle: drop the bundle in use, wherever it is, once replaced
        cur_app=$(linked_app); atomic_copy 755 "$ROLLBACK_DIR/bin/moonwake" "$PREFIX/bin/moonwake" || return 1
        if [ -n "$cur_app" ]; then rm -rf -- "$cur_app"; fi
    fi
    if [ -f "$ROLLBACK_DIR/install-manifest.txt" ]; then # list the bundle where it is now, not where the snapshot had it
        a=$(linked_app); { grep -v '/Moonwake\.app/' "$ROLLBACK_DIR/install-manifest.txt" || true; [ -z "$a" ] || find "$a" -type f | LC_ALL=C sort; } > "$MANIFEST"
    fi
    [ -f "$ROLLBACK_DIR/install-meta.env" ] || return 0
    grep -v '^APP_DIR=' "$ROLLBACK_DIR/install-meta.env" > "$META_FILE" || true # the bundle stays where it is now
    if [ "$(linked_app)" = "$APP_DIR" ]; then printf 'APP_DIR=%s\n' "$APP_DIR" >> "$META_FILE"; fi
}

do_rollback() {
    [ -f "$ROLLBACK_DIR/bin/moonwake" ] || die "no rollback snapshot found in $ROLLBACK_DIR"
    info "Rolling back AETHER Moonwake in $PREFIX"
    restore_rollback_files
    info "Rolled back to AETHER Moonwake $(installed_version)"
    exit 0
}

save_rollback() {
    [ -x "$PREFIX/bin/moonwake" ] || return 0
    rm -rf "$ROLLBACK_DIR" && mkdir -p "$ROLLBACK_DIR/bin"
    cp "$PREFIX/bin/moonwake" "$ROLLBACK_DIR/bin/moonwake" && chmod 755 "$ROLLBACK_DIR/bin/moonwake"
    cur_app=$(linked_app); if [ -n "$cur_app" ] && [ -d "$cur_app" ]; then cp -Rp "$cur_app" "$ROLLBACK_DIR/Moonwake.app"; fi
    [ -f "$MANIFEST" ] && cp "$MANIFEST" "$ROLLBACK_DIR/install-manifest.txt"
    [ -f "$META_FILE" ] && cp "$META_FILE" "$ROLLBACK_DIR/install-meta.env"
    return 0
}

self_update_installer() { # self_update_installer <base_url> <sums_file>
    [ "$REEXEC" -eq 0 ] && [ "${MOONWAKE_INSTALLER_REEXEC:-0}" = "0" ] || return 0
    remote_sum=$(lookup_checksum "$2" "install.sh" || true)
    [ -n "$remote_sum" ] || return 0
    cur_sum="" ; [ -f "$INSTALLED_SELF" ] && cur_sum=$(sha256_file "$INSTALLED_SELF")
    [ "$cur_sum" != "$remote_sum" ] || return 0

    new_inst="$WORK/install.sh.new"
    if http_get "$1/install.sh" "$new_inst"; then
        [ "$(sha256_file "$new_inst")" = "$remote_sum" ] || die "SHA-256 mismatch for remote install.sh"
        mkdir -p "$MANIFEST_DIR"
        atomic_copy 755 "$new_inst" "$INSTALLED_SELF"
        info "Updated installer script; continuing upgrade..."
        export MOONWAKE_INSTALLER_REEXEC=1 MOONWAKE_VERSION="$VERSION" MOONWAKE_ARCH="$ARCH_OVERRIDE"
        set -- --prefix "$PREFIX" --channel "$CHANNEL" --repo "$REPO" --update --_reexec
        if [ "$FORCE" -eq 1 ]; then set -- "$@" --force; fi
        if [ "$QUIET" -eq 1 ]; then set -- "$@" --quiet; fi
        if [ "$YES" -eq 1 ]; then set -- "$@" --yes; fi
        exec "$INSTALLED_SELF" "$@"
    fi
}

install_from_staged() { # install_from_staged <stage_root> <archive_sha>
    src="$1"; arch_sha="$2"
    [ -x "$src/bin/moonwake" ] || die "archive missing bin/moonwake"

    mkdir -p "$PREFIX/bin" "$PREFIX/lib/pkgconfig" "$PREFIX/include" \
        "$PREFIX/share/doc/moonwake" "$MANIFEST_DIR"
    prev_manifest="$WORK/prev-manifest.txt"
    if [ -f "$MANIFEST" ]; then cp "$MANIFEST" "$prev_manifest"; else : > "$prev_manifest"; fi
    save_rollback

    tmp_manifest="$MANIFEST.tmp.$$"
    : > "$tmp_manifest"

    put() {
        mkdir -p "$(dirname -- "$3")"
        atomic_copy "$1" "$src/$2" "$3"
        printf '%s\n' "$3" >> "$tmp_manifest"
    }

    if [ "$OS" = "macos" ] && [ -d "$src/Moonwake.app" ]; then install_app "$src/Moonwake.app" "$(linked_app)"
        { find "$APP_DIR" -type f | LC_ALL=C sort; printf '%s\n' "$PREFIX/bin/moonwake"; } >> "$tmp_manifest"
    else put 755 bin/moonwake "$PREFIX/bin/moonwake"; fi
    for f in lib/libmoonwake.a lib/libmoonwake_core.a include/moonwake.h include/moonwake_core.h; do
        if [ -f "$src/$f" ]; then put 644 "$f" "$PREFIX/$f"; fi
    done
    if [ -f "$src/lib/pkgconfig/moonwake.pc.in" ]; then
        PC_PREFIX="$PREFIX" awk '{ rest = $0; line = ""; while ((i = index(rest, "@PREFIX@")) > 0) { line = line substr(rest, 1, i - 1) ENVIRON["PC_PREFIX"]; rest = substr(rest, i + 8) } print line rest }' "$src/lib/pkgconfig/moonwake.pc.in" > "$PREFIX/lib/pkgconfig/moonwake.pc.tmp.$$"
        chmod 644 "$PREFIX/lib/pkgconfig/moonwake.pc.tmp.$$"
        mv -f "$PREFIX/lib/pkgconfig/moonwake.pc.tmp.$$" "$PREFIX/lib/pkgconfig/moonwake.pc"
        printf '%s\n' "$PREFIX/lib/pkgconfig/moonwake.pc" >> "$tmp_manifest"
    fi
    if [ -d "$src/share" ]; then
        (cd "$src" && find share -type f | LC_ALL=C sort) | while IFS= read -r f; do
            case "$f" in *.sh) put 755 "$f" "$PREFIX/$f" ;; *) put 644 "$f" "$PREFIX/$f" ;; esac
        done
    fi
    [ -f "$src/uninstall.sh" ] && put 755 uninstall.sh "$MANIFEST_DIR/uninstall.sh"

    if [ -f "$src/install.sh" ]; then
        put 755 install.sh "$INSTALLED_SELF"
    elif [ -f "$0" ] && [ "$(cd -- "$(dirname -- "$0")" && pwd)/$(basename -- "$0")" != "$INSTALLED_SELF" ]; then
        atomic_copy 755 "$0" "$INSTALLED_SELF"
        printf '%s\n' "$INSTALLED_SELF" >> "$tmp_manifest"
    elif [ -f "$INSTALLED_SELF" ]; then
        printf '%s\n' "$INSTALLED_SELF" >> "$tmp_manifest"
    fi

    q_self=$(printf '%s' "$INSTALLED_SELF" | sed "s/'/'\\\\''/g")
    q_pref=$(printf '%sx' "$PREFIX" | sed "s/'/'\\\\''/g"); q_pref="${q_pref%x}" # the x keeps trailing newlines
    printf "#!/bin/sh\nset -eu\nexec '%s' --prefix '%s' --update \"\$@\"\n" "$q_self" "$q_pref" \
        > "$PREFIX/bin/moonwake-update.tmp.$$"
    chmod 755 "$PREFIX/bin/moonwake-update.tmp.$$" && mv -f "$PREFIX/bin/moonwake-update.tmp.$$" "$PREFIX/bin/moonwake-update"
    printf '%s\n' "$PREFIX/bin/moonwake-update" >> "$tmp_manifest"

    if [ "$OS" = "macos" ]; then xattr -d com.apple.quarantine "$PREFIX/bin/moonwake" 2>/dev/null || true; fi

    # Post-install smoke test; automatically roll back on upgrade if the new binary fails.
    got_ver=$("$PREFIX/bin/moonwake" version 2>/dev/null | awk '{print $2}' || true)
    if [ -z "$got_ver" ]; then
        if [ -n "$(missing_libs)" ] && [ -f "$src/BUILDINFO" ]; then
            got_ver=$(sed -n 's/^version=//p' "$src/BUILDINFO" | head -n 1)
        else
            rm -f "$tmp_manifest"
            warn "installed binary failed smoke test ('moonwake version')"
            if [ -f "$ROLLBACK_DIR/bin/moonwake" ]; then warn "restoring previous AETHER Moonwake..."; restore_rollback_files 2>/dev/null || true; fi
            exit 1
        fi
    fi

    # Remove stale files from the previous manifest that are no longer part of this release.
    while IFS= read -r old_f; do
        case "$old_f" in /*) ;; *) continue ;; esac
        if ! grep -qxF "$old_f" "$tmp_manifest" && [ "$old_f" != "$MANIFEST" ] && [ "$old_f" != "$META_FILE" ]; then rm -f -- "$old_f"; fi
    done < "$prev_manifest"

    inst_sha="" ; [ -f "$INSTALLED_SELF" ] && inst_sha=$(sha256_file "$INSTALLED_SELF")
    meta_app=$(linked_app)
    printf 'VERSION=%s\nCHANNEL=%s\nREPO=%s\nTARGET=%s\nPREFIX=%s\nAPP_DIR=%s\nARCHIVE_SHA256=%s\nINSTALLER_SHA256=%s\nINSTALLED_AT=%s\n' \
        "$got_ver" "$CHANNEL" "$REPO" "$TARGET" "$PREFIX" "$meta_app" "$arch_sha" "$inst_sha" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        > "$META_FILE.tmp.$$"
    chmod 644 "$META_FILE.tmp.$$" && mv -f "$META_FILE.tmp.$$" "$META_FILE"
    printf '%s\n%s\n' "$META_FILE" "$MANIFEST" >> "$tmp_manifest"
    mv -f "$tmp_manifest" "$MANIFEST" && chmod 644 "$MANIFEST"

    info "Installed AETHER Moonwake $got_ver ($TARGET) into $PREFIX"
    post_install_notes
}

# Shared libraries the installed Linux binary cannot find (empty elsewhere or without ldd).
missing_libs() {
    if [ "$OS" = "linux" ] && command -v ldd >/dev/null 2>&1; then ldd "$PREFIX/bin/moonwake" 2>/dev/null | awk '/not found/ {print $1}' | tr '\n' ' '; fi
}

post_install_notes() {
    missing=$(missing_libs)
    if [ -n "$missing" ]; then
        warn "Missing shared libraries: $missing"
        log "  Ubuntu/Debian: sudo apt-get install libx11-6 libxtst6 libxdamage1 libxfixes3 libxext6 libxcomposite1 libatspi2.0-0t64 libdbus-1-3 libglib2.0-0t64 zlib1g"
    fi
    path_line="export PATH=\"$PREFIX/bin:\$PATH\""
    [ "$OS" = "macos" ] && path_line="echo '$path_line' >> ~/.zshrc && source ~/.zshrc"
    case ":${PATH:-}:" in *":$PREFIX/bin:"*) ;; *) log ""; log "Add $PREFIX/bin to your PATH:"; log "  $path_line" ;; esac
    log ""
    if [ "$OS" = "macos" ]; then
        [ -n "$(linked_app)" ] && log "App: $(linked_app)    (Spotlight, Launchpad, or: moonwake app)"
        log "Next: moonwake permissions    (guides you through Accessibility & Screen Recording for \"AETHER Moonwake\")"
        log "      moonwake doctor         (verify display, capture and accessibility)"
    else log "Next: moonwake doctor"; fi
    log "      moonwake-update         (self-update on the $CHANNEL channel)"
    log "Uninstall: $MANIFEST_DIR/uninstall.sh"
}

# ---- Main ----
load_meta
[ "$MODE" = "rollback" ] && do_rollback

detect_target
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT INT TERM HUP

# Support running directly from an extracted release archive directory (./install.sh).
if [ "$MODE" = "install" ] && [ -z "$FROM_ARCHIVE" ] && [ -z "$VERSION" ] && [ -f "$0" ]; then
    self_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
    if [ -x "$self_dir/bin/moonwake" ] && [ "$self_dir" != "$MANIFEST_DIR" ]; then
        install_from_staged "$self_dir" "local-dir"
        exit 0
    fi
fi

if [ -n "$FROM_ARCHIVE" ]; then
    [ -f "$FROM_ARCHIVE" ] || die "archive not found: $FROM_ARCHIVE"
    archive_name=$(basename -- "$FROM_ARCHIVE")
    archive_sha=$(sha256_file "$FROM_ARCHIVE")
    if [ -n "$LOCAL_SUMS" ]; then
        [ -f "$LOCAL_SUMS" ] || die "checksum file not found: $LOCAL_SUMS"
        verify_sha256 "$FROM_ARCHIVE" "$LOCAL_SUMS" "$archive_name"
        info "Verified SHA-256 ($archive_name)"
    fi
    check_tar_safety "$FROM_ARCHIVE"
    mkdir -p "$WORK/extract"
    tar -xzf "$FROM_ARCHIVE" -C "$WORK/extract"
    stage_dir=$(find "$WORK/extract" -mindepth 1 -maxdepth 1 -type d | head -n 1)
    [ -n "$stage_dir" ] || die "unexpected archive layout (no top-level directory)"
    install_from_staged "$stage_dir" "$archive_sha"
    exit 0
fi

resolve_version
cur_ver=$(installed_version)

if [ "$MODE" = "check" ]; then
    if [ -z "$cur_ver" ]; then log "Not installed. Latest on '$CHANNEL' channel: $VER ($TAG)"; exit 10
    elif [ "$cur_ver" = "$VER" ]; then log "Up to date: AETHER Moonwake $cur_ver ($CHANNEL channel)"; exit 0
    else log "Update available: $cur_ver -> $VER ($CHANNEL channel)"; exit 10
    fi
fi

if [ "$MODE" = "update" ] && [ "$FORCE" -eq 0 ] && [ "$cur_ver" = "$VER" ]; then
    info "Already up to date: AETHER Moonwake $cur_ver ($CHANNEL channel)"
    exit 0
fi

BASE_URL="https://github.com/$REPO/releases/download/$TAG"
ARCHIVE_NAME="aether-moonwake-$VER-$TARGET.tar.gz"
SUMS_FILE="$WORK/SHA256SUMS"
ARCHIVE_FILE="$WORK/$ARCHIVE_NAME"

info "Fetching AETHER Moonwake $VER ($TARGET, $CHANNEL channel) from $REPO"
http_get "$BASE_URL/SHA256SUMS" "$SUMS_FILE" \
    || die "failed to download SHA256SUMS for $TAG (is release $TAG published?)"

[ "$MODE" = "update" ] && self_update_installer "$BASE_URL" "$SUMS_FILE"

http_get "$BASE_URL/$ARCHIVE_NAME" "$ARCHIVE_FILE" \
    || die "failed to download $ARCHIVE_NAME from $TAG"
verify_sha256 "$ARCHIVE_FILE" "$SUMS_FILE" "$ARCHIVE_NAME"
info "Verified SHA-256 ($ARCHIVE_NAME)"

check_tar_safety "$ARCHIVE_FILE"
mkdir -p "$WORK/extract"
tar -xzf "$ARCHIVE_FILE" -C "$WORK/extract"
stage_dir="$WORK/extract/aether-moonwake-$VER-$TARGET"
[ -d "$stage_dir" ] || stage_dir=$(find "$WORK/extract" -mindepth 1 -maxdepth 1 -type d | head -n 1)
[ -d "$stage_dir" ] || die "unexpected archive layout"

install_from_staged "$stage_dir" "$(sha256_file "$ARCHIVE_FILE")"
