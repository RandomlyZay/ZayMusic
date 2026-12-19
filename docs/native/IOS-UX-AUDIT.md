# ZayMusic iOS — UX audit for owner review

Two independent read-only audits of `apps/ios` (Claude Opus 5.5 and GPT-6.1 Sol on high), merged and de-duplicated.
Nothing in the app was changed. File references are relative to `apps/ios/ZayMusic/` unless a path is given.

**How to review:** under each item, tick one box. **Good** means fix it as described. **Partial** means fix it, but with your correction. **False positive** means drop it.
Or just reply with something like `UX-12 FP, UX-30 partial: keep cookies on the main page`.

- **Source:** *Both* means both auditors found it on their own (strongest signal). *Claude* or *Sol* means only one did.
- **Reviewer note:** where the merge pass checked a claim or thinks it may be wrong or your call, it says so. Read these first.
- **Severity:** Critical means it breaks everyday use; High means a frequent annoyance or a missing core feature; Medium means it's noticeable; Low means polish.

## Your five examples

| Your complaint | Verdict from the code | Item |
|---|---|---|
| Playback controls in Settings | Confirmed: Autoplay, Volume, Shuffle toggle, "Cycle repeat" | UX-01 |
| Playlists at the bottom of Library | Confirmed: about 17 fixed links come before your playlists | UX-04 |
| Volume slider in Now Playing | Confirmed: it's an in-app gain separate from system volume, and it's duplicated in Settings | UX-37 |
| Favorite instead of Previous in the mini-player | Confirmed: Like, Play and Next, no Previous | UX-46 |
| Long press to do anything with a song | Confirmed: no "…" on rows; the only swipe is "Play next" (plus Remove in the queue) | UX-14 |

## Index

| ID | Title | Sev | Source |
|---|---|---|---|
| UX-01 | Playback controls live in Settings | Critical | Both |
| UX-02 | Settings is a whole tab | Medium | Claude |
| UX-03 | Shuffle/repeat/autoplay/volume/downloads/queue each exist in 2–3 places | Medium | Claude |
| UX-04 | Your playlists are buried under ~17 menu links | Critical | Both |
| UX-05 | Library filter is duplicated and hidden; the label shows only the sort | Medium | Both |
| UX-06 | Near-duplicate Library entries (Albums vs All Albums, three "Recent"s…) | High | Claude |
| UX-07 | ZayFetch admin tools and a failure badge sit in Library | Medium | Claude |
| UX-08 | Library items have no actions (rename/delete/download/unfollow) | High | Both |
| UX-09 | No visible "New playlist" button | High | Both |
| UX-10 | Library loading and failure show nothing | High | Sol |
| UX-11 | Library list stale after creating/deleting playlists | Medium | Sol |
| UX-12 | "Library" means two different things | Medium | Claude |
| UX-13 | Playlist picker: no search, no loading/empty state | Medium | Sol |
| UX-14 | Song actions need a long press: no "…" on rows | Critical | Both |
| UX-15 | Song menu is a flat ~15-item list mixing everyday and destructive actions | High | Claude |
| UX-16 | Three "add to queue" verbs | High | Both |
| UX-17 | Now-playing row shown by green text only | Medium | Sol |
| UX-18 | Album tracklists repeat the cover on every row, with no track numbers | Medium | Claude |
| UX-19 | Fake in-place navigation: no swipe-back, re-tapping the tab doesn't go back to the start | High | Both |
| UX-20 | "Go to album/artist" from the player jumps to the Home tab | Medium | Both |
| UX-21 | Connection-warning row jumps you to the Settings tab | Low | Claude |
| UX-22 | Plain Play shuffles playlists and Liked Songs | High | Both |
| UX-23 | Artist page is only an album list: no Popular songs, no Play | High | Both |
| UX-24 | Collection "…" opens a half-sheet called "Collection actions" | Medium | Claude |
| UX-25 | Playlists/Liked/Downloads have no search or sort inside them | High | Sol |
| UX-26 | Albums/playlists can't be added to the queue as a whole | Medium | Sol |
| UX-27 | Saved albums can't be added to a playlist as a whole | Medium | Sol |
| UX-28 | Playlist reorder is one step per long-press | High | Both |
| UX-29 | Removing a playlist track: no undo | Medium | Both |
| UX-30 | Empty playlist/Liked page has no next step | Medium | Sol |
| UX-31 | Opening any collection blanks the page and shows a spinner, even when cached | Low | Claude |
| UX-32 | Header says "Now Playing" instead of "Playing from …"; title/artist not tappable | Medium | Both |
| UX-33 | Long titles/artists cut off; no album line | Medium | Both |
| UX-34 | Artwork capped small; background colour from a title hash | Low | Claude |
| UX-35 | Shuffle/repeat/prev/next hit targets below 44pt | Medium | Both |
| UX-36 | Player layout can't flex for large text or errors | High | Sol |
| UX-37 | Volume slider in Now Playing | High | Both |
| UX-38 | Player song menu missing items; Download shown when already downloaded | Low | Claude |
| UX-39 | Like/Add/Download from the player gives no visible feedback | High | Sol |
| UX-40 | No buffering/connecting state | High | Sol |
| UX-41 | Queue lanes called "Next in queue" / "Main queue" | Medium | Both |
| UX-42 | Queue: no drag reorder, no move between sections | High | Both |
| UX-43 | Queue can't be cleared | Medium | Both |
| UX-44 | Two different queue screens | Medium | Both |
| UX-45 | Queue errors hidden behind the sheet; autoplay songs not marked | High | Sol |
| UX-46 | Mini-player: Like instead of Previous | High | Both |
| UX-47 | Mini-player shown when nothing is playing | Medium | Both |
| UX-48 | Search uses a hand-made field instead of the stock search bar | Medium | Claude |
| UX-49 | Two overlapping search filters | High | Claude |
| UX-50 | YouTube "PREVIEW" songs can only be added by long press | Medium | Claude |
| UX-51 | Bulk-select uses hand-drawn checkboxes | Medium | Sol |
| UX-52 | Home is vertical song lists, not shelves | Medium | Claude |
| UX-53 | Feedback is a row at the top of the list | High | Both |
| UX-54 | "Success" can show after a failure; notices linger across tabs | Medium | Sol |
| UX-55 | Empty screens all say "Nothing here yet" | Medium | Sol |
| UX-56 | Download all never shows progress/done; can't remove | Medium | Both |
| UX-57 | Downloads page mixes ready, pending and failed songs | Medium | Sol |
| UX-58 | Download/remove failures are silent | High | Sol |
| UX-59 | No Wi-Fi-only download option | Medium | Sol |
| UX-60 | Storage shows used bytes only | Low | Sol |
| UX-61 | Settings front page is server/cookie/OAuth admin | Medium | Both |
| UX-62 | Changing server requires an app restart | High | Both |
| UX-63 | Settings messages appear at the top, off-screen; no spinner | Low | Both |
| UX-64 | Settings keeps showing "Connected" after the server drops | Medium | Sol |
| UX-65 | Jobs/Imports buttons can be tapped repeatedly; raw status strings | Medium | Both |
| UX-66 | Import "Track details" is a static snapshot | Medium | Sol |
| UX-67 | Tag editor discards edits on swipe | Medium | Sol |
| UX-68 | Bad Year/Track input silently clears the tag | Medium | Sol |
| UX-69 | VoiceOver can't reach row actions | Medium | Claude |
| UX-70 | Forced dark mode + global white tint | Low | Both |
| UX-71 | Lists keyed by position → glitchy animations | Low | Claude |
| UX-72 | Constant polling (queue 2s, jobs 3s, settings 5s) | Low | Claude |

---

## 1. App structure and tabs

### UX-01 · Playback controls live in Settings — Critical · Both
**Evidence:** `Management.swift:176-190`. The "Playback" section has Autoplay, a Volume slider, a Shuffle toggle, a "Cycle repeat" button and a Repeat label.
**Problem:** Shuffle and repeat are properties of what's playing now. Spotify and Apple Music only have them on the player and queue. Settings shouldn't be a remote control.
**Fix:** Remove Volume, Shuffle and Repeat. Keep Autoplay only if you want it as a preference (it's also in the queue).
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-02 · Settings takes a whole tab — Medium · Claude
**Evidence:** `App.swift:857-859`. The tabs are Home, Search, Library, Settings.
**Problem:** Spotify puts settings behind the profile or gear button on Home and uses the tab slot for content. A tab you rarely visit wastes a quarter of the tab bar.
**Fix:** Add a gear toolbar button on Home (or Library) that pushes Settings. Drop the tab.
**Reviewer note:** Your call. Some people prefer the tab.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-03 · The same controls exist in 2–3 places — Medium · Claude
**Evidence:**
- Shuffle and repeat: Now Playing (`Design.swift:308-334`), Queue toolbar (`Queue.swift:47-57`) and Settings.
- Autoplay: Queue (`Queue.swift:32`) and Settings.
- Volume: Now Playing and Settings.
- Downloads: Library (`App.swift:1081`) and Settings → Manage downloads (`Management.swift:288`).
- Queue: Library link and Now Playing sheet (see UX-44).

**Problem:** Each duplicate is another place to learn and another place for state to look inconsistent.
**Fix:** Give each control one home: shuffle and repeat on the player, autoplay in the queue, downloads in Library.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

## 2. Library

### UX-04 · Your playlists are buried under ~17 menu links — Critical · Both
**Evidence:** `App.swift:1075-1134`. Several fixed sections come before your items, then "All in Your Library":
- Liked Songs, Downloads, Queue
- **Collections:** Playlists, Albums, Artists
- **Browse:** All Albums, All Artists, Songs, Genres, Recently Added, Recently Played, Recent Songs, Recent Collections
- **ZayFetch:** Jobs, Imports, YouTube Playlists

**Problem:** You have to scroll past a directory to reach your own playlists. Spotify, and your own `PLAN-UX.md` §3.2, put filter chips at the top, Liked Songs pinned, then your items straight away.
**Fix:** Liked Songs pinned, then your playlists, albums and artists, with a filter control at the top. Move the Browse links into a toolbar menu or a single "Browse" row. Move ZayFetch to Settings (see UX-07).
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-05 · The Library filter is duplicated and hidden — Medium · Both
**Evidence:**
- "Playlists / Albums / Artists" links (`App.swift:1084-1088`).
- A separate Show picker with All, Playlists, Albums and Artists, buried in the section header below everything (`App.swift:1119-1125`).
- The header button's label only shows the sort, so you can't see that a filter is on (`App.swift:1127`).

**Fix:** Put one segmented picker or row of chips at the top, plus a separate Sort menu. Remove the three links.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-06 · Near-duplicate Library entries — High · Claude
**Evidence:** `App.swift:1086-1103`. These pairs and groups overlap:
- "Albums" (saved) and "All Albums"
- "Artists" (followed) and "All Artists"
- "Recently Played" (albums), "Recent Songs" and "Recent Collections"
- "Imports" and "YouTube Playlists"

**Problem:** It's hard to guess which one you want. Spotify has one Library list and you search for everything else.
**Fix:** Merge or remove. Browse-everything belongs in Search (or one "Browse" screen). Recents belong on Home.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-07 · ZayFetch admin tools and a failure badge sit in Library — Medium · Claude
**Evidence:** `App.swift:1099-1104` (Jobs, Imports, YouTube Playlists). `App.swift:856` puts a red badge on the **Library tab** for failed server jobs.
**Problem:** Admin screens are mixed into your music. A red badge on Library looks like a problem with your music, not with a server job.
**Fix:** Move the three screens into Settings → "Downloads & imports" (or a toolbar button). Put the badge there.
**Reviewer note:** Your call. You might want quick access to Jobs.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-08 · Library items have no actions — High · Both
**Evidence:** `App.swift:1154-1171`. `libraryItemLink` is a plain NavigationLink with no context menu, "…" or swipe.
**Problem:** You can't rename, delete or download a playlist, or unsave an album or unfollow an artist, from Your Library itself. The duplicate category pages can do it, but only by long press.
**Fix:** Give every Library row the same "…" menu as the category pages, plus swipe actions.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-09 · No visible "New playlist" button — High · Both
**Evidence:** The only entry point is Library → Playlists → "…" → "Collection actions" sheet → New playlist (`App.swift:1238-1240`). The other is in the Add-to-playlist picker.
**Fix:** Add a "+" toolbar button on Your Library, as in Spotify.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-10 · Library loading and failure show nothing — High · Sol
**Evidence:** `App.swift:1111-1113, 1145-1151`. A failed load sets an empty list with `libraryLoaded = false`, so neither the empty text nor an error appears. There's no spinner on first load.
**Problem:** Slow server, down server and "you have no playlists" all look the same: blank.
**Fix:** Show a ProgressView on first load. On failure, show ContentUnavailableView with a Retry button. Keep cached rows.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-11 · Library list stale after creating or deleting playlists — Medium · Sol
**Evidence:** `App.swift:1138-1151`. The reload task is keyed only on filter, sort and search text. Playlist and save changes refresh other screens, not this list.
**Reviewer note:** **Possible false positive.** `.task` re-runs when the Library root reappears after you go back, which is where every change currently happens. It would become real once UX-08 adds actions directly on the Library list.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-12 · "Library" means two different things — Medium · Claude
**Evidence:** "Save to Your Library" stars an album or artist (`App.swift:1667`). "Add to library" downloads a YouTube song or album to the server (`Design.swift:154-158`, `App.swift:1643, 1677`, `App.swift:1328`).
**Problem:** The same word is used for "bookmark" and for "download onto my server".
**Fix:** Keep "Save to Your Library" for starring. Rename the other to something like "Add to server" or "Get song".
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-13 · Playlist picker: no search, no loading or empty state — Medium · Sol
**Evidence:** `Playlists.swift:72-107`. It's a flat list with no `.searchable`. It shows blank while loading, and with zero playlists it looks the same. It displays the shared `music.error`, so unrelated errors leak in.
**Fix:** Add `.searchable`, recently used playlists first, a spinner, an empty message, and errors kept inside the sheet.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

## 3. Song rows and actions

### UX-14 · Song actions need a long press — Critical · Both
**Evidence:** `App.swift:1547-1616`. Rows have no trailing "…". The menu is a `contextMenu` only (`App.swift:1597`). The leading swipe is "Play next", and queue rows also have a trailing "Remove".
**Problem:** Add to playlist, Like, Download, Go to album or artist and so on are all hidden. Spotify shows a "…" on every track, and so does your own `PLAN-UX.md` §4.4.
**Fix:**
- A trailing stock `Menu` ("…", 44pt) on every song row, with the same items as the long-press menu.
- Keep the long press as a shortcut.
- Add a trailing swipe for "Add to queue" or "Like".

**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-15 · Song menu is a flat ~15-item list — High · Claude
**Evidence:** `App.swift:1618-1661`. The order is: Add to playlist, Move up, Move down, Remove from playlist, Play next, Play last in priority queue, Go to album, Go to artist, Add to queue, Move up, Move down, Remove from queue, Like, Download, Edit tags…, (download items), **Delete from server…**
**Problem:** There's no grouping. The queue items aren't even next to each other. A server-wide destructive delete and an admin tag editor sit beside everyday actions.
**Fix:** Group with `Section`s:
- Queue
- Playlist
- Like / Download
- Go to
- An "Edit" submenu at the bottom holding Edit tags and Delete from server

**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-16 · Three "add to queue" verbs — High · Both
**Evidence:** `App.swift:1628-1636` has "Play next", "Play last in priority queue" and "Add to queue". The confirmations (`App.swift:737`) say "Playing next", "Added to Next in queue" and "Added to queue".
**Problem:** "Priority queue" is engine jargon, and it's unclear where each one puts the song. Spotify has "Add to queue" (plus Play next in some versions).
**Fix:** Keep two: **Play next** and **Add to queue**. Drop "Play last in priority queue", or make it what "Add to queue" means.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-17 · The playing song is shown by green text only — Medium · Sol
**Evidence:** `App.swift:1564-1567`. There's no playing indicator and no VoiceOver value, and paused looks the same as playing.
**Fix:** Add a small speaker or equaliser symbol and `accessibilityValue("Now playing")`.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-18 · Album tracklists repeat the cover on every row — Medium · Claude
**Evidence:** `App.swift:1562`. Every row gets 48pt artwork. There are no track numbers and no durations anywhere in rows.
**Fix:** On album pages, show the track number instead of art (as Apple Music does) and optionally the duration.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

## 4. Navigation

### UX-19 · Fake in-place navigation — High · Both
**Evidence:** `App.swift:266-276, 443-470, 786-803`. Opening an album or artist from Home, Search or a list replaces the current page's data. A hand-made Back button pops a dictionary "trail", and `navigationBarBackButtonHidden` hides the system Back.
**Problem:**
- No edge-swipe back.
- Re-tapping the tab doesn't return to the top level.
- No long-press-Back history.
- Library uses real pushes and everything else uses fake ones, so behaviour differs by tab.

**Fix:** A real `NavigationStack(path:)` per tab with `navigationDestination`, where each screen owns its own data. This is the biggest refactor on the list, and many other items get easier after it.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-20 · "Go to album/artist" from the player jumps to the Home tab — Medium · Both
**Evidence:** `App.swift:936-940`. From Library or Settings it switches `selectedTab = "Home"`.
**Fix:** Push onto the current tab's stack (easy after UX-19).
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-21 · Connection-warning row jumps you to the Settings tab — Low · Claude
**Evidence:** `App.swift:1452`.
**Fix:** Push the connection settings in place, or show a sheet.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

## 5. Album, playlist and artist pages

### UX-22 · Plain Play shuffles playlists and Liked Songs — High · Both
**Evidence:** `App.swift:413-425`, `crates/zay-core/src/playback.rs:95-97`. Play always calls `start_shuffle` for playlists and Liked Songs. There's also a separate Shuffle button next to it (`App.swift:1341-1355`).
**Problem:** Two buttons do the same thing, and you can't play a playlist in order.
**Reviewer note:** **This was a recorded decision:** `docs/native/DECISIONS.md:25` says "Collection Play shuffles playlists and Liked Songs." Both auditors still flagged it. Confirm or reverse it.
**Fix (if reversed):** Play goes in order, or follows the visible shuffle state. Shuffle shuffles.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-23 · Artist page is only an album list — High · Both
**Evidence:** `App.swift:454` (artist means `kind = "albums"`) and `App.swift:1340` (Play and Shuffle only show for song lists). The core's `open_collection("artists")` returns albums only.
**Problem:** There's no Popular songs and no Play or Shuffle. You have to pick an album first.
**Fix:**
- Popular/top songs section (top 5–10) above the albums.
- Play and Shuffle for the artist.
- Group albums vs singles.

This needs core support.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-24 · Collection "…" opens a half-sheet called "Collection actions" — Medium · Claude
**Evidence:** `App.swift:1235-1268`. It contains:
- "All playlists", which is navigation, not an action.
- "Fresh songs · sparse" and "Fresh songs · dense", which are jargon.
- Rename and Delete, Download all, Remove all downloads.

**Fix:** Use a stock `Menu` dropdown from the "…" with plain labels (for example "Shuffle with new songs"). Drop "All playlists".
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-25 · No search or sort inside playlists, Liked Songs and Downloads — High · Sol
**Evidence:** `App.swift:1478-1521`. `.searchable` exists only on the Library root.
**Fix:** `.searchable` on song pages, plus a Sort menu with Custom order, Title, Artist and Recently added.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-26 · Albums and playlists can't be queued as a whole — Medium · Sol
**Evidence:** `App.swift:1235-1267, 1291-1358`. There's only immediate Play.
**Fix:** Add "Play next" and "Add to queue" to the collection menu and the Library row menu.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-27 · Saved albums can't be added to a playlist as a whole — Medium · Sol
**Evidence:** `App.swift:1333` offers "Add album to playlist" only for YouTube (`newAlbums`) albums. Saved albums lose it (`App.swift:1662-1675`).
**Fix:** Add "Add to playlist" for every album, passing its songs.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-28 · Playlist reorder is one step per long-press — High · Both
**Evidence:** `App.swift:1623-1626`. "Move up in playlist" and "Move down in playlist" move one position each time and make one server call each time.
**Fix:** An Edit button with `List.onMove` drag handles, saving the final order once.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-29 · Removing a playlist track has no undo — Medium · Both
**Evidence:** `App.swift:1626`, `Playlists.swift:23-27`. It applies immediately. Removing a download (`App.swift:1657`) also has no undo.
**Fix:** An "Undo" in the confirmation toast (see UX-53) that restores the original position.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-30 · Empty playlist or Liked page has no next step — Medium · Sol
**Evidence:** `App.swift:1271, 1485, 1505`. Hero pages skip the empty-state overlay, so you get a big cover, "0 songs" and a disabled Play.
**Fix:** An empty section under the hero with a "Find songs" button.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-31 · Every collection opens to a blank page with a spinner — Low · Claude
**Evidence:** `App.swift:455-457`. Rows are cleared before every open, even though the core caches collections.
**Fix:** Show cached rows straight away and refresh in the background.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

## 6. Now Playing

### UX-32 · Header says "Now Playing", not "Playing from …" — Medium · Both
**Evidence:** `Design.swift:262`. Title and artist (`Design.swift:270-277`) can't be tapped.
**Fix:**
- Header: "PLAYING FROM PLAYLIST / <name>", tappable to open it.
- Tapping the artist opens the artist.
- Tapping the title opens the album.

**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-33 · Long titles and artists are cut off; no album line — Medium · Both
**Evidence:** `Design.swift:272-273`. One line each, with no marquee or expansion.
**Fix:** Scroll long text (respecting Reduce Motion) or allow two lines. Optionally add an album line.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-34 · Small artwork; background colour from a title hash — Low · Claude
**Evidence:** `Design.swift:267` caps the art at 40% of height and 360pt. `Design.swift:252` takes the gradient tint from a hash of the title, not from the cover.
**Fix:** Full-width art. Take the background tint from the artwork's dominant colour.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-35 · Player hit targets below 44pt — Medium · Both
**Evidence:** `Design.swift:308-334`. Shuffle, Previous, Next and Repeat are bare glyphs (shuffle and repeat around 24pt). Hero icons (`App.swift:1303-1344`) and the shortcut Play (40pt, `App.swift:1387`) are the same.
**Fix:** A 44×44 frame and `contentShape` on each.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-36 · Player layout can't flex for large text or errors — High · Sol
**Evidence:** `Design.swift:253-353`. A fixed VStack in a GeometryReader, with no scroll fallback. Error and radio lines add height.
**Reviewer note:** This is inferred from the code. It needs a check on a small phone with large text.
**Fix:** Shrink the artwork first, then fall back to a ScrollView or `ViewThatFits`.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-37 · Volume slider in Now Playing — High · Both
**Evidence:** `Design.swift:336-341` calls `setVolume` (`Management.swift:6-13`), which sets `AVPlayer.volume`. That's an in-app gain on top of system volume, and the hardware buttons don't move it. It's duplicated in Settings.
**Problem:** Music can be stuck quiet at full system volume. Spotify and Apple Music on iPhone don't have this.
**Fix:**
- Remove the slider (both places) and reset any saved gain to 1.0.
- Bottom row: AirPlay on the left, Queue on the right.

**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-38 · Player song menu missing items — Low · Claude
**Evidence:** `Design.swift:363-386`. There's no Add to queue, Share or Remove download. Download shows even when the song is already downloaded.
**Fix:** Use the same grouped menu as rows (UX-15), aware of download state.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-39 · No visible feedback for actions from the player — High · Sol
**Evidence:**
- Like, Add and Download from the player (`Design.swift:147-169, 376-378`) write to `music.notice` and `music.error`.
- Those are only drawn inside the list behind the sheet (`App.swift:1464-1474`).
- "Add to library" for previews has no pending state and can be tapped repeatedly.

**Fix:** A toast over the player (UX-53), and disable the button while it's working.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-40 · No buffering or connecting state — High · Sol
**Evidence:** `App.swift:672-676` sets `playing = true` immediately after `player.play()`. `timeControlStatus` is never observed. Slow YouTube previews look like they're playing but silent.
**Fix:** Publish waiting or buffering state, and show a spinner in the play button (player and mini-player).
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

## 7. Queue

### UX-41 · Queue lanes called "Next in queue" / "Main queue" — Medium · Both
**Evidence:** `Queue.swift:26-27`, `App.swift:1406`.
**Fix:** Use "Next in queue" and "Next from: <playlist or album>", as in Spotify.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-42 · No drag reorder, no move between sections — High · Both
**Evidence:** `Queue.swift:98-110`. The "…" menu only has Move up and Move down, and they're disabled at section edges.
**Fix:** `EditButton` with `List.onMove` drag handles (Spotify's queue has handles on every row).
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-43 · Queue can't be cleared — Medium · Both
**Evidence:** `Queue.swift`. Only per-row Remove exists.
**Fix:** A "Clear queue" button on the "Next in queue" section, as in Spotify.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-44 · Two different queue screens — Medium · Both
**Evidence:** Library → Queue (`App.swift:1082`) is a track list with long-press menus. Now Playing → Queue (`Design.swift:357`, `Queue.swift`) has visible "…" menus and different actions.
**Fix:** One queue view, opened from Now Playing only. Remove the Library link.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-45 · Queue errors hidden; autoplay songs not marked — High · Sol
**Evidence:**
- Failed queue commands set `music.error` (`App.swift:176-186`), which the queue sheet never shows. It only shows `radioError`.
- Autoplay/radio songs are mixed into "Main queue" with no label (`Queue.swift:26-27`). `PLAN-UX.md` §1.4 asked for a separate Autoplay section.

**Fix:**
- Show errors inside the sheet.
- Add an "Autoplay" section with the footer "Similar songs based on what you're playing".

**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

## 8. Mini-player

### UX-46 · Mini-player has Like instead of Previous — High · Both
**Evidence:** `Design.swift:212-224`. It has Like/Add, Play/Pause and Next.
**Reviewer note:** Spotify's own mini-player is actually device, "+" and play (no previous). But your `PLAN-UX.md` §1.2 already asked for **Previous, Play, Next**, so that's what this item proposes.
**Fix:** Previous, Play/Pause, Next. Like moves to Now Playing only.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-47 · Mini-player shown when nothing is playing — Medium · Both
**Evidence:** `Design.swift:112-134`. It's always installed and shows "Nothing playing" with Play and Next buttons that do nothing.
**Fix:** Hide it until a song is loaded.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

## 9. Search

### UX-48 · Hand-made search field — Medium · Claude
**Evidence:** `App.swift:947-963`. It's a TextField in a rounded rectangle, not `.searchable`, which breaks your stock-components rule. There are no recent searches and no browse-by-genre when the field is empty.
**Fix:** `.searchable` in the navigation bar, with recent searches and genre tiles when empty.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-49 · Two overlapping search filters — High · Claude
**Evidence:**
- A hidden source menu behind a filter icon at the top left, with "Library and YouTube", "Library only" and "New music only" (`App.swift:996-1008`).
- A segmented picker with All, Songs, Albums and **Library** (`App.swift:964-969`).

**Problem:** "Library" appears in both controls with different meanings. The more important control is the hidden one.
**Fix:** One row of chips: All, Songs, Albums, Artists, In my library, From YouTube.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-50 · YouTube "PREVIEW" songs can only be added by long press — Medium · Claude
**Evidence:** `App.swift:1569, 1642-1643`. Tapping plays the preview, and "Add to library" is in the long-press menu only.
**Fix:** A visible "+" button on preview rows, plus the "…" (UX-14).
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-51 · Bulk-select uses hand-drawn checkboxes — Medium · Sol
**Evidence:** `App.swift:1552-1560`. Circle images are swapped inside the same Button that normally plays the song.
**Fix:** Stock `List(selection:)` with `EditButton`.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

## 10. Home

### UX-52 · Home is vertical song lists, not shelves — Medium · Claude
**Evidence:** `App.swift:1366-1399`, `crates/zay-core/src/catalog.rs:164-190`. Under 8 shortcut tiles, there are three stacked vertical song lists: Recently played, Your top songs and Rediscover.
**Problem:** Spotify's Home is horizontal shelves of album and playlist cards, with a greeting and a profile/settings button.
**Fix:**
- Greeting with a gear button (UX-02).
- Shortcuts grid.
- Horizontal shelves: Recently played (collections), Your top songs, Rediscover, Recently added albums.

**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

## 11. Feedback and empty states

### UX-53 · Feedback is a row at the top of the list — High · Both
**Evidence:** `App.swift:1464-1475`. "Added to queue", "Playing next", "Added to Liked Songs" and errors are inserted as the list's first row. There are no haptics.
**Problem:** If you're scrolled down, you never see it. The row also stays until the next load.
**Fix:** A transient toast pinned above the mini-player (shown over sheets too). Include Undo where it makes sense, plus a light haptic.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-54 · "Success" can show after a failure; notices linger — Medium · Sol
**Evidence:** `App.swift:734-737` shows the success notice whatever the queue command returned. Notices are saved in the tab snapshot (`App.swift:250-259`), so a stale "Playing next" comes back when you switch tabs.
**Fix:** Only confirm on success, and expire toasts.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-55 · Empty screens all say "Nothing here yet" — Medium · Sol
**Evidence:** `App.swift:1517`.
**Fix:** Specific empty states with an action, such as "No downloads yet: download a playlist" or "No playlists: New playlist".
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

## 12. Downloads

### UX-56 · Download all never shows progress or done — Medium · Both
**Evidence:** `App.swift:1302-1308`. The button is always `arrow.down.circle`. Tapping it again says "Downloading N songs" again, and there's no remove.
**Fix:** Spotify-style toggle: grey arrow, then progress ring, then green filled arrow. Tapping when downloaded offers "Remove download".
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-57 · Downloads page mixes ready, pending and failed songs — Medium · Sol
**Evidence:** `App.swift:1548-1588`. Tapping a failed row tries to play it.
**Fix:** Ready songs first. "Downloading" and "Failed" go in their own sections, with Retry on failed rows.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-58 · Download and remove failures are silent — High · Sol
**Evidence:** `Downloads.swift:82-91`. Enqueue errors are swallowed. Cancel, delete and delete-all use `try?` (`Downloads.swift:95-104`). "Remove all downloads" (`App.swift:913`) reports nothing either way.
**Fix:** Return results, and show success or failure in a toast.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-59 · No Wi-Fi-only download option — Medium · Sol
**Evidence:** `Downloads.swift:51-56` uses the default background session, which allows cellular.
**Reviewer note:** This is a preference, not a bug. Decide whether you care.
**Fix:** A "Download using cellular" toggle in Settings.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-60 · Storage shows used bytes only — Low · Sol
**Evidence:** `App.swift:1461`, `Management.swift:287`. There's no free space or capacity bar.
**Fix:** "X used · Y free on iPhone".
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

## 13. Settings

### UX-61 · Settings front page is server, cookie and OAuth admin — Medium · Both
**Evidence:** `Management.swift:162-285`. In order: Server address, Playback, YouTube Music (managed browser, session, remote browser URL, verify, disconnect cookies), Google API OAuth, "Advanced — manual cookies", and finally Storage.
**Fix:** Settings front page: Playback preferences, Downloads & storage, a "Server & YouTube connection ›" row with a one-line status, and About. Everything else goes on that sub-page.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-62 · Changing server requires an app restart — High · Both
**Evidence:** `Management.swift:175, 344`. The text says "Restart ZayMusic after changing servers". The core is created once (`Downloads.swift:9-18`).
**Fix:** A "Connect" action that rebuilds the core in place, with a clear failure state.
**Reviewer note:** You probably rarely change servers. Could be Low for you.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-63 · Settings messages appear at the top, off-screen; no spinner — Low · Both
**Evidence:** `Management.swift:159-161` puts the message at the top of the Form. Actions only disable the section (`Management.swift:228, 259, 285`) with no progress indicator.
**Fix:** A spinner next to the tapped button, and the result shown beside it or as a toast.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-64 · Settings keeps showing "Connected" after the server drops — Medium · Sol
**Evidence:** `Management.swift:192, 330-336`. After one successful fetch, later failures keep the old status and no warning appears.
**Fix:** A "Connection lost · showing last known status" banner with Retry.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

## 14. Jobs, Imports and Tag editor

### UX-65 · Jobs/Imports buttons can be tapped repeatedly; raw status strings — Medium · Both
**Evidence:** `Management.swift:405-458`. There's no pending or disabled state. Status and stage are raw server strings with only the first letter capitalised (`Management.swift:396`). "Dismiss" is styled red like a delete (`Management.swift:409`).
**Fix:** Disable buttons and show a spinner per row. Use friendly status text. Make Dismiss a normal button or a swipe.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-66 · Import "Track details" is a static snapshot — Medium · Sol
**Evidence:** `Management.swift:432-445`. It doesn't refresh live and has no retry for failed tracks.
**Fix:** Live refresh, plus Retry or "Open job" on failed tracks.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-67 · Tag editor discards edits on swipe — Medium · Sol
**Evidence:** `Tags.swift:64, 85-86`. There's no unsaved-changes check.
**Fix:** `interactiveDismissDisabled` while edited, and a "Discard changes?" confirmation.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-68 · Bad Year/Track input silently clears the tag — Medium · Sol
**Evidence:** `Models.swift:150-153`. Non-numeric text becomes `NSNull`, which clears the tag on the server. Pasting gets around the number pad.
**Fix:** Validate inline and disable Save until the value is valid. Only a blank field should mean "clear".
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

## 15. Accessibility, visuals and engineering

### UX-69 · VoiceOver can't reach row actions — Medium · Claude
**Evidence:** `App.swift:1597`. Actions exist only in `contextMenu`, and there are no `accessibilityActions`.
**Fix:** Mostly solved by the visible "…" (UX-14). Also add `.accessibilityActions` for Play next, Add to queue and Like.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-70 · Forced dark mode and a global white tint — Low · Both
**Evidence:** `App.swift:748` sets `.preferredColorScheme(.dark).tint(.white)`.
**Reviewer note:** Spotify is dark-only too. This is likely **false positive or partial**: dark-only is fine, but the global white tint makes links and buttons look like plain text.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-71 · Lists keyed by position — Low · Claude
**Evidence:** `App.swift:1108, 1488`, `Queue.swift:75`, `Playlists.swift:78` use `id: \.offset`. Inserting or removing rows animates the wrong rows and can attach menus to the wrong row for a moment.
**Fix:** Key rows by song or collection ID (plus queue position where IDs repeat).
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

### UX-72 · Constant polling — Low · Claude
**Evidence:**
- The open queue reloads every 2s using synchronous core calls on the main thread (`Queue.swift:60-66`).
- Jobs and Imports reload every 3s (`App.swift:1204`).
- Settings reloads every 5s (`Management.swift:310`).
- Attention is checked every 60s app-wide (`App.swift:869`).

**Fix:** Event-driven updates from the core where possible, and background-thread reads.
**Verdict:** [ ] Good · [ ] Partial: ______ · [ ] False positive

---

*Not counted as defects:* no lyrics (excluded by `PLAN.md`), and AirPlay, which already uses the system route picker. The raw audits are kept outside the repo at `/tmp/zaymusic-ux-audit/claude.md` and `/tmp/zaymusic-ux-audit/sol.md`.
