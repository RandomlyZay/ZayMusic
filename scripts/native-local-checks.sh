#!/usr/bin/env bash
# Every check that gates a merge. No GitHub runner time, real credentials or production services.
set -euo pipefail
cd "$(dirname "$0")/.."
SCOPE=${1:-all}
case "$SCOPE" in all|ios|linux|gateway|services) ;; *) echo 'Usage: scripts/native-local-checks.sh [all|ios|linux|gateway|services]' >&2; exit 2 ;; esac
mkdir -p build
if [[ "$SCOPE" != ios && "$SCOPE" != linux ]]; then
  # Docker and Podman both work; some machines have the client without its daemon.
  if ! docker info >/dev/null 2>&1; then
    command -v podman >/dev/null || { echo 'Docker or Podman is required' >&2; exit 1; }
    docker() { podman "$@"; }
    export -f docker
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
  docker build --file crates/zay-gateway/Dockerfile --tag zaymusic-gateway-preflight .
  NATIVE_GATEWAY_IMAGE=zaymusic-gateway-preflight ./scripts/native-gateway-fixture-smoke.sh
fi
if [[ "$SCOPE" == all || "$SCOPE" == services ]]; then
  docker build --tag zayfetch-native-preflight services/zayfetch
  docker run --rm --volume "$PWD/services/zayfetch/tests:/app/tests:ro,z" \
    zayfetch-native-preflight sh -c 'uv sync --locked --extra dev --python /usr/local/bin/python && uv run --locked pytest'
fi
printf 'Local %s checks passed.\n' "$SCOPE"
