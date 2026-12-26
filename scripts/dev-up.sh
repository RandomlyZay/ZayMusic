#!/usr/bin/env bash
# Local dev bring-up: navidrome, zayfetch, browser and the API gateway via the
# dev override. Data and dev.env stay in the checkout this script lives in.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

if [ ! -f dev.env ]; then
  echo "dev.env missing — copying from dev.env.example"
  cp dev.env.example dev.env
fi

mkdir -p dev-music dev-navidrome dev-zayfetch/staging agent-reports/zaymusic
export CONTAINER_ENGINE="${CONTAINER_ENGINE:-docker}"

compose() { "$CONTAINER_ENGINE" compose -f docker-compose.yml -f docker-compose.dev.yml --env-file dev.env "$@"; }

./scripts/build-image.sh zaymusic zaymusic-zaymusic:latest
./scripts/build-image.sh zayfetch zaymusic-zayfetch:latest
./scripts/build-image.sh browser zaymusic-browser:latest

unmetered="$HOME/.config/zaystack/scripts/deploy-unmetered"
if [[ -x "$unmetered" ]] && "$unmetered"; then
  compose pull navidrome pot-provider
fi
compose up -d --no-build --pull never

echo "containers up. waiting briefly for navidrome…"
sleep 3

echo "bootstrapping navidrome admin (idempotent)…"
compose run --pull never --rm zayfetch python -m zayfetch.bootstrap_admin || {
    echo "bootstrap_admin failed (navidrome may still be starting); re-run:" >&2
    echo "  docker compose -f docker-compose.yml -f docker-compose.dev.yml --env-file dev.env run --rm zayfetch python -m zayfetch.bootstrap_admin" >&2
  }

echo "gateway: http://127.0.0.1:${APP_PORT:-3847}/healthz (point native clients at this server)"
