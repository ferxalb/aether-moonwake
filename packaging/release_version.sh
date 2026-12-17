#!/bin/sh
set -eu
code=$(sed -n 's/^pub const version = "\(.*\)";$/\1/p' core/runtime/runtime.zig)
case "${GITHUB_EVENT_NAME:-}" in
    workflow_dispatch) version=${REQUEST#v} ;;
    push) if [ "$GITHUB_REF_TYPE" = tag ]; then version=${GITHUB_REF_NAME#v}; else version=$code; fi ;;
    *) version=$code ;;
esac
if [ "$version" != "$code" ] || ! printf '%s\n' "$code" |
    LC_ALL=C grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+([.-](rc|alpha|beta)-[0-9]+)?$'; then
    echo "Invalid version or mismatch with runtime.zig" >&2
    exit 1
fi
printf '%s\n' "$code"
