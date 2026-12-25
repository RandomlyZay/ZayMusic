# Agent instructions

## Checks

Everything is built, tested and merged locally on mypc through `buildbox`; the iPhone
SDK and Swift toolchain exist only there. Never open a PR or start GitHub Actions:
`.github/workflows/native.yml` is a manual backup that runs only when the owner asks
for it.

- `buildbox verify` runs the checks on the current working tree; `buildbox gate <commit>`
  runs the full check on a clean commit before it ships. For one area, run
  `buildbox run --big ./scripts/native-local-checks.sh <ios|linux|gateway|services>`.
- The checks cover zay-core tests, the Swift bridge and Foundation-only logic tests, the
  iPhone app and both test bundles against the real iOS SDK, `build/ZayMusic-unsigned.ipa`
  (`buildbox pull build/ZayMusic-unsigned.ipa` returns it), gateway tests, Clippy, image
  and fixture smoke, ZayFetch tests, and the Linux release, Clippy and GTK driver.
- `ZayMusicTests` and `ZayMusicUITests` must keep compiling. Put new Foundation-only
  logic in `apps/ios/ZayMusic/Logic` with a test in `apps/ios/ZayMusicTests/Logic`.
- The local iPhone Simulator runs through the `ios-screenshots` skill: warm up first,
  build the simulator app with its ZayMusic builder
  (`~/.config/zaystack/skills/ios-screenshots/zaymusic/build-zaymusic`), and capture
  with `ios-shot` (MCP `fixture: "zaymusic"`). It accepts arm64 iPhoneSimulator `.app`
  bundles only, runs offline against fixtures, and proves layout, navigation and control
  wiring, not real audio routing, background playback, network or LiveContainer. In
  reports, say plainly what only a real iPhone can prove.

## Native clients

Use the iPhone listening experience as the reference for the Linux client
(`apps/linux`). Keep the shared core compatible with both. Linux UI checks
run in a private display and D-Bus session against `--desktop-fixtures` with
silent GStreamer output. Retrieve captures with
`buildbox pull build/native-screenshots`. Keep test profiles separate from
the user's `~/.local/share/zaymusic` catalog, pending label edits and audio.

## Rebuild and serve app changes

After every gateway or service change, rebuild and serve the version that is actually
being reviewed before reporting completion. The API gateway (`crates/zay-gateway`,
compose service `zaymusic`, container `zaymusic-gateway`) is served on loopback port
`3847`. Native client changes are verified with `buildbox` checks and, for UI,
simulator or Linux desktop captures. There is no web client.

The development stack stays stopped between uses because it holds several GiB on devbox.
From the main checkout, start its other services with `docker start zaymusic-navidrome
zaymusic-pot-provider zaymusic-browser zaymusic-zayfetch`, then build and start the gateway:

```sh
docker compose -f docker-compose.yml -f docker-compose.dev.yml --env-file dev.env up -d --build --no-deps zaymusic
```

From a worktree, keep data and `dev.env` anchored at `/home/isaiah/Projects/ZayMusic` and add a build-context override (see README). Then verify `/healthz` reports healthy and that `/rest/ping` and `/api/fetch/healthz` succeed through the gateway, without printing credentials, user IDs or resolved compose config.
When the review is finished, stop the stack: `docker stop zaymusic-gateway zaymusic-zayfetch
zaymusic-browser zaymusic-navidrome zaymusic-pot-provider`.

## Data and secrets

- Production data lives on fedora-server in `~/services/zaymusic/`: `music/`,
  `navidrome/`, `zayfetch/data/` (jobs, labels, listening history, followed artists),
  `browser/data/` and `releases/`. Protect it and never replace live data with a
  development copy. Back up music, catalog and job state together before migrations.
- Devbox data lives in `dev-music/`, `dev-navidrome/`, `dev-zayfetch/` and
  `browser/data/`.
- Credential files (key names only):
  - `dev.env` (devbox, gitignored): `NAVIDROME_USER`, `NAVIDROME_PASS`,
    `ZAYFETCH_TOKEN`, `LASTFM_API_KEY`, `NAVIDROME_URL`, `ZAYFETCH_URL`, `MUSIC_DIR`,
    `NAVIDROME_DATA_DIR`, `ZAYFETCH_DATA_DIR`, `APP_PORT`, `BROWSER_DATA_DIR`,
    `BROWSER_PORT`, `PUBLIC_REMOTE_BROWSER_URL`, `YTM_OAUTH_CLIENT_ID`,
    `YTM_OAUTH_CLIENT_SECRET`, `GOOGLE_EMAIL`, `GOOGLE_PASSWORD`,
    `GOOGLE_TOTP_SECRET`, `YOUTUBE_RELOGIN_MIN_MINUTES`.
  - fedora-server `~/services/zaymusic/.env` (mode 600): the same keys plus
    `SLSKD_USER`, `SLSKD_PASS`, `SLSKD_API_KEY`, `SLSKD_DATA_DIR`,
    `SLSKD_DOWNLOADS_DIR` and `YOUTUBE_SESSION_TOUCH_MINUTES`.
  - Credential stores: `browser/data/` (live Google browser session) and
    `zayfetch/data/cookies/youtube.txt` (pasted cookies).
- Use credentials with `with-secrets <file> -- <cmd>`; never read or print credential
  values, user IDs or resolved compose config. Use the account you already have instead
  of trying anonymous calls first.

## Deploy

- **Server (fedora-server, `~/services/zaymusic/`):** after `buildbox gate <rev>` and
  the checks pass, transfer the gateway and ZayFetch images tagged
  `zaymusic-zaymusic:<rev>` and `zaymusic-zayfetch:<rev>`, generate the compose file
  with `python3 scripts/production-compose.py <rev>` and install it as
  `~/services/zaymusic/docker-compose.yml`, then run
  `docker compose up -d --no-build --pull never` there. Keep the previous compose
  file and tags for rollback. From devbox, verify with `./scripts/wait-healthy.sh <rev>`
  and `./scripts/smoke.sh`; exact steps are in README.
- **Linux (mypc):** after the gate passes, run
  `./scripts/native-install-linux.sh --mypc` from the clean checkout on devbox.
  It uses buildbox to build, test and atomically install `~/.local/bin/zaymusic`
  and the ZayMusic launcher and icon. Verify the installed app on mypc.
- **iPhone (LiveContainer source):** build and check with `buildbox`. Stage
  `~/.local/share/zaymusic-builds/ZayMusic-<git-sha>.notes.txt` first, then atomically
  place the checked IPA beside it as `ZayMusic-<git-sha>.ipa`. The `zaymusic-source.path`
  unit runs `~/.local/lib/zaymusic-downloads/publish.py`, which publishes to
  `https://fedora-server.tailfc5dc.ts.net:8445/source.json?live=1`. Verify the published
  build, notes and IPA SHA-256 afterwards.

## In-app reports

Reports land in `~/agent-reports/zaymusic/` on fedora-server. Before asking Isaiah for
reproduction details, read his newest report: `ssh fedora-server ls -t ~/agent-reports/zaymusic | head`.

The production compose file mounts that host directory into the gateway container at
`/agent-reports`. Create it on fedora-server before deploying (`mkdir -p ~/agent-reports/zaymusic`);
the gateway deletes reports older than 30 days on each write.

## UI direction

When in doubt, copy Spotify’s UI and familiar music-app interaction patterns.

The iPhone main thread has a small stack. A single large SwiftUI `body` has crashed the
app before its first frame, which no local check can catch: give every screen, section
and row its own `View`, and keep the `AnyView` boundaries at tab roots and destinations.
