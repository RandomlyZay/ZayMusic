#!/usr/bin/env bash
# Use the desktop toolchain and caches without installing development RPMs on the host.
set -euo pipefail
cd "$(dirname "$0")/.."
if pkg-config --exists 'gtk4 >= 4.14' 'libadwaita-1 >= 1.5' gstreamer-1.0; then
  exec cargo "$@"
fi
image=localhost/zaymusic-linux-build:$(sha256sum apps/linux/Containerfile | cut -c1-12)
if ! podman image exists "$image"; then
  podman build -q --file apps/linux/Containerfile --tag "$image" apps/linux
fi
toolchain=$(rustc --print sysroot)
registry="${CARGO_HOME:-$HOME/.cargo}/registry"
cargo fetch --locked --target "$(rustc -vV | sed -n 's/^host: //p')"
# Cargo runs offline. Give the container only source, toolchain and crate cache.
exec podman run --rm --network=none --security-opt label=disable \
  --volume "$PWD:/src" --workdir /src \
  --volume "$toolchain:/rust:ro" --volume "$registry:/cargo/registry" \
  --env CARGO_HOME=/cargo --env CARGO_NET_OFFLINE=true \
  --env PATH=/rust/bin:/usr/bin:/bin --env ZAY_REVISION="${ZAY_REVISION:-local}" \
  "$image" cargo "$@"
