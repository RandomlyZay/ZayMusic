#!/usr/bin/env bash
# Every check that gates a merge. No GitHub runner time, real credentials or production services.
set -euo pipefail
cd "$(dirname "$0")/.."
SCOPE=${1:-all}
case "$SCOPE" in all|ios|linux|gateway|services) ;; *) echo 'Usage: scripts/native-local-checks.sh [all|ios|linux|gateway|services]' >&2; exit 2 ;; esac
mkdir -p build
unmetered="$HOME/.config/zaystack/scripts/deploy-unmetered"
if [[ ! -x "$unmetered" ]] || ! "$unmetered"; then export CARGO_NET_OFFLINE=true; fi
if [[ "$SCOPE" != ios && "$SCOPE" != linux ]]; then
  # Docker and Podman both work; some machines have the client without its daemon.
  if docker info >/dev/null 2>&1; then
    export CONTAINER_ENGINE=docker
  else
    command -v podman >/dev/null || { echo 'Docker or Podman is required' >&2; exit 1; }
    export CONTAINER_ENGINE=podman
  fi
fi
if [[ "$SCOPE" == all || "$SCOPE" == ios || "$SCOPE" == linux ]]; then
  cargo test --locked -p zay-core
fi
if [[ "$SCOPE" == all || "$SCOPE" == linux ]]; then
  export ZAY_REVISION=${ZAY_REVISION:-$(git rev-parse HEAD 2>/dev/null || echo local)}
  desktop-file-validate apps/linux/io.zaymusic.Native.desktop
  ./scripts/native-linux-cargo.sh test --locked -p zaymusic-linux
  ./scripts/native-linux-cargo.sh clippy --locked -p zaymusic-linux --all-targets -- -D warnings
  ./scripts/native-linux-smoke.sh
fi
if [[ "$SCOPE" == all || "$SCOPE" == ios ]]; then
  ./scripts/native-check-swift.sh
  python3 scripts/native-ios-linux.py typecheck
  python3 scripts/native-ios-linux.py ipa
fi
if [[ "$SCOPE" == all || "$SCOPE" == gateway ]]; then
  cargo test --locked -p zay-gateway
  cargo clippy --locked -p zay-gateway --all-targets -- -D warnings
  ./scripts/build-image.sh zaymusic zaymusic-gateway-preflight
  NATIVE_GATEWAY_IMAGE=zaymusic-gateway-preflight ./scripts/native-gateway-fixture-smoke.sh
fi
if [[ "$SCOPE" == all || "$SCOPE" == services ]]; then
  ./scripts/build-image.sh zayfetch zayfetch-native-preflight
  # Keep test extras across disposable containers, separate from the release.
  cache="$HOME/.cache/zaymusic-test-uv"
  mkdir -p "$cache"
  flags=(--pull=never --rm --env UV_CACHE_DIR=/test-cache --volume "$cache:/test-cache:z")
  if [[ ! -x "$unmetered" ]] || ! "$unmetered"; then
    flags+=(--network=none --env UV_OFFLINE=1)
  fi
  "$CONTAINER_ENGINE" run "${flags[@]}" --volume "$PWD/services/zayfetch/tests:/app/tests:ro,z" \
    zayfetch-native-preflight sh -ec 'uv sync --locked --inexact --no-install-project --extra dev --python /usr/local/bin/python && python -m pytest'
fi
printf 'Local %s checks passed.\n' "$SCOPE"
