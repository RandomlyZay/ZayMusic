#!/usr/bin/env bash
# Build and exercise the exact executable being installed, in the target's user prefix.
set -euo pipefail
cd "$(dirname "$0")/.."
case "${1:-}" in
  --mypc)
    if [[ -n $(git status --porcelain) ]]; then
      echo "Commit the desktop release before installing it on mypc." >&2
      exit 1
    fi
    export BUILDBOX_NO_FALLBACK=1
    exec buildbox run --big env ZAY_REVISION="$(git rev-parse HEAD)" ./scripts/native-install-linux.sh --local
    ;;
  --local|"") ;;
  *) echo 'Usage: scripts/native-install-linux.sh [--mypc|--local]' >&2; exit 2 ;;
esac

export ZAY_REVISION=${ZAY_REVISION:-$(git rev-parse HEAD 2>/dev/null || echo local)}
./scripts/native-linux-cargo.sh build --locked --release -p zaymusic-linux
export ZAY_LINUX_BINARY="$PWD/target/release/zaymusic-linux"
./scripts/native-linux-smoke.sh

# Stage every file beside its destination so an existing instance can keep
# playing through an update, even with separate home and data mounts.
bin="$HOME/.local/bin/zaymusic"
data="${XDG_DATA_HOME:-$HOME/.local/share}"
desktop="$data/applications/io.zaymusic.Native.desktop"
icon="$data/icons/hicolor/scalable/apps/io.zaymusic.Native.svg"
mkdir -p "$(dirname "$bin")" "$(dirname "$icon")" "$(dirname "$desktop")"
stage_bin=$(mktemp "$bin.XXXXXX")
stage_icon=$(mktemp "$icon.XXXXXX")
stage_entry=$(mktemp --suffix=.desktop "$desktop.XXXXXX")
trap 'rm -f "$stage_bin" "$stage_icon" "$stage_entry"' EXIT
install -m755 "$ZAY_LINUX_BINARY" "$stage_bin"
install -m644 apps/linux/io.zaymusic.Native.svg "$stage_icon"
# GNOME's activation environment may differ from the login shell's PATH.
awk -v bin="$bin" '/^Exec=/ { print "Exec=\"" bin "\""; next } { print }' \
  apps/linux/io.zaymusic.Native.desktop >"$stage_entry"
chmod 644 "$stage_entry"
desktop-file-validate "$stage_entry"
mv -f "$stage_bin" "$bin"
mv -f "$stage_icon" "$icon"
mv -f "$stage_entry" "$desktop"
update-desktop-database "$data/applications"
gtk-update-icon-cache --quiet --ignore-theme-index "$data/icons/hicolor"
cmp "$ZAY_LINUX_BINARY" "$bin"
cmp apps/linux/io.zaymusic.Native.svg "$icon"
desktop-file-validate "$desktop"
# Check the same display name and executable that GNOME obtains from GIO.
python3 - "$desktop" "$bin" <<'PY'
from pathlib import Path
import sys
from gi.repository import Gio, GLib

entry, binary = map(Path, sys.argv[1:])
app = next((item for item in Gio.AppInfo.get_all() if item.get_id() == entry.name), None)
if (not app or app.get_display_name() != "ZayMusic" or
        not entry.samefile(app.get_filename()) or GLib.shell_parse_argv(app.get_commandline())[1] != [str(binary)]):
    raise SystemExit("The installed launcher did not resolve to ZayMusic")
PY
printf 'Installed ZayMusic %s\n' "$ZAY_REVISION"
sha256sum "$bin"
