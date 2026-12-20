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
3. **Restrained green.** `#1ED760` marks play buttons, the now-playing title,
   enabled switches, active shuffle and repeat.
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
| Type | System font (Adwaita Sans/Cantarell; SF Pro). Hero 42 px/800 on Linux, `.title2.bold` on iPhone; track title 600 weight/`.body`; meta caption/`.subheadline` |
| Art radius | 4 px rows, 8 px large tiles, circle for artists |
| Art sizes | Linux 44 sidebar and track, 56 player, 96–160 shelf, 100–176 collection, 100–192 artist, up to 360 Now Playing. iPhone 40 mini player, 48 rows, 52 library, 220 hero, full width in Now Playing |

**Placeholders:** a diagonal gradient chosen from eight muted hue pairs by a hash of
the item name, with a white symbolic glyph for the kind (note, disc, person, list,
guitar). Liked Songs uses the familiar violet→mint gradient with a heart. Both
clients use the same palette.

## Linux (Relm4, GTK4, libadwaita 1.5+)

- `AdwApplicationWindow` and `AdwOverlaySplitView` keep the library visible on
  wide screens. The sidebar folds away at narrow widths. It has Home, pinned
  Liked Songs and Listen Later, searchable Labels, Albums and Artists and a label
  mix action. The header retains a drag target and follows the desktop's
  window-button placement when the sidebar folds away.
  The filters scroll with the library so the player stays visible even when
  the sidebar is closed.
- Back and forward keep each destination's search, sort and scroll position.
  Global search accepts text and YouTube links. Results mix library, YouTube
  Music and YouTube versions, name the source on the second line and preserve the provider's
  ranking. Browse, history, shortcuts and reporting live in the main menu.
- Home pairs a local greeting with up to six quick-play tiles and horizontal
  shelves. Titles wrap to two lines. Hover or focus a song for its menu.
  Album, artist and Now Playing backgrounds use a dark tint sampled
  from the cover. Collection controls pause and resume the active selection.
  Liked Songs and labels start shuffled. Albums start in track order.
- Long collections, search results and queues use a continuous GTK list.
  Only mapped pictures request artwork. Song rows use a shared context menu and direct label picker. The picker
  shows complete and partial selections and confirms removal from the last
  home. The label mix can require all selected labels or any of them.
- Artists have Follow, Artist Radio, Shuffle My Library, Popular and release
  shelves. Cached content stays useful during discography updates.
- The player spans the window below the sidebar and page, with progress,
  volume, modes and queue. Now Playing enlarges the cover and provides song
  actions. In short windows the details sit beside the cover. The queue groups
  explicit requests, context and suggestions. Autoplay stays below the scrolling
  tracks, except in modes that already manage their own suggestions. Dragging
  and move buttons both work across lanes. Remove and Clear offer Undo.
- The app downloads eligible music automatically. Music remains in its normal
  collections when the connection drops. The Downloads dialog in the main
  menu shows progress, storage and Pause or Resume. Connection errors appear
  when a page or song cannot load.
- Dialogs use libadwaita controls, optional notes for reports, and inline
  validation plus discard protection for tag edits. Loading, empty and failure
  states have dedicated layouts and retain navigation.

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
`ZAY_UI_READY_FILE` marker to read widget bounds and state at multiple window sizes.
