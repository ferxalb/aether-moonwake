#!/bin/sh
# Self-signed code-signing identity for Moonwake.app.
#
# macOS keeps a privacy permission (Accessibility, Screen Recording) only while the app's designated requirement
# still matches. An ad-hoc signature pins it to one exact binary, so every update asks again. A signature from one
# long-lived certificate pins it to that certificate, so grants survive updates. Sign every release with the same
# certificate and keep its private key outside the repository.
#
#   sh packaging/macos/signing.sh create <dir>
#       Writes <dir>/moonwake-signing.p12 and <dir>/moonwake-signing.pass (mode 0600), valid for 10 years.
#       <dir> must be outside the repository. Store both as CI secrets, base64-encoded:
#         MACOS_SIGN_P12_BASE64     base64 < <dir>/moonwake-signing.p12
#         MACOS_SIGN_P12_PASSWORD   contents of <dir>/moonwake-signing.pass
#
#   sh packaging/macos/signing.sh import <p12> <password-file> <keychain>
#       Imports the identity into a new keychain (created, unlocked and added to the search list) and prints its
#       SHA-1 for MOONWAKE_SIGN_IDENTITY. Use a throwaway keychain path; delete it with `security delete-keychain`.
#
# packaging/macos/dist.sh signs with MOONWAKE_SIGN_IDENTITY (and MOONWAKE_SIGN_KEYCHAIN) when set, else ad hoc.
set -eu

REPO=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
CN="AETHER Moonwake Self-Signed Code Signing"
OPENSSL=/usr/bin/openssl
[ -x "$OPENSSL" ] || OPENSSL=openssl

die() { echo "signing: $*" >&2; exit 1; }

create() {
    [ $# -eq 1 ] || die "usage: signing.sh create <dir>"
    mkdir -p "$1"
    dir=$(CDPATH= cd -- "$1" && pwd)
    case "$dir/" in "$REPO"/*) die "refusing to write a private key inside the repository ($dir)" ;; esac
    p12="$dir/moonwake-signing.p12"
    pass="$dir/moonwake-signing.pass"
    [ ! -e "$p12" ] || die "$p12 exists; remove it first (a new certificate resets users' permissions once)"
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT INT TERM
    umask 077
    cat > "$work/req.cnf" <<EOF
[req]
distinguished_name = dn
prompt = no
x509_extensions = ext
[dn]
CN = $CN
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
EOF
    "$OPENSSL" req -x509 -newkey rsa:3072 -sha256 -nodes -days 3650 -config "$work/req.cnf" \
        -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
    "$OPENSSL" rand -base64 24 | tr -d '\n' > "$pass"
    # Legacy PKCS#12 algorithms: the macOS security tool cannot import the newer default encryption.
    "$OPENSSL" pkcs12 -export -inkey "$work/key.pem" -in "$work/cert.pem" -name "$CN" \
        -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 -passout "file:$pass" -out "$p12"
    chmod 600 "$p12" "$pass"
    echo "signing: wrote $p12 and $pass"
    echo "signing: SHA-256 of the certificate: $("$OPENSSL" x509 -in "$work/cert.pem" -noout -fingerprint -sha256 | cut -d= -f2)"
    echo "signing: back both files up; losing them means users grant the permissions again once."
}

import() {
    [ $# -eq 3 ] || die "usage: signing.sh import <p12> <password-file> <keychain>"
    [ -f "$1" ] || die "no such file: $1"
    [ -f "$2" ] || die "no such file: $2"
    kc="$3"
    kpass=$("$OPENSSL" rand -hex 16)
    security create-keychain -p "$kpass" "$kc"
    security set-keychain-settings -lut 3600 "$kc"
    security unlock-keychain -p "$kpass" "$kc"
    security import "$1" -k "$kc" -P "$(cat "$2")" -T /usr/bin/codesign >/dev/null
    security set-key-partition-list -S apple-tool:,apple: -s -k "$kpass" "$kc" >/dev/null
    # Add to the user search list (keeping the existing entries) so codesign can build the certificate chain.
    # shellcheck disable=SC2046
    security list-keychains -d user -s "$kc" $(security list-keychains -d user | tr -d '"')
    id=$(security find-identity -p codesigning "$kc" | awk -v cn="\"$CN\"" 'index($0, cn) { print $2; exit }')
    [ -n "$id" ] || die "no code-signing identity named '$CN' in $1"
    echo "$id"
}

cmd="${1:-}"
[ $# -gt 0 ] && shift
case "$cmd" in
    create) create "$@" ;;
    import) import "$@" ;;
    *) die "usage: signing.sh create <dir> | import <p12> <password-file> <keychain>" ;;
esac
