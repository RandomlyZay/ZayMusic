# Agent instructions

## Builds and validation are local

Everything is built, tested and merged locally, the iPhone app included. Never open
a PR for iOS work, and never start GitHub Actions: `.github/workflows/native.yml` is a
manual backup that runs only when the owner asks for it. Hosted runners have run out
before, so development must not depend on them.

- `./scripts/native-local-checks.sh` runs every local check: the core, the iPhone app
  against the real iOS SDK, the gateway and ZayFetch. Pass a scope (`ios`, `gateway`,
  `services`) for part of it. It must pass before work lands on `main`.
- `python3 scripts/native-ios-linux.py ipa` builds `build/ZayMusic-unsigned.ipa` on Linux.
  `typecheck` compile-checks the app and both test bundles in seconds. Run
  `python3 scripts/native-ios-linux.py` for the toolchain it needs.
- There is no local iPhone simulator. `ZayMusicTests` and `ZayMusicUITests` must keep
  compiling, but only the Foundation-only logic in `apps/ios/ZayMusic/Logic` runs locally
  (`python3 scripts/native-ios-linux.py test`), so put new logic there with a test in
  `apps/ios/ZayMusicTests/Logic`. In reports, say plainly what only a real iPhone
  can prove.

## Client priority

The Linux client (`apps/linux`) is paused until the iOS app is perfected. Do not
build, test, fix or port changes to it, and do not run the `native-linux-*`
scripts. When a shared-core change would break it, note that in the report
instead of fixing it. This lasts until the owner says otherwise.

## Rebuild and serve app changes

After every gateway or service change, rebuild and serve the version that is actually being reviewed before reporting completion. The API gateway (`crates/zay-gateway`, compose service `zaymusic`, container `zaymusic-gateway`) is served on loopback port `3847`. Native client changes are verified with their own scripts (`scripts/native-*.sh`); there is no web client.

From the main checkout:

```sh
docker compose -f docker-compose.yml -f docker-compose.dev.yml --env-file dev.env up -d --build --no-deps zaymusic
```

From a worktree, keep data and `dev.env` anchored at `/home/isaiah/Projects/ZayMusic` and add a build-context override (see README). Then verify `/healthz` reports healthy and that `/rest/ping` and `/api/fetch/healthz` succeed through the gateway, without printing credentials, user IDs or resolved compose config.

## UI direction

When in doubt, copy Spotify’s UI and familiar music-app interaction patterns.

The iPhone main thread has a small stack. A single large SwiftUI `body` has crashed the
app before its first frame, which no local check can catch: give every screen, section
and row its own `View`, and keep the `AnyView` boundaries at tab roots and destinations.
