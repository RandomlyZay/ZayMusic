#!/usr/bin/env bash
# Export Fedora development files for a build host that has matching runtime
# libraries but no SDK image. Only headers, pkg-config data and links travel.
set -euo pipefail
root=${1:?usage: scripts/cache-linux-headers.sh NEW_DIRECTORY}
mkdir -m 700 -- "$root"
root=$(realpath "$root")
mkdir -p "$root/usr/lib64"
modules=(libadwaita-1 gtk4 gstreamer-1.0 opus)
unset PKG_CONFIG_PATH PKG_CONFIG_SYSROOT_DIR PKG_CONFIG_LIBDIR
pkg-config --exists "${modules[@]}"

# Include private dependencies since pkgconf also resolves them for CFLAGS.
mapfile -t deps < <(pkg-config --static --solution "${modules[@]}" | awk '/^[a-zA-Z0-9_.+-]+ / {print $1}' | sort -u)
files=()
for dep in "${deps[@]}"; do
  pc=$(pkg-config --path "$dep")
  case "$pc" in
    /usr/lib64/pkgconfig/*.pc|/usr/share/pkgconfig/*.pc) files+=("$pc") ;;
    *) exit 1 ;;
  esac
done
for arg in $(pkg-config --cflags-only-I "${modules[@]}"); do
  case "$arg" in
    -I/usr/include/*|-I/usr/lib64/*/include) files+=("${arg#-I}") ;;
    *) exit 1 ;;
  esac
done
rpm -qf "${files[@]}" | sort -u >"$root/rpm-sources"
tar -C / -chf - -- "${files[@]#/}" | tar -C "$root" -xf -
test -z "$(find "$root/usr" -type f -executable -print -quit)"

# Link through the host's SONAME, so a library update uses its new patch level.
for arg in $(pkg-config --libs-only-l "${modules[@]}"); do
  file=lib${arg#-l}.so
  soname=$(readelf -d "/usr/lib64/$file" | sed -n 's/.*SONAME.*\[\([^]]*\)\].*/\1/p')
  [[ "$soname" == "$file."* && -r /usr/lib64/$soname ]]
  ln -s "/usr/lib64/$soname" "$root/usr/lib64/$file"
done
PKG_CONFIG_SYSROOT_DIR="$root" PKG_CONFIG_LIBDIR="$root/usr/lib64/pkgconfig:$root/usr/share/pkgconfig" \
  pkg-config --exists "${modules[@]}"
