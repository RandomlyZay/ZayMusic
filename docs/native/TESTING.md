# Testing native clients

The web client has been retired at the owner’s request. PARITY.md records each
feature's implementation and evidence; this file separates automated fixture and
simulator evidence from checks that need the owner's iPhone or mypc hardware.

## iPhone

With Tailscale connected, update ZayMusic from its source in LiveContainer.
For a first install, add `https://fedora-server.tailfc5dc.ts.net:8445/source.json?live=1`
as a source in LiveContainer, then install and launch ZayMusic.

On Linux, `python3 scripts/native-ios-linux.py ipa` writes
`build/ZayMusic-unsigned.ipa`. Stage `ZayMusic-<commit>.notes.txt` beside
`ZayMusic-<commit>.ipa` before publishing the archive. Write a short headline
on the first line and a few sentences about what changed and how to use it
below. LiveContainer shows the notes under the source name and the headline
on the app row. Each build uses only its own notes.

After publishing, check the headline and notes in Sources before tapping
Install. Verify the build number, size and SHA-256 against the tested IPA.
Check that the production source sends `Cache-Control: no-store`. If a listing
from before that change remains cached, add the address above under Sources → +.
Once the new listing shows the correct build, swipe left on the old address
without `?live=1` in the same dialog and remove just that source.

The app icon is drawn in `apps/ios/AppIcon.svg`. Asset catalogs can't be compiled on
Linux, so `python3 scripts/native-ios-icon.py` renders it into the loose PNGs in
`apps/ios/ZayMusic/AppIcon` that `CFBundleIcons` names; commit them after changing the SVG.
The IPA build fails if an icon it names is missing.

The build fails unless the app links the iOS 26 or newer SDK (the system glass design
depends on it), keeps iOS 17 as its minimum, declares background audio and is unsigned.

For local layout, navigation and control-wiring checks, follow the iPhone Simulator
workflow in AGENTS.md's Checks section. Simulator runs use offline fixtures and do not
prove real audio routing, background playback, network or LiveContainer behavior; the
"Prioritized device checklist" below still needs the iPhone. The last macOS simulator
run was run 40991220776 at 98ab134: 18 unit and 4 UI tests passed and 26 captures were
reviewed. Screens have changed since.

## Linux

Run from devbox. All builds and tests run on mypc via buildbox.

Use the real music library for visual reviews. Pick a new private output
directory each run and keep the captures out of source control and public logs.

```sh
gallery="build/native-library-$(date +%Y%m%d-%H%M%S)"
BUILDBOX_NO_FALLBACK=1 buildbox run --big ./scripts/native-linux-library.py "$gallery"
buildbox pull "$gallery"
```

The gallery uses the installed executable by default. To check a working build,
append `--binary target/release/zaymusic-linux` to the gallery command after
building it. It needs a synced desktop catalog, an online gateway and filesystem
reflink support. It opens the original SQLite database read-only, clones ready
audio into a temporary profile, and prepares a real label paused in a private
queue. It checks the ends of long labels and queues and captures wide, compact,
portrait (540 × 960) and minimum (480 × 400) layouts in a private display and
D-Bus session. It checks that the player remains reachable with a folded sidebar.
It skips absent collections and never copies the user's pending edits. Treat
the resulting PNGs as personal data.

The full Linux check and installer first run the local appearance check.
To run it alone, use `buildbox run --big ./scripts/native-linux-library.py --check`.
It reads the current GTK stylesheet, GNOME font, icon and window settings and
uses the default renderer. It loads the local library snapshot if available
into a temporary catalog with a disconnected origin. It checks actual pixels
in both the toolbar and main pane, opens a collection and its song menu and
verifies the title-bar drag target at portrait width. No screenshots or
personal metadata are saved in the build tree.

Run the repeatable release checks separately. They exercise edits, deletion,
report submission, empty states and outages against disposable data.

```sh
buildbox run --big ./scripts/native-local-checks.sh linux
buildbox pull build/native-screenshots build/native-desktop-app.log
buildbox gate "$(git rev-parse HEAD)"
./scripts/native-install-linux.sh --mypc
```

The Linux check runs the core and desktop tests, Clippy with warnings as errors,
desktop entry validation, an optimized build and the GTK driver. The full gate
also runs the iPhone, gateway and service checks. A Fedora desktop with GTK 4.14+,
libadwaita 1.5+, GStreamer playbin3, HTTP, Opus, AAC and WAV plugins is required.
The build script uses a local toolchain when the development headers are
available. Otherwise it builds a rootless Podman image from
`apps/linux/Containerfile`. The UI checks use Xvfb, xdotool, a private D-Bus
session, gdbus, Python 3, PyGObject, the GNOME settings schemas and Pillow.
The offline resume check uses
`gst-launch-1.0` with the Opus encoder and Ogg muxer to create a short
recording with a quiet ending. It verifies the duration before Play, two paused
seeks across relaunches and the transition to a different audio format.
Playback goes to a synchronized fake sink.

`scripts/native-linux-smoke.sh` accepts `--catalog`, `--editing`, `--states`,
`--end`, `--resume` or `--handoff` for an individual scenario. With no arguments it runs them all.
The script creates a fresh data directory. The driver clicks mapped GTK controls
and checks the resulting UI, SQLite state, MPRIS properties and loopback server
mutations. It fails on GTK layout warnings. Use `ZAY_TEST_TRACE=1` for a click
trace. Test profiles and the fixture server are disposable. Never point the
driver at a real library.

`scripts/native-fixture-server.py --desktop-fixtures` provides an isolated music
catalog with stream-only items, labels, search results and artist discographies.
Its `/api/fetch/__fixture/config` endpoint accepts JSON with `empty`, `fail` or
`hold`. The latter two are lists of request path fragments. An empty list
clears a fault or releases blocked requests. Use `{"reset":true}` to reset the
catalog. These controls exist only in desktop fixture mode.

Launch **ZayMusic** from the application menu. The binary lives in
`~/.local/bin/zaymusic`. Updates replace files atomically and leave the
production catalog and audio in `$XDG_DATA_HOME/zaymusic` (normally
`~/.local/share/zaymusic`). The production server is the same Tailscale HTTPS
origin as on iPhone. Setting `ZAY_SERVER` to another origin creates a separate
catalog, label outbox and audio directory for that origin. Credentials stay on
the gateway.

The driver checks the audio clock, MPRIS duration, seeking and automatic
transitions on local stereo and HTTP range fixtures with known silent
endings. A separate three-track check verifies handoff order and history.
Core tests decode Ogg Opus with a nonzero first granule, verify the final
note against a full linear decode and check that playback preserves the
original bytes. For output timing, use a separate PipeWire session with a
private stereo sink, a disconnected copy of downloaded music and no physical
devices. Compare the monitor stream with independent decodes of both songs
on either side of the handoff. Include a natural end and a measured release.
Listening through physical speakers, assessing the
audible transition between tracks and testing hardware media keys require
the actual output route and keyboard.

## Prioritized device checklist

1. Under LiveContainer, play, lock the phone, pause for over 30 seconds, then resume
   from the lock screen. Repeat after switching to another app.
2. While locked, let several tracks finish through priority and main queues.
   Confirm auto-advance continues without foregrounding the app. Compare the
   Lock Screen title, artwork and remaining time with the song you hear. Repeat
   in Now Playing and the mini-player with downloaded songs and streams. Check
   a track with several seconds of trailing silence, a quiet fade and a pause
   before a final note. The silent tail should be short and the final note
   should play. Skip twice in quick succession, change Play Next, repeat a song,
   then turn repeat and Autoplay off. The last song should stop at zero remaining.
3. Listen to a continuous album on iPhone and mypc, including real Navidrome Opus/AAC.
   Repeat with shuffle/repeat and priority insertions. Silent WAV tests cannot
   establish whether real audio has a gap. Check a cold Opus stream, a seek near
   the end and a newly synced Opus song in airplane mode. At moderate iPhone
   volume, compare a song with a negative ReplayGain tag to the same recording
   played without normalization. Check the stream and the download, skip away
   and back, then start radio from the song. Its level should stay the same.
   Start the update with older ALAC or AAC downloads,
   pause it partway through and confirm both old and new songs play offline.
   Resume it, watch storage fall, and check that a second refresh leaves it stable.
   Interrupt a transfer mid-song, relaunch and verify that the assembled file
   plays from start to end. For an Opus mix longer than four hours, also seek
   past 3 h 10 min in airplane mode and check the last few seconds.
4. Let the library sync on Wi-Fi. Relaunch in airplane mode, open a previously
   unvisited label and play a downloaded track. Check an album plays in order.
5. Reach the server over Tailscale on Wi-Fi and cellular. Interrupt and restore
   connectivity during playback and background downloads.
6. On mypc verify MPRIS metadata, play/pause, next/previous, seek and hardware media
   keys while another application has keyboard focus.
7. Check calls, Bluetooth/headphone removal, automatic retries,
   large/concurrently edited playlists and downloads while suspended.
8. Tap a label and swipe down. Check persistence after relaunch, add-only bulk
   edits, final-home confirmation, Undo and automatic recovery of the phone copy.
   Toggle the same label twice during a refresh and reopen it to verify the last
   choice stuck. Save a new song to two labels. Check that each row keeps its
   normal brightness, green checkmark and song count, including after reopening
   the sheet. Neither the sheet nor VoiceOver should announce download progress.
   Tap one label again during a save and close the sheet. Check on reopening
   that it stays unchecked, the other label stays green, and the counts agree.
   After the transfer, only the selected label should contain the song, once.
9. Add a playlist from a pasted link on cellular. Confirm initial sync and audio upgrades
   keep transferring across a switch to Wi-Fi. Check that low storage preserves existing downloads.
   With songs downloaded, open Downloads from Library's options menu and verify it
   shows progress and storage without tracks, search or sort controls.
   Tap Pause during a transfer. Keep playing music, refresh, switch
   networks and relaunch. Verify downloads stay paused, then tap Resume and
   confirm the current transfers and queued songs finish.
10. Upgrade from the old build. Confirm the app reaches fedora-server without
    entering a URL. Search for Love by Musiq Soulchild, play and seek, then check
    the explicit queue, Autoplay and a failed song's Retry and other versions.
    Search for Daft Punk and Random Access Memories. Verify the top artist and
    album open, the Songs, Albums and Artists filters keep the result order,
    and an artist can be opened without following it.
11. On iOS 27 check the glass tabs, mini-player touch targets, collection sheets and
   Now Playing at the phone's display/text sizes.
12. Time taps on previously unplayed search results below the first two preview
    rows, then on the first two prepared rows and an undownloaded library track.
    Check the first audible note, seek, skip rapidly and confirm the last selection
    plays with the correct queue. The playback log measures the transition to
    `.playing`. Audio routing and hardware can add time before sound is audible.
13. Open a YouTube Music artist with many releases, such as Björk. Tap Follow
    while the page is still loading. Check that the button stays in sync with
    Your Library. Expand Popular, play a row, then use See all on both release
    shelves. Search by year, open an older release and go back twice. Check
    that the list keeps its search and the artist page keeps its scroll position.
    Try large text, interrupt a first visit and retry, then reopen a previously
    loaded page in airplane mode. Check that saved covers and releases remain
    visible. Only tracks downloaded to the phone are guaranteed to play offline.
14. On a large label, sort by title and quickly change the search text. Play
    a visible match, then immediately tap a different track. Check the last
    tap wins, Next uses the visible order and Edit order uses the original
    label order. Skip several tracks, relaunch and verify the last track is
    restored paused with its upcoming queue intact.
15. Turn Autoplay off. From a search artist, tap the radio icon beside Follow
    and choose Artist Radio while Popular is loading. Pause, resume and skip
    during the first refill. Check the station includes related artists. Switch
    to an ordinary queue, turn Autoplay on, then choose Shuffle My Library for
    a library artist. Check guest credits, no streaming-only Listen Later items,
    and a stop after the last saved track. Repeat on a search artist with no
    saved songs and check the current queue stays intact. Verify an ordinary
    queue still has Autoplay on.
16. With Autoplay off, long-press a saved song and choose Start Radio. Verify the
    selected song plays immediately and the queue fills with YouTube Music
    tracks. Choose Start Radio from Now Playing partway through a song and
    listen for uninterrupted playback at the same position. Pause and resume
    while the queue loads. Repeat from an online search result, skip near the
    end of the queue and verify the station refills after relaunch. Start a
    different album while a station loads and check that the album keeps its
    track order and Autoplay is still off.

## Local validation

Every check runs locally. Nothing starts a GitHub runner, and no PR is needed.
Run `buildbox verify` on the working tree or `buildbox gate <commit>` on a clean
commit. Run `buildbox run --big ./scripts/native-local-checks.sh <scope>` for
one area.

- `linux` covers the Rust core and desktop, the launcher and the GTK playback,
  editing and recovery scenarios above.
- `ios`: the Rust core's tests, the generated Swift bridge and the app's Foundation-only
  logic on Linux, then the whole app and both test bundles compiled against the real iOS
  SDK, then the IPA with its linkage and metadata checks.
- `gateway`: gateway tests and Clippy, the container build and a fixture smoke test.
- `services`: the Python tests inside the ZayFetch container.

Docker or Podman works. All fixtures use fake credentials. The iPhone build needs a
swift.org toolchain at least as new as the SDK, an Apple SDK unpacked by
[xtool](https://github.com/xtool-org/xtool) (`xtool sdk install Xcode.xip`; no Apple
sign-in), Rust's `aarch64-apple-ios` target, clang, zip and PyYAML.

For live dev-only checks, separately run
`ZAY_SERVER=https://devbox.tailfc5dc.ts.net:8445 cargo run -p zay-core --example playlist_smoke`.
It cleans up its temporary playlist and logs no account IDs.

The simulator tests still exist for `.github/workflows/native.yml`, a manual backup that
only the owner starts.

## Current evidence and known risks

The clean gate runs on mypc and includes all four scopes above. The desktop
driver covers delayed search, library and queue drag-and-drop, label edits
across restarts, overlapping removals, tag validation and failed-save recovery,
report delivery to the fixture server, and offline playback. It checks MPRIS
properties and track history through automatic handoffs at the recorded level.
Inspect `build/native-desktop-app.log` for GTK diagnostics and
`build/native-screenshots/` for wide and compact windows.

Backend tag editing is served by ZayFetch. An empty native tag-edit request
was rejected through the live gateway before file lookup; no real library song was
edited. Test tag edits on a disposable track first.

Simulator evidence is fixture data on a loopback server. It establishes layout,
navigation, control wiring and AVQueuePlayer sequencing, not real network, codec
or background behavior. The device checklist above is still required, highest
priority first: LiveContainer background pause over 30 seconds, locked auto-next,
audible gapless playback, airplane-mode offline, Tailscale on Wi-Fi/cellular, and
mypc hardware MPRIS/media keys. None has been verified on physical hardware.

Other known risks:
- LiveContainer may handle background URLSession completion differently from a
  normally installed app; suspended downloads need a device check.
- Simulator UI runs log a SwiftUI warning about a UIKit toolbar added to a hosting
  view (collection navigation and queue sheet). Tests pass; check the toolbars on
  the phone.
- The Xvfb driver uses Cairo and reduced motion. Check the installed app with
  the default Wayland renderer as well.
- The historical web migration table in PARITY.md describes older checks.
  Use the current listening experience table for the desktop release.
