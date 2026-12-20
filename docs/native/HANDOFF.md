# Handoff

## Current state

- Source: /home/isaiah/Projects/ZayMusic (main) and the T3 worktree
  /home/isaiah/.t3/worktrees/ZayMusic/native-migration, both tracking origin/main.
- GitHub `RandomlyZay/ZayMusic` is PUBLIC with squashed history on `main` (owner's
  request). The README states it is personal and unlicensed; issues/wiki/projects off.
  Old history, PR #4, reviews and Actions runs: private `RandomlyZay/ZayMusic-archive-2026-10`
  plus the bundle in ~/.local/share/zaymusic-history/. All
  builds and checks, the IPA included, run locally on Linux; the Actions workflow is a
  manual backup that needs the owner's approval.
- Web client removed (owner override). Historical spec: 93f43ec:apps/web/... in the private archive repo or history bundle.
- Privacy: never read dev.env/.env, real keys/user IDs, browser storage, real settings
  screens or compiled credentials. Fixture data only. Agents may work on fedora-server
  through the tailnet-manager skill when a task needs it.

## Verified

- `./scripts/native-local-checks.sh` passes: core, Swift bridge, the app's logic tests,
  the app and both test bundles against the iOS SDK, Linux desktop, gateway and ZayFetch.
- The iPhone app's UX overhaul (tabs, navigation, Library, Search, player, queue, downloads,
  label picker, settings) is on `main`. DESIGN.md describes it.
- The owner resumed the Linux client. The ZayMusic desktop launcher on mypc uses the native GTK app. See TESTING.md for checks and installation.
- Apple run 40991220776 at 98ab134 (archive repo; same tree as the squashed commit): 18 unit and 4 UI tests passed.
  That was the last simulator run, and it predates the UX overhaul.
- PARITY.md distinguishes current mobile and desktop behavior from the historical web migration. TESTING.md lists the device checklist and known risks.

## Remaining

Only owner device checks remain (TESTING.md): the overhauled screens, LiveContainer background pause over
30 s, locked auto-next, audible gapless playback, airplane-mode offline, Tailscale
on Wi-Fi/cellular, and mypc hardware media keys. Fix whatever those checks reveal.
Production runs on fedora-server. See README.md for release and recovery details.
