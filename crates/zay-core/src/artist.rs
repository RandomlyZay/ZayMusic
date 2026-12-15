//! Artist pages from the library or YouTube Music, with a shared offline cache.
mod remote;
use crate::{
    catalog::{list, parallel_lookup},
    err, NativeCore, Result,
};
use rusqlite::Transaction;
use serde_json::{json, Value};
use std::{
    cmp::Reverse,
    collections::{HashMap, HashSet},
};

#[uniffi::export]
impl NativeCore {
    /// Return artist context, popular tracks, albums and singles, falling back to the saved page.
    pub fn artist_page(&self, id: String) -> Result<String> {
        Ok(self.artist_catalog(&id)?["page"].to_string())
    }

    /// Expand the release shelves after displaying the initial online page.
    pub fn artist_discography(&self, id: String) -> Result<String> {
        let result = self.remote_artist_catalog(&id, true)?;
        Ok(self.save_artist_catalog(&id, result)?["page"].to_string())
    }

    /// Return every library track by the artist in album, disc and track order.
    pub fn artist_songs(&self, id: String) -> Result<String> {
        Ok(self.artist_catalog(&id)?["songs"].to_string())
    }
}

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

struct LocalAlbum {
    count: usize,
    tracks: Vec<Value>,
    valid: bool,
}

struct LocalArtistData {
    albums: HashMap<String, LocalAlbum>,
    credited: Vec<Value>,
    contexts: HashMap<String, Value>,
    removed: HashSet<String>,
}

impl NativeCore {
    pub(crate) fn artist_catalog(&self, id: &str) -> Result<Value> {
        match self.fetch_artist_catalog(id) {
            Ok(result) => self.save_artist_catalog(id, result),
            Err(error) => {
                let mut page: Value =
                    serde_json::from_str(&self.cached_collection("artistPage".into(), id.into())?)
                        .map_err(|_| err("Invalid saved artist"))?;
                if !page.is_object() {
                    return Err(error);
                }
                page["offline"] = json!(true);
                let songs = if crate::catalog::is_remote_artist(id) {
                    page["topSongs"].clone()
                } else {
                    serde_json::from_str(&self.setting(format!("artistSongs:{id}"), None)?)
                        .map_err(|_| err("Invalid saved artist songs"))?
                };
                Ok(json!({"page":page,"songs":songs}))
            }
        }
    }

    fn save_artist_catalog(&self, id: &str, mut result: Value) -> Result<Value> {
        let key = format!("collection:{}", json!(["artistPage", id]));
        let mut db = self.db.lock().map_err(|_| err("Catalog unavailable"))?;
        let tx = db.transaction().map_err(|_| err("Cannot save artist"))?;
        if result["page"]["hasMore"] == true {
            // Read and merge under the same lock as the write. A slower
            // overview must never discard a concurrent complete page.
            if let Ok(old) = tx.query_row("SELECT value FROM kv WHERE key=?1", [&key], |r| {
                r.get::<_, String>(0)
            }) {
                if let Ok(saved) = serde_json::from_str(&old) {
                    remote::keep_saved_rows(&mut result, saved);
                }
            }
        }
        for (key, item) in [
            (key, &result["page"]),
            (format!("artistSongs:{id}"), &result["songs"]),
        ] {
            tx.execute(
                "INSERT OR REPLACE INTO kv VALUES(?1,?2)",
                [key, item.to_string()],
            )
            .map_err(|_| err("Cannot save artist"))?;
        }
        tx.commit().map_err(|_| err("Cannot save artist"))?;
        Ok(result)
    }

    fn fetch_artist_catalog(&self, id: &str) -> Result<Value> {
        if crate::catalog::is_remote_artist(id) {
            return self.remote_artist_catalog(id, false);
        }
        let artist = self.catalog_get("rest", "getArtist", json!({"id":id}))?["artist"].clone();
        let title = artist["name"]
            .as_str()
            .ok_or_else(|| err("Artist unavailable"))?;
        let mut releases = list(&artist["album"]);
        let (songs, popular) = if self.artist_index_ready()? {
            self.artist_tracks_local(&mut releases, id, title)?
        } else {
            self.artist_tracks_live(&mut releases, id, title)?
        };
        self.finish_artist_catalog(id, title, &artist, releases, popular, songs)
    }

    fn artist_index_ready(&self) -> Result<bool> {
        let db = self.db.lock().map_err(|_| err("Catalog unavailable"))?;
        db.table_exists(None, "library_artist_ref")
            .map_err(|_| err("Catalog unavailable"))
    }

    fn artist_tracks_live(
        &self,
        releases: &mut Vec<Value>,
        id: &str,
        title: &str,
    ) -> Result<(Vec<Value>, Result<Value>)> {
        let (album_tracks, popular, appearances) = std::thread::scope(|scope| {
            let popular = scope.spawn(|| {
                self.catalog_get(
                    "rest",
                    "getTopSongs",
                    json!({"artist":title,"id":id,"count":10}),
                )
            });
            // getArtist can omit compilations. Search the indexed track credits as well.
            let appearances = scope.spawn(|| self.library_search(title, true));
            let tracks = parallel_lookup(releases.as_slice(), |album| {
                self.catalog_get("rest", "getAlbum", json!({"id":album["id"]}))
            });
            (
                tracks,
                popular.join().expect("popular songs lookup panicked"),
                appearances
                    .join()
                    .expect("artist appearances lookup panicked"),
            )
        });
        let mut songs = vec![];
        for (release, response) in releases.iter_mut().zip(album_tracks) {
            let response = response?;
            let details = &response["album"];
            if !details.is_object() {
                return Err(err("Album unavailable"));
            }
            merge_release_details(release, details);
            let tracks = list(&details["song"]);
            if release["songCount"].is_null() {
                release["songCount"] = json!(tracks.len());
            }
            add_release_tracks(&mut songs, release, tracks, id, title);
        }
        let mut seen: HashSet<_> = songs.iter().map(|track| track["id"].clone()).collect();
        if let Ok(appearances) = appearances {
            for track in list(&appearances["song"]) {
                if is_artist_song(&track, id, title, false) && seen.insert(track["id"].clone()) {
                    songs.push(track);
                }
            }
        }
        Ok((songs, popular))
    }

    fn artist_tracks_local(
        &self,
        releases: &mut Vec<Value>,
        id: &str,
        title: &str,
    ) -> Result<(Vec<Value>, Result<Value>)> {
        let (popular, local) = std::thread::scope(|scope| {
            let popular = scope.spawn(|| {
                self.catalog_get(
                    "rest",
                    "getTopSongs",
                    json!({"artist":title,"id":id,"count":10}),
                )
            });
            let local = self.local_artist_data(id, title, releases);
            (
                popular.join().expect("popular songs lookup panicked"),
                local,
            )
        });
        let LocalArtistData {
            mut albums,
            credited,
            contexts,
            removed,
        } = local?;
        let mut complete = HashSet::new();
        let mut missing = vec![];
        for release in releases.iter() {
            let release_id = release["id"].as_str().unwrap_or("");
            let expected = release["songCount"].as_u64();
            let ready = !release_id.is_empty()
                && expected.is_some_and(|count| {
                    albums.get(release_id).is_some_and(|album| {
                        album.valid
                            && album.count >= count as usize
                            && (count > 0 || album.count == 0)
                    })
                });
            if ready {
                complete.insert(release_id.to_owned());
            } else {
                missing.push(release.clone());
            }
        }
        let partial = !missing.is_empty();
        let (live_tracks, live_appearances) = if partial {
            std::thread::scope(|scope| {
                let appearances = scope.spawn(|| self.library_search(title, true));
                let tracks = parallel_lookup(&missing, |album| {
                    self.catalog_get("rest", "getAlbum", json!({"id":album["id"]}))
                });
                (
                    tracks,
                    Some(
                        appearances
                            .join()
                            .expect("artist appearances lookup panicked"),
                    ),
                )
            })
        } else {
            (vec![], None)
        };
        let mut live = live_tracks.into_iter();
        let mut songs = vec![];
        for release in releases.iter_mut() {
            let release_id = release["id"].as_str().unwrap_or("").to_owned();
            if complete.contains(&release_id) {
                merge_release_details(release, contexts.get(&release_id).unwrap_or(&Value::Null));
                let album = albums.remove(&release_id).expect("complete local album");
                let tracks = album
                    .tracks
                    .into_iter()
                    .filter(|track| !removed.contains(track["id"].as_str().unwrap_or("")))
                    .collect();
                add_release_tracks(&mut songs, release, tracks, id, title);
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
                add_release_tracks(&mut songs, release, tracks, id, title);
            }
        }
        let mut seen: HashSet<_> = songs.iter().map(|track| track["id"].clone()).collect();
        let mut add_appearance = |track: Value| {
            let track_id = track["id"].as_str().unwrap_or("");
            if removed.contains(track_id) || !is_artist_song(&track, id, title, false) {
                return;
            }
            if seen.insert(track["id"].clone()) {
                songs.push(track);
            }
        };
        for track in credited {
            add_appearance(track);
        }
        // A partial snapshot still asks the server for appearances it may not
        // contain; ignore that lookup's failure just like the old path did.
        if partial {
            if let Some(Ok(appearances)) = live_appearances {
                for track in list(&appearances["song"]) {
                    add_appearance(track);
                }
            }
        }
        Ok((songs, popular))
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
            let mut album = LocalAlbum {
                count: 0,
                tracks: vec![],
                valid: true,
            };
            let rows = album_stmt
                .query_map([release_id], |row| row.get::<_, String>(0))
                .map_err(failure)?;
            for text in rows {
                let text = text.map_err(failure)?;
                album.count += 1;
                match serde_json::from_str::<Value>(&text) {
                    Ok(track) => album.tracks.push(track),
                    Err(_) => album.valid = false,
                }
            }
            albums.insert(release_id.to_owned(), album);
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

    fn finish_artist_catalog(
        &self,
        id: &str,
        title: &str,
        artist: &Value,
        mut releases: Vec<Value>,
        popular: Result<Value>,
        mut songs: Vec<Value>,
    ) -> Result<Value> {
        songs.sort_by_cached_key(|track| {
            (
                text(track, "album").to_lowercase(),
                text(track, "albumId").to_owned(),
                track["discNumber"].as_u64().filter(|n| *n > 0).unwrap_or(1),
                track["track"]
                    .as_u64()
                    .filter(|n| *n > 0)
                    .unwrap_or(u64::MAX),
            )
        });
        let library: HashMap<_, _> = songs
            .iter()
            .filter_map(|song| Some((song["id"].as_str()?, song)))
            .collect();
        let mut top = popular
            .ok()
            .into_iter()
            .flat_map(|value| list(&value["topSongs"]["song"]))
            .filter_map(|song| {
                if let Some(full) = library.get(song["id"].as_str()?) {
                    Some((*full).clone())
                } else if is_artist_song(&song, id, title, false) {
                    Some(song)
                } else {
                    None
                }
            })
            .collect::<Vec<_>>();
        if top.is_empty() {
            let recent: Value = serde_json::from_str(&self.recent_songs()?).unwrap_or_default();
            let played_at: HashMap<_, _> = recent
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|song| Some((song["id"].as_str()?, song["playedAt"].as_i64()?)))
                .collect();
            top = songs.clone();
            top.sort_by_cached_key(|song| {
                let last_played = crate::library::stamp(&song["played"])
                    .max(played_at.get(text(song, "id")).copied().unwrap_or(0));
                Reverse((song["playCount"].as_u64().unwrap_or(0), last_played))
            });
        }
        top.truncate(10);
        releases.sort_by_cached_key(|release| Reverse(release_date(release)));
        let (singles, albums): (Vec<_>, Vec<_>) = releases.into_iter().partition(is_single);
        let context = json!({"kind":"artists","id":id,"name":title,"coverArt":artist["coverArt"],
            "artworkUrl":artist["artworkUrl"].as_str().or(artist["artistImageUrl"].as_str()),
            "starred":artist["starred"],"albumCount":albums.len()+singles.len(),"songCount":songs.len()});
        Ok(
            json!({"page":{"title":title,"context":context,"topSongs":top,"albums":albums,"singles":singles,"offline":false},"songs":songs}),
        )
    }
}

fn merge_release_details(release: &mut Value, details: &Value) {
    for field in [
        "releaseTypes",
        "releaseDate",
        "originalReleaseDate",
        "created",
        "year",
        "songCount",
    ] {
        if release[field].is_null() {
            release[field] = details[field].clone();
        }
    }
}

fn add_release_tracks(
    songs: &mut Vec<Value>,
    release: &Value,
    tracks: Vec<Value>,
    id: &str,
    title: &str,
) {
    for mut track in tracks {
        if !is_artist_song(&track, id, title, true) {
            continue;
        }
        if track["album"].is_null() {
            track["album"] = json!(album_name(release));
        }
        if track["albumId"].is_null() {
            track["albumId"] = release["id"].clone();
        }
        songs.push(track);
    }
}

fn text<'a>(item: &'a Value, field: &str) -> &'a str {
    item[field].as_str().unwrap_or("")
}

fn is_artist_song(song: &Value, id: &str, name: &str, trust_album: bool) -> bool {
    if song["artistId"] == id
        || list(&song["artists"])
            .iter()
            .any(|artist| artist["id"] == id)
    {
        return true;
    }
    if song["artistId"].as_str().is_some() {
        return false;
    }
    match song["artist"].as_str().filter(|artist| !artist.is_empty()) {
        Some(artist) => artist.eq_ignore_ascii_case(name),
        None => trust_album,
    }
}

fn album_name(album: &Value) -> &str {
    album["name"]
        .as_str()
        .or(album["title"].as_str())
        .unwrap_or("")
}

fn is_single(release: &Value) -> bool {
    let types = &release["releaseTypes"];
    let types: Vec<_> = types
        .as_str()
        .into_iter()
        .chain(
            types
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(Value::as_str),
        )
        .collect();
    if types.is_empty() {
        return release["songCount"]
            .as_u64()
            .is_some_and(|count| count <= 3);
    }
    types
        .iter()
        .any(|kind| kind.eq_ignore_ascii_case("single") || kind.eq_ignore_ascii_case("ep"))
}

fn release_date(release: &Value) -> (u64, u64, u64, String) {
    let date = ["originalReleaseDate", "releaseDate"]
        .into_iter()
        .find_map(|field| release[field].is_object().then_some(&release[field]));
    (
        date.and_then(|date| date["year"].as_u64())
            .or(release["year"].as_u64())
            .unwrap_or(0),
        date.and_then(|date| date["month"].as_u64()).unwrap_or(0),
        date.and_then(|date| date["day"].as_u64()).unwrap_or(0),
        text(release, "created").to_owned(),
    )
}
