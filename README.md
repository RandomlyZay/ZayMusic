# ZayMusic

> [!WARNING]
> **This is a personal project, not for anyone else to use.** It is published only so
> its owner can use it conveniently. It is built for one person's own home
> server, devices and Tailscale network. It is not supported, documented or secured for
> other deployments, and issues, pull requests and feature requests will not be
> accepted. No license is granted: all rights are reserved. Please do not run, fork,
> redistribute or build on it.

Self-hosted music app: YouTube Music’s library depth, a Spotify-quality interface, zero subscriptions. Runs on a home server, reachable over Tailscale, played through native iOS and Linux clients.

See [AGENTS.md](./AGENTS.md) for how it is built, checked and deployed.

## Stack

- **crates/zay-gateway** — Rust (axum) API gateway on `127.0.0.1:3847`. Proxies OpenSubsonic (`/rest/*`) and ZayFetch (`/api/fetch/*`), injecting Navidrome token auth and the ZayFetch token server-side; streams media (Range/HEAD) without buffering. Also `/healthz` and `/api/native/config`.
- **crates/zay-core** — shared native Rust/UniFFI queue, discovery, catalog and offline storage.
- **apps/linux** — Relm4/GTK4 desktop client with GStreamer and MPRIS.
- **apps/ios** — SwiftUI client with AVQueuePlayer; the unsigned IPA is built on Linux by `scripts/native-ios-linux.py`.
- **services/zayfetch** — Python FastAPI acquisition service (yt-dlp, tagging, ReplayGain, job queue).
- **navidrome** — library scan, tags, cover art, streaming, playlists, stars (official image).

## Local development (devbox)

```bash
# one-time
cp dev.env.example dev.env
# fill secrets (note: gen-secrets prints PROD paths — keep the loopback URLs from dev.env)
./scripts/gen-secrets.sh | sed -e 's#^MUSIC_DIR=.*#MUSIC_DIR=./dev-music#' \
  -e 's#^NAVIDROME_DATA_DIR=.*#NAVIDROME_DATA_DIR=./dev-navidrome#' \
  -e 's#^ZAYFETCH_DATA_DIR=.*#ZAYFETCH_DATA_DIR=./dev-zayfetch#' \
  >> dev.env
# or just edit secrets by hand in dev.env

# containers (navidrome, zayfetch, browser, gateway on loopback :3847)
./scripts/dev-up.sh
# or step by step:
./scripts/build-image.sh zaymusic zaymusic-zaymusic:latest
./scripts/build-image.sh zayfetch zaymusic-zayfetch:latest
./scripts/build-image.sh browser zaymusic-browser:latest
if ~/.config/zaystack/scripts/deploy-unmetered; then
  docker compose -f docker-compose.yml -f docker-compose.dev.yml --env-file dev.env \
    pull navidrome pot-provider
fi
docker compose -f docker-compose.yml -f docker-compose.dev.yml --env-file dev.env \
  up -d --no-build --pull never
docker compose -f docker-compose.yml -f docker-compose.dev.yml --env-file dev.env \
  run --pull never --rm zayfetch python -m zayfetch.bootstrap_admin
```

`scripts/build-image.sh` selects Docker by default or Podman via
`CONTAINER_ENGINE=podman`. The shared `~/.config/zaystack/scripts/build-cached-image`
helper keys each package stage by the recipe up to `# cache-base` and its listed
dependency files. On confirmed unmetered Wi-Fi, a build refreshes missing or
week-old stages. On a metered or unknown connection the build uses local images
with networking off. Exit 75 means a matching stage needs an unmetered build.
`scripts/dev-up.sh` refreshes the two third-party images only on an unmetered link
and starts Compose with `--no-build --pull never`.

Linux builds use installed GTK headers or the cached Fedora SDK image.
If the image has been pruned while metered, the desktop can use a small
cache of Fedora development headers and pkg-config files with its own
system libraries. On devbox, `./scripts/cache-linux-headers.sh <new-directory>`
exports those files from installed RPMs. To prime a desktop with a compatible
or newer Fedora runtime, copy the directory contents into
`~/.cache/zaymusic-linux-sdk/` there. The build checks the modules and library
links before using the cache. Unmetered builds refresh the regular SDK image.

The iPhone client always uses the production origin on fedora-server. Use the local gateway for development probes.
Developing the gateway alone: `cargo run -p zay-gateway` with the same environment
keys (`NAVIDROME_URL`, `ZAYFETCH_URL`, …; `HOST`/`PORT` default to `127.0.0.1:3000`).

To try a gateway change from a worktree, build in that worktree and start
the prebuilt tag from the main checkout so its dev data stays in place.

```bash
./scripts/build-image.sh zaymusic
cd /home/isaiah/Projects/ZayMusic
docker compose -f docker-compose.yml -f docker-compose.dev.yml --env-file dev.env \
  up -d --no-build --pull never --no-deps zaymusic
```

Over Tailscale:

```bash
# once per boot if serve was cleared:
sudo tailscale set --operator="$(id -un)"
tailscale serve --bg --https=8445 http://127.0.0.1:3847
# → https://devbox.tailfc5dc.ts.net:8445
```

Dev talks to loopback URLs (`http://127.0.0.1:4533`, `http://127.0.0.1:8081`). Production uses compose hostnames. This is why `docker-compose.dev.yml` exists — never merge it into the base file and never ship it.

## Tests

Run `buildbox verify` to check the current working tree, or `buildbox gate <commit>`
for the full check on a clean commit before it ships. For one area, run
`buildbox run ./scripts/native-local-checks.sh <ios|gateway|services>`.

Preflight builds use the same gateway and ZayFetch images as deployment.
The disposable ZayFetch test container reuses locked dev extras from
`~/.cache/zaymusic-test-uv`. A metered test run uses that cache offline.

`./scripts/native-gateway-fixture-smoke.sh` runs the gateway (binary, or
`NATIVE_GATEWAY_IMAGE=<tag>`) in front of the loopback fixture with fake credentials.

## Production on fedora-server

The iPhone uses `https://fedora-server.tailfc5dc.ts.net:8445` over Tailscale.
Port 8446 on the same host exposes the managed browser for account recovery.
LiveContainer gets ZayMusic updates from the
[production source](https://fedora-server.tailfc5dc.ts.net:8445/source.json?live=1).
The gateway reads `releases/source.json` from a read-only directory mount on
each refresh and sends `Cache-Control: no-store`. Let the root proxy handle
`/source.json`. Keep the separate Tailscale Serve file route for `/releases/`
so versioned IPAs and the icon remain available.

After the gate passes, use the build helper on the build host and transfer the
tested images to the server. Rebuild and transfer `zaymusic-browser:latest`
with `./scripts/build-image.sh browser` when its recipe or files change.

```bash
rev=$(git rev-parse HEAD)
./scripts/build-image.sh zaymusic "zaymusic-zaymusic:$rev"
./scripts/build-image.sh zayfetch "zaymusic-zayfetch:$rev"
```

On fedora-server, tag the transferred gateway and ZayFetch images
`zaymusic-zaymusic:<revision>` and `zaymusic-zayfetch:<revision>`. Generate the
production compose file with `python3 scripts/production-compose.py <revision>`.
Install it as `~/services/zaymusic/docker-compose.yml` alongside the host's private
environment and persistent music, Navidrome, ZayFetch and browser directories.
Create the in-app reports directory on the host first:
`mkdir -p ~/agent-reports/zaymusic`. Run
`docker compose up -d --no-build --pull never` there; the host never builds or pulls
images. Keep the previous compose file and tags for rollback. Verify the revision at
`/healthz`, then check
`/rest/ping?f=json`, `/api/fetch/healthz` and ranged requests to
`/api/fetch/audio/{song_id}/original.mp4` and the legacy AAC route through
the production gateway. Never replace live data with a development copy.

Listen Later keeps its ordered source IDs and dismissals in `labels.db`. It no
longer needs visible source playlists. A regular label or saved album takes
precedence. The iPhone requests `library/sync?listenLater=true` to include streams.
Older builds receive just the offline library so they cannot queue the whole inbox.

The original playlists back the labels. The one-time Unsorted migration is
complete. Back up the music, catalog and job state together before a migration.
ZayFetch stores label removals in `labels.db` for seven days from each original removal.
Account playlist imports have ended. Pasted links still resolve for playback and labeling.
The private `listening-history.json` and `followed-artists.json` files in the service data
directory preserve recent listens and subscriptions without a local artist record.
The service reads the Navidrome index read-only to verify files by ID and
rechecks each file and its current memberships before permanent deletion.

## Environment

| File | Where | Purpose |
|---|---|---|
| `.env.example` | repo | fake values, documented |
| `dev.env` | devbox only (gitignored) | local secrets + loopback URLs |
| `.env` | host only (mode 600) | real secrets — never committed |

Generated with `./scripts/gen-secrets.sh`.

## Hard rules (abridged — see PLAN §14)

- Keep native Opus/AAC originals. iPhone Opus downloads use `/rest/download`
  and store the original Ogg bytes. The phone decodes them during playback.
  Sync replaces older ALAC and AAC copies over Wi-Fi or cellular, keeping each
  playable until the new file passes verification and the catalog commits.
  Streaming still uses seekable MP4 with original Opus packets or a 24-bit
  Apple Lossless fallback. Previews use the best directly playable M4A.
- No title-keyword filters on acquisition — rank and badge only.
- Tailscale-only: only `127.0.0.1:${APP_PORT}` published; never host port 8080. No app-level login; the gateway refuses cross-site browser requests.
- Service credentials (Navidrome password, ZayFetch token) live only in the gateway environment; clients never send or receive them.
- No git-hook deploys.

## Native clients

The SvelteKit web client was removed; the native apps are the only clients. Its
last source (behaviour reference and tests) is commit `93f43ec:apps/web/` in the
owner's private pre-squash archive; this public history starts after its removal. See [the parity checklist](docs/native/PARITY.md),
[device testing and delivery](docs/native/TESTING.md) and
[implementation decisions](docs/native/DECISIONS.md).

### Linux desktop

Launch **ZayMusic** from the application menu on mypc. Home shows recent
listening and quick play. The sidebar keeps labels, albums and followed artists
close at hand. Use **Ctrl+K** for library and YouTube search, **Ctrl+P** for
Now Playing and **Ctrl+J** for the play queue. The main menu lists all shortcuts.

Long collections, search results and queues scroll continuously. With a list
focused, use **Ctrl+Home** and **Ctrl+End** to jump to its ends.
Saved songs download automatically while the app runs. Open **Downloads** in
the main menu for progress, storage and Pause or Resume. Listen Later stays stream-only until
you save a song. Label changes made offline are kept on this desktop and retried
on reconnect. The queue and listening position return paused after restart.

Use the [private library gallery](docs/native/TESTING.md#linux) for layout
reviews with the real catalog and artwork. Run the desktop checks from devbox with
`buildbox run --big ./scripts/native-local-checks.sh linux`. The checks verify the
rendered window with the desktop's GTK settings and a private copy of the
saved catalog. Editing and failure scenarios use disposable data. Run
`buildbox gate <commit>` before shipping. Install the checked tree
on mypc with `./scripts/native-install-linux.sh --mypc`. The installer runs
the release binary through the desktop tests before replacing the per-user
launcher, icon and executable. Reopen the app after updating. No updater runs.

Native, gateway and service dependency/toolchain versions and update evidence: [docs/native/DEPENDENCIES.md](docs/native/DEPENDENCIES.md).
