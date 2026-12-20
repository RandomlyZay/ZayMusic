#!/usr/bin/env bash
# Run just the short-track playback regression in the isolated desktop runner.
set -euo pipefail
cd "$(dirname "$0")/.."
exec ./scripts/native-linux-smoke.sh --handoff
