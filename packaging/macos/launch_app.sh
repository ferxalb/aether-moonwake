#!/bin/sh
# Launch a built Moonwake.app through LaunchServices, the way Finder does: no terminal ownership.
#
#   sh packaging/macos/launch_app.sh [path/to/Moonwake.app] [--typed] [--prefs-domain dev.moonwake.<name>]
#
# --typed sets MOONWAKE_INPUT=typed for the app, a strict prohibition on opening the microphone for that run.
# --prefs-domain NAME passes the app's typed `--prefs-domain` option, so a fixture run keeps its settings in a
# separate preferences domain and never reads or writes the real Moonwake profile.
# The script never installs, copies or replaces an application.
set -eu
APP=dist/app/Moonwake.app
typed=0
domain=
while [ $# -gt 0 ]; do
    case "$1" in
        --typed) typed=1 ;;
        --prefs-domain) domain=${2:?--prefs-domain needs a name}; shift ;;
        *) APP=$1 ;;
    esac
    shift
done
[ -d "$APP" ] || { echo "launch_app: $APP not found; build it with packaging/macos/build_app.sh" >&2; exit 1; }
set --
[ "$typed" = 1 ] && set -- "$@" --env MOONWAKE_INPUT=typed
set -- -n "$@" "$APP"
if [ -n "$domain" ]; then
    case "$domain" in dev.moonwake.?*) ;; *) echo "launch_app: --prefs-domain must be dev.moonwake.<name>" >&2; exit 1 ;; esac
    set -- "$@" --args app --prefs-domain "$domain"
fi
exec open "$@"
