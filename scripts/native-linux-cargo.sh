#!/usr/bin/env bash
# Use the desktop toolchain and caches without installing development RPMs on the host.
set -euo pipefail
cd "$(dirname "$0")/.."
unmetered="$HOME/.config/zaystack/scripts/deploy-unmetered"
online=false
if [[ -x "$unmetered" ]] && "$unmetered"; then
  online=true
else
  export CARGO_NET_OFFLINE=true
fi
modules=('gtk4 >= 4.14' 'libadwaita-1 >= 1.5' gstreamer-1.0 opus)
if pkg-config --exists "${modules[@]}"; then
  exec cargo "$@"
fi
image=localhost/zaymusic-linux-build:$(sha256sum apps/linux/Containerfile | cut -c1-12)
# A pruned SDK image can still build offline with the VM's cached Fedora
# headers and pkg-config metadata. The runtime libraries stay host-managed.
sdk=$HOME/.cache/zaymusic-linux-sdk
if ! "$online" && ! podman image exists "$image" && [[ -d "$sdk/usr/lib64/pkgconfig" ]]; then
  export PKG_CONFIG_SYSROOT_DIR="$sdk"
  export PKG_CONFIG_LIBDIR="$sdk/usr/lib64/pkgconfig:$sdk/usr/share/pkgconfig"
  if pkg-config --exists "${modules[@]}" && [[ -z $(find "$sdk/usr" -xtype l -print -quit) ]]; then
    echo "Using cached Linux headers with system libraries (offline)" >&2
    exec cargo "$@"
  fi
fi
if "$online" || ! podman image exists "$image"; then
  helper="$HOME/.config/zaystack/scripts/build-cached-image"
  if [[ ! -x "$helper" ]]; then
    echo "Missing cache-aware build helper: $helper" >&2
    exit 1
  fi
  "$helper" --engine podman --name zaymusic-linux-build --file apps/linux/Containerfile -- --tag "$image" apps/linux
fi
toolchain=$(rustc --print sysroot)
registry="${CARGO_HOME:-$HOME/.cargo}/registry"
cargo fetch --locked --target "$(rustc -vV | sed -n 's/^host: //p')"
# Cargo runs offline. Give the container only source, toolchain and crate cache.
exec podman run --rm --pull=never --network=none --security-opt label=disable \
  --volume "$PWD:/src" --workdir /src \
  --volume "$toolchain:/rust:ro" --volume "$registry:/cargo/registry" \
  --env CARGO_HOME=/cargo --env CARGO_NET_OFFLINE=true \
  --env PATH=/rust/bin:/usr/bin:/bin --env ZAY_REVISION="${ZAY_REVISION:-local}" \
  "$image" cargo "$@"
