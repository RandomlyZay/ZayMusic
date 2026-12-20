#!/usr/bin/env bash
# Keep test windows, audio, D-Bus services and the catalog out of the desktop session.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/native-screenshots
rm -f build/native-screenshots/linux-failure.png
if [[ -z ${ZAY_LINUX_BINARY:-} ]]; then
  ./scripts/native-linux-cargo.sh build --locked --release -p zaymusic-linux
  export ZAY_LINUX_BINARY="$PWD/target/release/zaymusic-linux"
fi
# Exercise the installed GTK settings and renderer before setting the
# deterministic environment used for destructive and failure scenarios.
if [[ $# -eq 0 ]]; then
  ./scripts/native-linux-library.py --check --binary "$ZAY_LINUX_BINARY"
fi
profile=$(mktemp -d)
trap 'rm -rf "$profile"' EXIT
export XDG_CONFIG_HOME="$profile/config" XDG_DATA_HOME="$profile/data" XDG_CACHE_HOME="$profile/cache"
export GDK_BACKEND=x11 GSK_RENDERER=cairo GIO_USE_VFS=local GTK_A11Y=none ZAY_SILENT=1
# GTK popovers and sheets change geometry as they open. Test the controls
# with reduced motion so sampled coordinates remain accurate.
mkdir -p "$XDG_CONFIG_HOME/gtk-4.0"
printf '[Settings]\ngtk-enable-animations=false\n' >"$XDG_CONFIG_HOME/gtk-4.0/settings.ini"
xvfb-run -a -s '-screen 0 1600x1050x24' dbus-run-session -- python3 -u scripts/native-linux-ui.py "$profile" "$@" 2>build/native-desktop-session.log || {
    tail -30 build/native-desktop-session.log >&2
    tail -20 build/native-desktop-app.log >&2
    exit 1
}
