//! Resolve synced releases locally, using live requests only for missing data.
use super::{add_release_tracks, is_artist_song, merge_release_details, sort_songs, text};
use crate::{
    catalog::{list, parallel_lookup},
    err, NativeCore, Result,
};
use rusqlite::{OptionalExtension, Transaction};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};

/// Index just the compact lookup keys from a synced snapshot. Song bodies stay
/// in the existing search index, so sync writes no per-artist or per-album pages.
pub(crate) fn index_artist_library(tx: &Transaction<'_>, snapshot: &Value) -> rusqlite::Result<()> {
    tx.execute_batch(
        "CREATE TABLE IF NOT EXISTS library_artist_ref(
            kind TEXT NOT NULL, key TEXT NOT NULL, song_id TEXT NOT NULL,
            PRIMARY KEY(kind,key,song_id)
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS library_artist_unindexed(
            id TEXT PRIMARY KEY, body TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS library_search_kind_id ON library_search(kind,id);
        DELETE FROM library_artist_ref;
        DELETE FROM library_artist_unindexed;",
    )?;
    let streams: HashSet<&str> = snapshot["listenLater"]["streamOnlyIds"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .collect();
    let mut insert_ref = tx.prepare("INSERT OR IGNORE INTO library_artist_ref VALUES(?1,?2,?3)")?;
    let mut insert_unindexed =
        tx.prepare("INSERT OR REPLACE INTO library_artist_unindexed VALUES(?1,?2)")?;
    for song in snapshot["songs"].as_array().into_iter().flatten() {
        let Some(song_id) = song["id"].as_str().filter(|id| !id.is_empty()) else {
            continue;
        };
        if streams.contains(song_id) {
            insert_unindexed.execute(rusqlite::params![song_id, song.to_string()])?;
        }
        if let Some(album) = song["albumId"].as_str().filter(|id| !id.is_empty()) {
            insert_ref.execute(rusqlite::params!["album", album, song_id])?;
        }
        if let Some(artist_id) = song["artistId"].as_str().filter(|id| !id.is_empty()) {
            insert_ref.execute(rusqlite::params!["id", artist_id, song_id])?;
        }
        for artist in list(&song["artists"]) {
            if let Some(artist_id) = artist["id"].as_str().filter(|id| !id.is_empty()) {
                insert_ref.execute(rusqlite::params!["id", artist_id, song_id])?;
            }
        }
        if song["artistId"].as_str().is_none() {
            if let Some(name) = song["artist"].as_str().filter(|name| !name.is_empty()) {
                insert_ref.execute(rusqlite::params![
                    "name",
                    name.to_ascii_lowercase(),
                    song_id
                ])?;
            }
        }
    }
    Ok(())
}

#[derive(Default)]
struct LocalArtistData {
    albums: HashMap<String, Vec<Value>>,
    credited: Vec<Value>,
    contexts: HashMap<String, Value>,
    removed: HashSet<String>,
}

fn needs_numbers(song: &Value) -> bool {
    song["track"].as_u64().unwrap_or(0) == 0
}

/// Use the last verified sequence on a refresh. The row IDs and the fields
/// used for matching must still agree, and explicit library tags always win.
fn reuse_order(album: &mut [Value], previous: &[&Value]) {
    if album.len() != previous.len() {
        return;
    }
    let positions: HashMap<_, _> = previous
        .iter()
        .enumerate()
        .map(|(i, row)| (text(row, "id"), i))
        .collect();
    for song in album.iter() {
        let Some(index) = positions.get(text(song, "id")) else {
            return;
        };
        let old = previous[*index];
        if ["title", "artist", "album", "duration", "discNumber"]
            .iter()
            .any(|key| song[*key] != old[*key])
            || (!needs_numbers(song) && song["track"] != old["track"])
        {
            return;
        }
    }
    album.sort_by_cached_key(|s| positions[text(s, "id")]);
    for (song, old) in album.iter_mut().zip(previous) {
        if needs_numbers(song) && !needs_numbers(old) {
            song["track"] = old["track"].clone();
        }
    }
}

impl NativeCore {
    /// Show the synced artist's tracks even on a first visit without a connection.
    /// Release and popularity metadata arrive separately from getArtist/getTopSongs.
    pub(crate) fn local_artist_preview(&self, id: &str) -> Result<Option<Value>> {
        let artist: Value = {
            let db = self.db.lock().map_err(|_| err("Catalog unavailable"))?;
            let failure = |_| err("Cannot read artist index");
            if !db
                .table_exists(None, "library_artist_ref")
                .map_err(failure)?
            {
                return Ok(None);
            }
            let Some(body) = db
                .query_row(
                    "SELECT body FROM library_search WHERE kind=2 AND id=?1
                     UNION ALL
                     SELECT body FROM library_artist_ref r JOIN library_artist_unindexed u ON r.song_id=u.id
                       WHERE r.kind='id' AND r.key=?1 LIMIT 1",
                    [id],
                    |r| r.get::<_, String>(0),
                )
                .optional()
                .map_err(failure)?
            else {
                return Ok(None);
            };
            let row: Value = serde_json::from_str(&body).unwrap_or_default();
            // Stream-only artists do not get search entries. Their credits
            // still allow opening a page directly from a song.
            if row["id"] == id {
                row
            } else if row["artistId"] == id {
                json!({"id":id, "name":row["artist"]})
            } else {
                list(&row["artists"])
                    .into_iter()
                    .find(|a| a["id"] == id)
                    .unwrap_or_default()
            }
        };
        let Some(title) = artist["name"].as_str().filter(|name| !name.is_empty()) else {
            return Ok(None);
        };
        let local = self.local_artist_data(id, title, &[])?;
        let songs: Vec<_> = local
            .credited
            .into_iter()
            .filter(|song| {
                !local.removed.contains(text(song, "id")) && is_artist_song(song, id, title, false)
            })
            .collect();
        if songs.is_empty() {
            return Ok(None);
        }
        let mut result =
            self.finish_artist_catalog(id, title, &artist, vec![], Ok(Value::Null), songs)?;
        let mut page = result["page"].take();
        page["preview"] = json!(true);
        page["previewSongs"] = result["songs"].take();
        page["context"]["albumCount"] = artist["albumCount"].clone();
        Ok(Some(page))
    }

    pub(super) fn artist_tracks(
        &self,
        releases: &mut [Value],
        id: &str,
        title: &str,
        unnumbered: &mut Vec<String>,
    ) -> Result<Vec<Value>> {
        let LocalArtistData {
            mut albums,
            credited,
            contexts,
            removed,
        } = self.local_artist_data(id, title, releases)?;
        if albums.values().flatten().any(needs_numbers) {
            let saved = self.setting(format!("artistSongs:{id}"), None)?;
            if let Ok(previous) = serde_json::from_str::<Vec<Value>>(&saved) {
                let mut by_album = HashMap::<_, Vec<_>>::new();
                for song in &previous {
                    by_album
                        .entry(text(song, "albumId"))
                        .or_default()
                        .push(song);
                }
                for (key, tracks) in &mut albums {
                    if let Some(old) = by_album.get(key.as_str()) {
                        reuse_order(tracks, old);
                    }
                }
            }
        }
        let missing: Vec<_> = releases
            .iter()
            .filter(|release| !albums.contains_key(text(release, "id")))
            .map(|release| text(release, "id").to_owned())
            .collect();
        // On old/partial snapshots, compilations can be absent from both the
        // index and getArtist. Ask the library for those credits in parallel.
        let (live, appearances) = std::thread::scope(|scope| {
            let appearances = (!missing.is_empty() || releases.is_empty())
                .then(|| scope.spawn(|| self.library_search(title, true)));
            let live = parallel_lookup(&missing, |key| {
                self.catalog_get("rest", "getAlbum", json!({"id":key}))
            });
            (live, appearances.and_then(|task| task.join().ok()?.ok()))
        });
        let mut live = live.into_iter();
        let mut songs = vec![];
        for release in releases {
            let key = text(release, "id");
            let mut tracks = if let Some(tracks) = albums.remove(key) {
                if tracks.iter().any(needs_numbers) {
                    unnumbered.push(key.to_owned());
                }
                let details = contexts.get(key).unwrap_or(&Value::Null);
                merge_release_details(release, details);
                tracks
            } else {
                let response = live.next().ok_or_else(|| err("Album unavailable"))??;
                let details = &response["album"];
                if !details.is_object() {
                    return Err(err("Album unavailable"));
                }
                merge_release_details(release, details);
                let tracks = list(&details["song"]);
                if release["songCount"].is_null() {
                    release["songCount"] = json!(tracks.len());
                }
                tracks
            };
            tracks.retain(|track| !removed.contains(text(track, "id")));
            add_release_tracks(&mut songs, release, tracks, id, title);
        }
        let mut seen: HashSet<_> = songs.iter().map(|track| track["id"].clone()).collect();
        let other = appearances
            .map(|value| list(&value["song"]))
            .unwrap_or_default();
        for track in credited.into_iter().chain(other) {
            if !removed.contains(text(&track, "id"))
                && is_artist_song(&track, id, title, false)
                && seen.insert(track["id"].clone())
            {
                songs.push(track);
            }
        }
        Ok(songs)
    }

    /// A sync can omit track numbers recovered when opening a library album.
    /// Resolve these with one compact request per batch, before the stable
    /// album/disc/track sort. Never add or remove songs based on a hint.
    pub(super) fn restore_album_order(&self, songs: &mut [Value], missing: &[String]) {
        for batch in missing.chunks(32) {
            let Ok(raw) = self.api(
                "fetch".into(),
                "library/album-orders".into(),
                "POST".into(),
                json!({"albumIds":batch}).to_string(),
            ) else {
                continue;
            };
            let Ok(hints) = serde_json::from_str::<Value>(&raw) else {
                continue;
            };
            let mut positions = HashMap::new();
            for key in batch {
                let hint = &hints["albums"][key];
                for (index, song_id) in hint["ids"].as_array().into_iter().flatten().enumerate() {
                    if let Some(id) = song_id.as_str() {
                        positions.insert((key.as_str(), id), index);
                    }
                }
            }
            for song in songs.iter_mut() {
                let album = text(song, "albumId");
                if positions.contains_key(&(album, text(song, "id"))) {
                    let tracks = &hints["albums"][album]["tracks"];
                    crate::apply_track_order(std::slice::from_mut(song), tracks);
                }
            }
            // Seeds the stable fallback for equal/missing numbers. Entries
            // from other albums retain their own order across batches.
            songs.sort_by_cached_key(|s| {
                positions.get(&(text(s, "albumId"), text(s, "id"))).copied()
            });
        }
    }

    fn local_artist_data(
        &self,
        id: &str,
        title: &str,
        releases: &[Value],
    ) -> Result<LocalArtistData> {
        let removed = self.removed_ids()?;
        let name_key = title.to_ascii_lowercase();
        let db = self.db.lock().map_err(|_| err("Catalog unavailable"))?;
        let failure = |_| err("Cannot read artist index");
        if !db
            .table_exists(None, "library_artist_ref")
            .map_err(failure)?
        {
            return Ok(LocalArtistData {
                removed,
                ..Default::default()
            });
        }
        let credited = {
            let mut stmt = db
                .prepare(
                    "SELECT COALESCE(s.body,e.body) AS body
                     FROM (SELECT DISTINCT song_id FROM library_artist_ref
                           WHERE (kind='id' AND key=?1) OR (kind='name' AND key=?2)) r
                     LEFT JOIN library_search s ON s.kind=0 AND s.id=r.song_id
                     LEFT JOIN library_artist_unindexed e ON e.id=r.song_id
                     WHERE s.body IS NOT NULL OR e.body IS NOT NULL",
                )
                .map_err(failure)?;
            let rows = stmt
                .query_map(rusqlite::params![id, &name_key], |row| {
                    row.get::<_, String>(0)
                })
                .map_err(failure)?;
            rows.filter_map(|row| row.ok())
                .filter_map(|text| serde_json::from_str::<Value>(&text).ok())
                .collect::<Vec<_>>()
        };
        let mut albums = HashMap::new();
        let mut contexts = HashMap::new();
        let mut album_stmt = db
            .prepare(
                "SELECT COALESCE(s.body,e.body) AS body
                 FROM library_artist_ref r
                 LEFT JOIN library_search s ON s.kind=0 AND s.id=r.song_id
                 LEFT JOIN library_artist_unindexed e ON e.id=r.song_id
                 WHERE r.kind='album' AND r.key=?1
                   AND (s.body IS NOT NULL OR e.body IS NOT NULL)",
            )
            .map_err(failure)?;
        let mut context_stmt = db
            .prepare("SELECT value FROM kv WHERE key=?1")
            .map_err(failure)?;
        for release in releases {
            let Some(release_id) = release["id"].as_str().filter(|id| !id.is_empty()) else {
                continue;
            };
            if albums.contains_key(release_id) {
                continue;
            }
            let rows = album_stmt
                .query_map([release_id], |row| row.get::<_, String>(0))
                .map_err(failure)?;
            let tracks: Vec<Value> = rows
                .filter_map(|row| serde_json::from_str(&row.ok()?).ok())
                .collect();
            if tracks.is_empty() || release["songCount"].as_u64() != Some(tracks.len() as u64) {
                continue;
            }
            albums.insert(release_id.to_owned(), tracks);
            let key = format!("collection:{}", json!(["albums", release_id]));
            if let Ok(text) = context_stmt.query_row([&key], |row| row.get::<_, String>(0)) {
                if let Ok(page) = serde_json::from_str::<Value>(&text) {
                    if page["context"].is_object() {
                        contexts.insert(release_id.to_owned(), page["context"].clone());
                    }
                }
            }
        }
        Ok(LocalArtistData {
            albums,
            credited,
            contexts,
            removed,
        })
    }
}

#[uniffi::export]
impl NativeCore {
    /// Refine only the queue for the displayed artist, without re-fetching
    /// the artist or replacing edits and refreshes made during the lookup.
    pub fn complete_artist_order(&self, id: String) -> Result<String> {
        let key = format!("artistSongs:{id}");
        let page_key = format!("collection:{}", json!(["artistPage", id]));
        let raw_page = self.setting(page_key.clone(), None)?;
        let mut page: Value =
            serde_json::from_str(&raw_page).map_err(|_| err("Invalid artist page"))?;
        let raw = self.setting(key.clone(), None)?;
        let Some(pending) = page.as_object_mut().and_then(|p| p.remove("pendingOrder")) else {
            return Ok(raw);
        };
        let ids = serde_json::from_value::<Vec<String>>(pending)
            .map_err(|_| err("Invalid artist releases"))?;
        let mut songs =
            serde_json::from_str::<Vec<Value>>(&raw).map_err(|_| err("Invalid artist songs"))?;
        self.restore_album_order(&mut songs, &ids);
        sort_songs(&mut songs);
        let ordered = Value::Array(songs).to_string();
        let mut db = self.db.lock().map_err(|_| err("Catalog unavailable"))?;
        let failure = |_| err("Cannot save artist order");
        let tx = db.transaction().map_err(failure)?;
        if tx
            .execute(
                "UPDATE kv SET value=?1 WHERE key=?2 AND value=?3",
                [&ordered, &key, &raw],
            )
            .map_err(failure)?
            == 1
            && tx
                .execute(
                    "UPDATE kv SET value=?1 WHERE key=?2 AND value=?3",
                    [&page.to_string(), &page_key, &raw_page],
                )
                .map_err(failure)?
                == 1
        {
            tx.commit().map_err(failure)?;
            return Ok(ordered);
        }
        Err(err("Artist changed"))
    }
}
