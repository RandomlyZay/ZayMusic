#!/usr/bin/env bash
# Build a ZayMusic image through the cache-aware helper on every build host.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

usage() {
  echo 'Usage: scripts/build-image.sh <zaymusic|zayfetch|browser> [tag]' >&2
  exit 2
}

[[ $# -ge 1 && $# -le 2 ]] || usage
service=$1
tag=${2:-}
engine=${CONTAINER_ENGINE:-docker}
case "$engine" in
  docker|podman) ;;
  *) echo "CONTAINER_ENGINE must be docker or podman" >&2; exit 2 ;;
esac

case "$service" in
  zaymusic)
    name=zaymusic-gateway
    file=crates/zay-gateway/Dockerfile
    context=.
    tag=${tag:-zaymusic-zaymusic:latest}
    ;;
  zayfetch)
    name=zaymusic-zayfetch
    file=services/zayfetch/Dockerfile
    context=services/zayfetch
    tag=${tag:-zaymusic-zayfetch:latest}
    ;;
  browser)
    name=zaymusic-browser
    file=services/browser/Dockerfile
    context=services/browser
    tag=${tag:-zaymusic-browser:latest}
    ;;
  *) usage ;;
esac

helper="$HOME/.config/zaystack/scripts/build-cached-image"
if [[ ! -x "$helper" ]]; then
  echo "Missing cache-aware build helper: $helper" >&2
  exit 1
fi
exec "$helper" --engine "$engine" --name "$name" --file "$file" -- --tag "$tag" "$context"
