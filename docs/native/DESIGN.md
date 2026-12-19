# Native client design

Both clients follow familiar Spotify structure — a library sidebar on Linux, tabs
and bottom sheets on iPhone — built from each platform's own components. This file
is the reference for layout, tokens and component choices; DECISIONS.md records why.

## Principles

1. **Native components first.** Use stock GTK4/libadwaita and SwiftUI/UIKit controls
   for lists, navigation, sheets, menus, dialogs, sliders, switches, toasts and
   empty states. Improve composition, artwork, hierarchy, spacing, colour and type
   around them. Do not draw imitation widgets or replace working platform behaviour
   (selection, keyboard focus, context menus, swipe actions, accessibility) with
   custom gesture-heavy controls.
2. **Artwork carries the identity.** Every song, album, artist and playlist row has a
   square tile (round for artists). Real cover art comes from the gateway through the
   shared core; until it arrives, or if none exists, a deliberate placeholder shows.
3. **Restrained green.** `#1ED760` marks only play buttons, the now-playing title,
   enabled switches/toggles, active shuffle/repeat and the "downloaded" indicator.
   Chrome and secondary text are white/grey. Subtitles are never tinted.
4. **Only real data.** Headers show facts from the server (owner, artist, year, song
   count, total length). No invented recents, activity, play counts or greetings
   other than the local time of day.

## Tokens

| Token | Value |
|---|---|
| Background | `#121212` content, `#000000` Linux sidebar; iOS system black |
| Elevated surface | `white 16%` (iOS mini player, search field) |
| Accent | `#1ED760` (hover `#3BE477`), on-accent text black |
| Secondary text | Linux `alpha(white, .62–.70)`; iOS `.secondary` |
| Type | System font (Adwaita Sans/Cantarell; SF Pro). Hero 44 px/800 on Linux, `.title2.bold` on iPhone; track title 600 weight/`.body`; meta caption/`.subheadline` |
| Art radius | 4 px rows, 8 px large tiles, circle for artists |
| Art sizes | Linux 32 sidebar, 40 track, 52 browse, 56 player, 192 hero. iPhone 40 mini player, 48 rows, 52 library, 220 hero, full width in Now Playing |

**Placeholders:** a diagonal gradient chosen from eight muted hue pairs by a hash of
the item name, with a white symbolic glyph for the kind (note, disc, person, list,
guitar). Liked Songs uses the familiar violet→mint gradient with a heart. Both
clients use the same palette.

## Linux (Relm4, GTK4, libadwaita 1.5+)

- `AdwApplicationWindow` → `AdwOverlaySplitView`. Sidebar: `AdwToolbarView` with a
  header and a `.navigation-sidebar` `GtkListBox`: Home, Search; *Your Library*
  (Liked Songs, Playlists, Albums, Artists, Downloads, Queue); *Browse* (New music,
  All Albums, All Artists, Settings); *Playlists* with each playlist's cover.
- Content: `AdwToolbarView` with an `AdwHeaderBar` holding a clamped
  `GtkSearchEntry` and a primary `GtkMenuButton` (Autoplay check item, Settings), an
  `AdwBanner` for offline mode, and an `AdwToastOverlay` for transient messages.
- Page header: collections and Liked Songs show a 192 px cover, kind label, large
  title and real meta. Other pages show a `title-1` heading and count; Home uses a
  time-of-day greeting.
- Action row: green circular Play, Shuffle, Fresh shuffle menu (sparse/dense),
  Download all, and a `view-more` popover menu for collection actions. Playlists
  shows a pill **New playlist** button. Queue shows an Autoplay `GtkSwitch`.
- Track rows (`GtkListBox`, activate to play): index or track number, 40 px art,
  title over artist (Preview badge for YouTube items), album column, download
  badge/progress, duration and a `GtkMenuButton` with a sectioned `GMenu` popover.
  Queue rows add up/down/remove icon buttons. Home and Queue are split into titled
  sections (Your top songs / Rediscover; Next in queue / Main queue).
- Browse rows: 52 px art, name, "Album · Artist · Year", "Playlist · N songs",
  "Artist · N albums", with a popover menu for downloads/rename/delete.
- Dialogs: `AdwAlertDialog` for create/rename (with an entry), delete and remove-all
  confirmations; `AdwDialog` with a boxed list for Add to playlist.
- Player bar (`GtkCenterBox`): 56 px art, title/artist; shuffle and repeat
  `GtkToggleButton`s, previous/next, white circular play/pause, elapsed and total
  labels around a seek `GtkScale`; a Queue toggle on the right.
- Empty and error states use `AdwStatusPage`; loading uses `GtkSpinner`. Settings is
  a `.boxed-list` with an `AdwSwitchRow` and informational `AdwActionRow`s.

## iPhone (SwiftUI, iOS 17)

- Home, Search and Library have independent navigation stacks. Home has recent music,
  quick shuffles and a short set of recommendations. There is no Settings screen:
  Library's options menu opens Downloads and Report a problem.
- Search reads library matches and any saved results immediately, then uses
  YouTube Music’s live order for songs, albums and artists. A saved recording
  takes the matching upload’s position. If the original upload ID is known,
  a separate video keeps its own place. The top result gets larger artwork and a prominent
  title. Search distinguishes YouTube videos from YouTube Music songs even
  when the title and artist match. Track rows show the album and duration
  when available. Tapping either version plays its audio, keeps the explicit queue and
  lets Autoplay supply related music afterwards. Playback retries silently
  before skipping.
- An artist opens with its portrait and any saved tracks. The first five
  popular songs stay visible as the page loads. See more expands the song list.
  Albums and Singles & EPs each show up to eight covers. See all opens the
  searchable release list, which continues filling in while it is open.
  Opening the page leaves Follow unchanged. Play uses the ranked songs for a
  YouTube Music artist and the complete library track list for a saved local artist.
  A failed release lookup leaves the loaded shelves usable and offers Retry.
- The radio button beside Follow offers Artist Radio and Shuffle My Library.
  Artist Radio plays the artist and similar acts, using a song as the starting
  point when YouTube Music has no station. Shuffle My Library plays only saved
  tracks that credit the artist, including guest appearances. An empty selection
  leaves the current queue playing. Both choices preserve the Autoplay setting.
- Start Radio in a song menu or Now Playing starts the selected song and
  replaces the queue with YouTube Music’s station for that recording. The
  current song keeps its position when selected. YouTube Music supplies the
  order and refills, even with Autoplay off. If the station is unavailable,
  the song keeps playing and the queue shows the error.
- The + button opens labels. Each tap updates the green checkmark and count
  immediately, including offline. Tap again to undo a new song’s label even
  while the song is saving. Closing the sheet keeps the latest choice.
  Bulk edits only add labels. A heart is independent and requires a home for the song.
- Labels and Liked Songs shuffle. Saved albums stay in track order and count as
  a home. The album + applies labels to all tracks. A label mix matches all
  the selected labels by default and can switch to any.
- Confirm removal of a previously saved song’s last label when no saved album remains. Undo can
  restore a song. The server retains it for seven days from removal.
- Account imports have ended. Pasted playlist links still work in Search.
- Library audio syncs automatically on Wi-Fi and cellular, including the first
  sync and bulk edits. Pause in Downloads suspends transfers until Resume,
  including after relaunch. Streaming and library edits remain available.
  When space is limited, preserve downloaded
  music and prioritize liked songs.
- The server address is fixed. Google authorization is renewed on the server.
  The server manages its own browser session. Downloads shows sync progress, Pause or
  Resume, and storage usage.

## Accessibility and test hooks

Artwork is decorative (`accessibilityHidden` / `img` role with the item name on
Linux). Icon-only buttons have labels/tooltips. Stable iOS identifiers:
`collection-actions`, `playlist-selected-song`, `row-<id>` (value
"Playlist position N"), `mini-player`. Picker rows keep the playlist name as their
label and expose the song count as the value. Linux headless tests use the
`ZAY_UI_READY_FILE` marker and window-relative coordinates for the 1100×760 layout.
