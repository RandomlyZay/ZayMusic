//! Platform-independent navigation, discovery and wire normalization.
use crate::{err, model::Song, NativeCore, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "kebab-case")]
pub enum Input {
    Empty,
    LibraryQuery { query: String },
    VideoUrl { url: String },
    PlaylistUrl { url: String },
    AlbumUrl { url: String },
}
pub fn classify(raw: &str) -> Input {
    let text = raw.trim();
    if text.is_empty() {
        return Input::Empty;
    }
    let query = || Input::LibraryQuery { query: text.into() };
    let Ok(url) = url::Url::parse(&if text.starts_with("http") {
        text.into()
    } else {
        format!("https://{text}")
    }) else {
        return query();
    };
    let host = url.host_str().unwrap_or("");
    let bare = host
        .strip_prefix("www.")
        .or_else(|| host.strip_prefix("m."))
        .or_else(|| host.strip_prefix("music."))
        .unwrap_or(host);
    if !["youtube.com", "youtu.be"].contains(&bare) {
        return query();
    }
    let has = |key: &str| url.query_pairs().any(|(k, v)| k == key && !v.is_empty());
    let result = url.to_string();
    if bare == "youtu.be" {
        return Input::VideoUrl { url: result };
    }
    if (url.path() == "/playlist" && has("list"))
        || (url.path() == "/watch" && has("v") && has("list"))
    {
        return Input::PlaylistUrl { url: result };
    }
    if host.starts_with("music.") && url.path().starts_with("/browse/") {
        return Input::AlbumUrl { url: result };
    }
    if url.path().starts_with("/shorts/") || url.path().starts_with("/live/") || has("v") {
        return Input::VideoUrl { url: result };
    }
    if has("list") {
        return Input::PlaylistUrl { url: result };
    }
    query()
}
pub fn list(value: &Value) -> Vec<Value> {
    match value {
        Value::Array(a) => a.clone(),
        Value::Object(_) => vec![value.clone()],
        _ => vec![],
    }
}
pub fn preview(candidate: &Value) -> Value {
    let video = candidate["videoId"].as_str().unwrap_or("");
    let mut params = url::form_urlencoded::Serializer::new(String::new());
    params.append_pair("artist", candidate["channel"].as_str().unwrap_or(""));
    params.append_pair("title", candidate["title"].as_str().unwrap_or(""));
    params.append_pair(
        "duration",
        &candidate["durationSec"].as_f64().unwrap_or(0.).to_string(),
    );
    json!({"id":format!("yt:{video}"),"title":candidate["title"].as_str().unwrap_or(""),"artist":candidate["channel"].as_str().unwrap_or(""),"album":candidate["album"].as_str().unwrap_or(""),"track":candidate["track"],"duration":candidate["durationSec"].as_f64().unwrap_or(0.),"previewUrl":format!("/api/fetch/preview/{video}?{}",params.finish()),"artworkUrl":candidate["thumbnails"].as_array().and_then(|t|t.last()).and_then(|t|t["url"].as_str()),"candidate":candidate})
}

/// Keep catalog fan-out bounded while returning results in the input order.
pub(crate) fn parallel_lookup<T: Sync, U: Send>(
    items: &[T],
    lookup: impl Fn(&T) -> U + Sync,
) -> Vec<U> {
    items
        .chunks(6)
        .flat_map(|batch| {
            std::thread::scope(|scope| {
                let work: Vec<_> = batch
                    .iter()
                    .map(|item| scope.spawn(|| lookup(item)))
                    .collect();
                work.into_iter()
                    .map(|task| task.join().expect("catalog lookup panicked"))
                    .collect::<Vec<_>>()
            })
        })
        .collect()
}

fn shelf(id: &str, title: &str, kind: &str, items: Vec<Value>) -> Value {
    json!({"id":id,"title":title,"kind":kind,"items":items})
}

/// YouTube Music artists carry a `ytartist:<browseId>` id, never a Navidrome id.
pub(crate) fn is_remote_artist(id: &str) -> bool {
    id.strip_prefix("ytartist:").is_some_and(|browse| {
        !browse.is_empty()
            && browse
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
    })
}

pub(crate) fn remote_artist_row(artist: &Value) -> Option<Value> {
    let id = artist["id"].as_str().filter(|id| is_remote_artist(id))?;
    let name = artist["name"]
        .as_str()
        .or(artist["title"].as_str())
        .map(str::trim)
        .filter(|name| !name.is_empty())?;
    let mut row = json!({"id": id, "name": name, "remote": true, "starred": true});
    if let Some(url) = artist["artworkUrl"].as_str() {
        row["artworkUrl"] = json!(url);
    }
    if let Some(starred) = artist["starred"].as_str() {
        row["starred"] = json!(starred);
    }
    Some(row)
}

pub(crate) fn remote_artists(value: &Value) -> Vec<Value> {
    let mut seen = std::collections::HashSet::new();
    list(value)
        .iter()
        .filter_map(remote_artist_row)
        .filter(|row| seen.insert(row["id"].as_str().unwrap_or("").to_owned()))
        .collect()
}

impl NativeCore {
    /// Cached follows from the last sync (`library.followedArtists`, `[]` until then).
    pub(crate) fn followed_artists(&self) -> Vec<Value> {
        let text = self
            .setting("library.followedArtists".into(), None)
            .unwrap_or_else(|_| "null".into());
        let value: Value = serde_json::from_str(&text).unwrap_or_default();
        remote_artists(&value)
    }

    pub(crate) fn followed_artist(&self, id: &str) -> Option<Value> {
        self.followed_artists()
            .into_iter()
            .find(|artist| artist["id"] == id)
    }

    /// An artist may have been followed on another device since this search.
    /// Read the current state once without rewriting every saved query on sync.
    fn refresh_search_follows(&self, value: &mut Value) {
        let Some(rows) = value.get_mut("rows").and_then(Value::as_array_mut) else {
            return;
        };
        let followed = std::cell::LazyCell::new(|| self.followed_artists());
        for row in rows {
            if row["id"].as_str().is_some_and(is_remote_artist) {
                row["starred"] = followed
                    .iter()
                    .find(|saved| saved["id"] == row["id"])
                    .map(|saved| saved["starred"].clone())
                    .unwrap_or(Value::Null);
            }
        }
    }

    /// Saved artists keep their order; cached follows append without duplicates or network.
    pub(crate) fn merge_followed_artists(&self, rows: Vec<Value>) -> Vec<Value> {
        let known: std::collections::HashSet<_> = rows
            .iter()
            .filter_map(|row| row["id"].as_str().map(str::to_owned))
            .collect();
        let mut merged = rows;
        merged.extend(
            self.followed_artists()
                .into_iter()
                .filter(|row| !known.contains(row["id"].as_str().unwrap_or(""))),
        );
        merged
    }

    /// A search already stores the artist and matching tracks together. Read
    /// the newest matching page on tap without writing a second set of follows.
    pub(crate) fn searched_artist(&self, id: &str) -> Option<(Value, Value)> {
        let text = self
            .db
            .lock()
            .ok()?
            .query_row(
                r#"SELECT value FROM kv
               WHERE (key LIKE 'browse:["New music",%' OR key LIKE 'browse:["Omnibar",%')
                 AND instr(value, ?1) > 0
               ORDER BY rowid DESC LIMIT 1"#,
                [json!(id).to_string()],
                |row| row.get::<_, String>(0),
            )
            .ok()?;
        let page: Value = serde_json::from_str(&text).ok()?;
        let mut artist = page["rows"]
            .as_array()?
            .iter()
            .find(|row| {
                row["id"] == id && row["browseKind"] == "artists" && row["name"].is_string()
            })?
            .clone();
        // A cached card may predate an unfollow on another device.
        artist["starred"] = Value::Null;
        Some((artist, page))
    }

    pub(crate) fn legacy_artist_catalog(&self, id: &str) -> Result<Value> {
        let artist = self
            .followed_artist(id)
            .or_else(|| self.searched_artist(id).map(|(artist, _)| artist))
            .ok_or_else(|| err("Artist unavailable"))?;
        let results = self.search_catalog("New music", artist["name"].as_str().unwrap_or(""))?;
        Ok(remote_artist_page(artist, results, false))
    }

    fn remote_artist_offline_catalog(&self, id: &str) -> Option<Value> {
        let (artist, results) = self.searched_artist(id)?;
        Some(remote_artist_page(
            self.followed_artist(id).unwrap_or(artist),
            results,
            true,
        ))
    }
}

fn remote_artist_page(artist: Value, mut results: Value, offline: bool) -> Value {
    let name = artist["name"].as_str().unwrap_or("");
    let mut songs = results["rows"]
        .as_array_mut()
        .map(std::mem::take)
        .unwrap_or_default();
    let browse = artist["id"]
        .as_str()
        .and_then(|id| id.strip_prefix("ytartist:"));
    let folded = name.trim().to_lowercase();
    songs.retain(|row| {
        if !row["id"].as_str().is_some_and(|id| id.starts_with("yt:"))
            || row["browseKind"]
                .as_str()
                .is_some_and(|kind| kind != "songs")
        {
            return false;
        }
        // An explicit credit wins even when the primary artist is someone
        // else. Older searches only have a channel name. Never guess from
        // substrings (for example, "Day" and "Green Day").
        if let Some(ids) = row["candidate"]["artistBrowseIds"]
            .as_array()
            .filter(|ids| !ids.is_empty())
        {
            return browse.is_some_and(|id| ids.iter().any(|credit| credit == id));
        }
        let channel = row["artist"].as_str().unwrap_or("").trim().to_lowercase();
        !folded.is_empty()
            && (channel == folded || channel.strip_suffix(" - topic") == Some(&folded))
    });
    songs.sort_by_key(|row| row["searchRank"].as_u64().unwrap_or(u64::MAX));
    let context = json!({"kind":"artists","id":artist["id"],"name":name,"coverArt":Value::Null,
        "artworkUrl":artist["artworkUrl"],"starred":artist["starred"],
        "albumCount":0,"songCount":songs.len(),"remote":true});
    json!({"page":{"title":name,"context":context,"topSongs":songs,"albums":[],"singles":[],"offline":offline},"songs":songs})
}

impl NativeCore {
    pub(crate) fn catalog_get(
        &self,
        service: &str,
        endpoint: &str,
        params: Value,
    ) -> Result<Value> {
        serde_json::from_str(&self.api(
            service.into(),
            endpoint.into(),
            "GET".into(),
            params.to_string(),
        )?)
        .map_err(|_| err("Invalid catalog response"))
    }

    fn home(&self, query: &str) -> Result<Value> {
        let old: Value = serde_json::from_str(
            &self.setting(format!("browse:{}", json!(["Home", query])), None)?,
        )
        .unwrap_or_default();
        let (discovery, newest) = std::thread::scope(|scope| {
            let newest = scope.spawn(|| {
                self.catalog_get("rest", "getAlbumList2", json!({"type":"newest","size":12}))
            });
            let discovery = self.catalog_get("fetch", "home", json!({}));
            (discovery, newest.join().expect("new album lookup panicked"))
        });
        let offline = discovery.is_err() && newest.is_err();
        let mut page = json!({"title":"Home","kind":"songs","rows":[],"extra":{"sections":[],"shelves":[]},"offline":offline});
        for (id, title, field) in [
            ("topSongs", "Your top songs", "topSongs"),
            ("rediscover", "Rediscover", "rediscover"),
        ] {
            let songs = match &discovery {
                Ok(data) => list(&data[field]),
                Err(_) => home_items(&old, id, title),
            };
            if !songs.is_empty() {
                let start = page["rows"].as_array().unwrap().len();
                page["extra"]["sections"]
                    .as_array_mut()
                    .unwrap()
                    .push(json!({"title":title,"start":start,"count":songs.len()}));
                page["rows"].as_array_mut().unwrap().extend(songs);
            }
        }
        let albums = match newest {
            Ok(value) => list(&value["albumList2"]["album"])
                .into_iter()
                .take(12)
                .map(|mut album| {
                    album["browseKind"] = json!("albums");
                    album
                })
                .collect(),
            Err(_) => home_items(&old, "recentlyAddedAlbums", "Recently added albums"),
        };
        page["extra"]["shelves"] = json!([shelf(
            "recentlyAddedAlbums",
            "Recently added albums",
            "collections",
            albums
        )]);
        self.refresh_home_local(&mut page, !offline)?;
        Ok(page)
    }

    // Server shelves can be cached; listening history and shortcuts are always local/current.
    fn refresh_home_local(&self, page: &mut Value, online: bool) -> Result<()> {
        let old_rows = list(&page["rows"]);
        let old_sections = list(&page["extra"]["sections"]);
        let mut rows = list(
            &serde_json::from_str::<Value>(&self.recent_songs()?)
                .map_err(|_| err("Invalid history"))?,
        );
        // The server retains audio for recovery. Neither that file nor a
        // stale shelf should put a retired recording back on Home.
        let removed = self.removed_ids()?;
        let visible = |song: &Value| !removed.contains(song["id"].as_str().unwrap_or(""));
        rows.retain(visible);
        let recent_songs = rows.clone();
        let mut sections = vec![];
        if !rows.is_empty() {
            sections.push(json!({"title":"Recently played","start":0,"count":rows.len()}));
        }
        for section in old_sections {
            if section["title"] == "Recently played" {
                continue;
            }
            let start = section["start"].as_u64().unwrap_or(0) as usize;
            let count = section["count"].as_u64().unwrap_or(0) as usize;
            let shelf: Vec<_> = old_rows
                .iter()
                .skip(start)
                .take(count)
                .filter(|song| visible(song))
                .cloned()
                .collect();
            if !shelf.is_empty() {
                sections
                    .push(json!({"title":section["title"],"start":rows.len(),"count":shelf.len()}));
                rows.extend(shelf);
            }
        }
        let mut contexts = list(
            &serde_json::from_str::<Value>(&self.recent_contexts()?)
                .map_err(|_| err("Invalid contexts"))?,
        );
        let recent_collections = contexts
            .iter()
            .take(12)
            .cloned()
            .map(|mut item| {
                item["browseKind"] = item["kind"].clone();
                item
            })
            .collect();
        contexts.truncate(8);
        if contexts.len() < 8 && !contexts.iter().any(|c| c["kind"] == "liked") {
            contexts.push(json!({"id":"liked","kind":"liked","name":"Liked Songs"}));
        }
        let playlists = if online && contexts.len() < 8 {
            self.browse("Playlists".into(), String::new())
                .unwrap_or_default()
        } else {
            self.setting(format!("browse:{}", json!(["Playlists", ""])), None)?
        };
        if let Ok(playlists) = serde_json::from_str::<Value>(&playlists) {
            for mut playlist in list(&playlists["rows"]) {
                if contexts.len() >= 8 {
                    break;
                }
                if !contexts
                    .iter()
                    .any(|c| c["kind"] == "playlists" && c["id"] == playlist["id"])
                {
                    playlist["kind"] = json!("playlists");
                    contexts.push(playlist);
                }
            }
        }
        let newest = home_items(page, "recentlyAddedAlbums", "Recently added albums");
        let mut top = home_items(page, "topSongs", "Your top songs");
        let mut rediscover = home_items(page, "rediscover", "Rediscover");
        top.retain(visible);
        rediscover.retain(visible);
        page["extra"]["shelves"] = json!([
            shelf(
                "recentlyPlayedCollections",
                "Recently played collections",
                "collections",
                recent_collections
            ),
            shelf(
                "recentlyAddedAlbums",
                "Recently added albums",
                "collections",
                newest
            ),
            shelf("topSongs", "Your top songs", "songs", top),
            shelf("rediscover", "Rediscover", "songs", rediscover),
            shelf(
                "recentlyPlayedSongs",
                "Recently played songs",
                "songs",
                recent_songs
            )
        ]);
        page["rows"] = json!(rows);
        page["extra"]["sections"] = json!(sections);
        page["extra"]["contexts"] = json!(contexts);
        Ok(())
    }
}

fn home_items(page: &Value, id: &str, title: &str) -> Vec<Value> {
    if let Some(shelf) = list(&page["extra"]["shelves"])
        .into_iter()
        .find(|shelf| shelf["id"] == id)
    {
        return list(&shelf["items"]);
    }
    let Some(section) = list(&page["extra"]["sections"])
        .into_iter()
        .find(|section| section["title"] == title)
    else {
        return vec![];
    };
    list(&page["rows"])
        .into_iter()
        .skip(section["start"].as_u64().unwrap_or(0) as usize)
        .take(section["count"].as_u64().unwrap_or(0) as usize)
        .collect()
}

#[uniffi::export]
impl NativeCore {
    /// Read the last saved browse result without networking. Home refreshes local history and shortcuts.
    pub fn cached_page(&self, page: String, query: String) -> Result<String> {
        if page == "Settings" {
            return Ok("null".into());
        }
        let mut value: Value =
            serde_json::from_str(&self.setting(format!("browse:{}", json!([page, query])), None)?)
                .map_err(|_| err("Invalid cached page"))?;
        if value.is_object() {
            if page == "Home" {
                self.refresh_home_local(&mut value, false)?;
            } else if page == "New music" {
                self.refresh_search_follows(&mut value);
            }
            value["cached"] = json!(true);
        }
        Ok(value.to_string())
    }

    /// Read the last saved collection, artist page or artist songs without networking.
    pub fn cached_collection(&self, kind: String, id: String) -> Result<String> {
        if kind == "Settings" {
            return Ok("null".into());
        }
        let key = if kind == "artistSongs" {
            format!("artistSongs:{id}")
        } else {
            format!("collection:{}", json!([kind, id]))
        };
        let mut value: Value = serde_json::from_str(&self.setting(key, None)?)
            .map_err(|_| err("Invalid cached collection"))?;
        if kind == "artistPage" && is_remote_artist(&id) {
            if value.is_null() {
                // A first visit from Search already has artwork and ranked
                // songs on disk. Start there while the live page loads.
                if let Some(mut preview) = self.remote_artist_offline_catalog(&id) {
                    value = preview["page"].take();
                    value["preview"] = json!(true);
                }
            } else if value["context"].is_object() {
                value["context"]["starred"] = self
                    .followed_artist(&id)
                    .map(|row| row["starred"].clone())
                    .unwrap_or(Value::Null);
            }
        } else if kind == "artistPage" && value.is_null() {
            if let Some(preview) = self.local_artist_preview(&id)? {
                value = preview;
            }
        }
        if value.is_object() {
            value["cached"] = json!(true);
        }
        Ok(value.to_string())
    }

    /// A common view model for both native UIs. Successful pages are cached for offline browsing.
    pub fn browse(&self, page: String, query: String) -> Result<String> {
        let key = format!("browse:{}", json!([page, query]));
        if page == "Home" {
            let text = self.home(&query)?.to_string();
            self.setting(key, Some(text.clone()))?;
            return Ok(text);
        }
        // Device codes and cookie/session status belong in memory, never the page cache.
        if page == "Settings" {
            self.db
                .lock()
                .map_err(|_| err("Catalog unavailable"))?
                .execute("DELETE FROM kv WHERE key=?1", [&key])
                .map_err(|_| err("Cannot clear settings cache"))?;
        }
        let result = (|| -> Result<Value> {
            let call = |service: &str, endpoint: &str, params: Value| {
                self.catalog_get(service, endpoint, params)
            };
            let mut kind = "songs";
            let mut extra = json!({});
            let rows = match page.as_str() {
                "Recent Collections" => {
                    kind = "contexts";
                    list(
                        &serde_json::from_str::<Value>(&self.recent_contexts()?)
                            .map_err(|_| err("Invalid contexts"))?,
                    )
                }
                "Recent Songs" => list(
                    &serde_json::from_str::<Value>(&self.recent_songs()?)
                        .map_err(|_| err("Invalid listening history"))?,
                ),
                "Library" => {
                    kind = "library";
                    let library = self.library_rows(&query)?;
                    extra = library["extra"].clone();
                    list(&library["rows"])
                }
                "Liked Songs" | "Albums" | "Artists" => {
                    let v = call("rest", "getStarred2", json!({}))?;
                    let field = match page.as_str() {
                        "Albums" => {
                            kind = "albums";
                            "album"
                        }
                        "Artists" => {
                            kind = "artists";
                            "artist"
                        }
                        _ => "song",
                    };
                    let mut rows = list(&v["starred2"][field]);
                    rows.sort_by(|a, b| {
                        let undated = if page == "Liked Songs" {
                            "\u{10ffff}"
                        } else {
                            ""
                        };
                        b["starred"]
                            .as_str()
                            .unwrap_or(undated)
                            .cmp(a["starred"].as_str().unwrap_or(undated))
                    });
                    if page == "Artists" {
                        rows = self.merge_followed_artists(rows);
                    }
                    rows
                }
                "All Albums" | "Recently Added" | "Recently Played" => {
                    kind = "albums";
                    let t = match page.as_str() {
                        "Recently Played" => "recent",
                        "All Albums" => "alphabeticalByName",
                        _ => "newest",
                    };
                    list(
                        &call("rest", "getAlbumList2", json!({"type":t,"size":500}))?["albumList2"]
                            ["album"],
                    )
                }
                "All Artists" => {
                    kind = "artists";
                    list(&call("rest", "getArtists", json!({}))?["artists"]["index"])
                        .iter()
                        .flat_map(|index| list(&index["artist"]))
                        .collect()
                }
                "Genres" => {
                    kind = "genres";
                    list(&call("rest", "getGenres", json!({}))?["genres"]["genre"])
                }
                "Playlists" => {
                    kind = "playlists";
                    let mut rows =
                        list(&call("rest", "getPlaylists", json!({}))?["playlists"]["playlist"]);
                    let contexts = list(
                        &serde_json::from_str::<Value>(&self.recent_contexts()?)
                            .map_err(|_| err("Invalid contexts"))?,
                    );
                    rows.sort_by_key(|row| {
                        contexts
                            .iter()
                            .position(|c| c["kind"] == "playlists" && c["id"] == row["id"])
                            .unwrap_or(usize::MAX)
                    });
                    rows
                }
                "Downloads" => {
                    extra = serde_json::from_str(&self.storage_stats()?)
                        .map_err(|_| err("Invalid storage totals"))?;
                    list(
                        &serde_json::from_str::<Value>(&self.downloads()?)
                            .map_err(|_| err("Invalid offline catalog"))?,
                    )
                    .into_iter()
                    .map(|r| {
                        let mut s = r["song"].clone();
                        s["download"] = r;
                        s
                    })
                    .collect()
                }
                "Queue" => {
                    let queue = self.queue.lock().map_err(|_| err("Queue unavailable"))?;
                    let mut rows = vec![];
                    for (index, song) in queue.secondary_queue.iter().enumerate() {
                        let mut row = json!(song);
                        row["queueLane"] = json!("priority");
                        row["queueIndex"] = json!(index);
                        rows.push(row);
                    }
                    for index in queue.upcoming_indices() {
                        if let Some(song) = queue.queue.get(index) {
                            let mut row = json!(song);
                            row["queueLane"] = json!("main");
                            row["queueIndex"] = json!(index);
                            if song.via_radio {
                                row["autoplay"] = json!(true);
                            }
                            rows.push(row);
                        }
                    }
                    rows
                }
                "Jobs" => {
                    kind = "jobs";
                    let mut rows = list(
                        &serde_json::from_str::<Value>(&self.acquisition_failures()?)
                            .map_err(|_| err("Invalid failures"))?,
                    );
                    if let Ok(v) = call("fetch", "jobs", json!({"limit":200})) {
                        self.record_server_jobs(&v["jobs"]);
                        rows.extend(list(&v["jobs"]));
                    } else if rows.is_empty() {
                        return Err(err("Server unreachable"));
                    }
                    for row in &mut rows {
                        row["name"] = row["overrides"]["title"]
                            .as_str()
                            .or(row["result"]["title"].as_str())
                            .or(row["name"].as_str())
                            .unwrap_or("Download")
                            .into();
                    }
                    rows
                }
                "Settings" => {
                    kind = "settings";
                    extra = serde_json::from_str(&self.management_status()?)
                        .map_err(|_| err("Invalid settings"))?;
                    vec![]
                }
                "Search" | "New music" | "Songs" | "Omnibar" => match classify(&query) {
                    Input::Empty if page != "Songs" => {
                        let rows = list(
                            &serde_json::from_str::<Value>(&self.recent_songs()?)
                                .map_err(|_| err("Invalid history"))?,
                        );
                        if !rows.is_empty() {
                            extra = json!({"sections":[{"title":"Recently played","start":0,"count":rows.len()}]});
                        }
                        rows
                    }
                    Input::VideoUrl { url }
                    | Input::PlaylistUrl { url }
                    | Input::AlbumUrl { url } => {
                        let v = call("fetch", "resolve", json!({"url":url}))?;
                        extra = v.clone();
                        list(&v["candidates"]).iter().map(preview).collect()
                    }
                    _ => {
                        let results = self.search_catalog(&page, &query)?;
                        extra = results["extra"].clone();
                        list(&results["rows"])
                    }
                },
                _ => return Err(err("Unknown catalog page")),
            };
            Ok(json!({"title":page,"kind":kind,"rows":rows,"extra":extra,"offline":false}))
        })();
        match result {
            Ok(value) => {
                let text = value.to_string();
                // The synchronized search index already works offline. Avoid a
                // database write for every additional keystroke.
                // A temporary songs-only result must not erase a complete search.
                if !matches!(page.as_str(), "Settings" | "Search")
                    && value["extra"]["searchOrderPending"] != true
                {
                    self.setting(key, Some(text.clone()))?;
                }
                Ok(text)
            }
            Err(error) => {
                let cached = self.setting(key, None)?;
                if let Ok(mut value) = serde_json::from_str::<Value>(&cached) {
                    if value.is_object() {
                        if page == "New music" {
                            self.refresh_search_follows(&mut value);
                        }
                        value["offline"] = json!(true);
                        return Ok(value.to_string());
                    }
                }
                Err(error)
            }
        }
    }
    pub fn open_collection(&self, kind: String, id: String) -> Result<String> {
        let key = format!("collection:{}", json!([kind, id]));
        let result = (|| -> Result<String> {
            // Use the same tracks and offline fallback as the artist screen.
            if kind == "artists" && is_remote_artist(&id) {
                let catalog = self.artist_catalog(&id)?;
                let name = catalog["page"]["context"]["name"].clone();
                return Ok(json!({"title":name,"kind":"songs","rows":catalog["songs"],"offline":catalog["page"]["offline"],"context":catalog["page"]["context"]}).to_string());
            }
            let (service, endpoint, params, container, field, next) = match kind.as_str() {
                "albums" => (
                    "rest",
                    "getAlbum",
                    json!({"id":id}),
                    "album",
                    "song",
                    "songs",
                ),
                "artists" => (
                    "rest",
                    "getArtist",
                    json!({"id":id}),
                    "artist",
                    "album",
                    "albums",
                ),
                "playlists" => (
                    "rest",
                    "getPlaylist",
                    json!({"id":id}),
                    "playlist",
                    "entry",
                    "songs",
                ),
                "genres" => (
                    "rest",
                    "getSongsByGenre",
                    json!({"genre":id,"count":500}),
                    "songList",
                    "song",
                    "songs",
                ),
                "newAlbums" => (
                    "fetch",
                    "album",
                    json!({"browseId":id}),
                    "",
                    "candidates",
                    "songs",
                ),
                _ => return Err(err("Unknown collection type")),
            };
            let v: Value = serde_json::from_str(&self.api(
                service.into(),
                endpoint.into(),
                "GET".into(),
                params.to_string(),
            )?)
            .map_err(|_| err("Invalid collection"))?;
            let mut rows = if container.is_empty() {
                list(&v[field]).iter().map(preview).collect()
            } else {
                list(&v[container][field])
            };
            if kind == "newAlbums" {
                for (index, row) in rows.iter_mut().enumerate() {
                    row["album"] = v["album"]["title"].clone();
                    if row["track"].is_null() {
                        row["track"] = json!(index + 1);
                    }
                }
            }
            if kind == "playlists" {
                for (index, row) in rows.iter_mut().enumerate() {
                    row["playlistId"] = json!(id);
                    row["playlistIndex"] = json!(index);
                }
            }
            let title = v[container]["name"]
                .as_str()
                .or(v["album"]["title"].as_str())
                .unwrap_or("Tracks");
            let source = if container.is_empty() {
                &v["album"]
            } else {
                &v[container]
            };
            let artwork = source["coverArt"].clone();
            let artwork_url = rows
                .first()
                .map(|r| r["artworkUrl"].clone())
                .unwrap_or(Value::Null);
            // Header facts come only from the server response; absent fields stay null.
            let mut context = json!({"kind":kind,"id":id,"name":title,"coverArt":artwork,
                "artworkUrl":if artwork.is_null() { artwork_url } else { Value::Null },
                "artist":source["artist"],"year":source["year"],"owner":source["owner"],
                "starred":source["starred"],"songCount":rows.len(),"duration":rows.iter().filter_map(|r| r["duration"].as_f64()).sum::<f64>()});
            if kind == "playlists" {
                context["changed"] = source["changed"].clone();
                context["playlistDuration"] = source["duration"].clone();
                context["readonly"] = source["readonly"].clone();
            }
            Ok(
                json!({"title":title,"kind":next,"rows":rows,"offline":false,"context":context})
                    .to_string(),
            )
        })();
        match result {
            Ok(text) => {
                self.setting(key, Some(text.clone()))?;
                Ok(text)
            }
            Err(error) => {
                let value = self.setting(key, None)?;
                if value != "null" {
                    let mut v: Value = serde_json::from_str(&value)
                        .map_err(|_| err("Invalid cached collection"))?;
                    v["offline"] = json!(true);
                    Ok(v.to_string())
                } else {
                    Err(error)
                }
            }
        }
    }
    pub fn acquire_song(&self, song_json: String) -> Result<String> {
        let song: Song = serde_json::from_str(&song_json).map_err(|_| err("Invalid song"))?;
        let video = song
            .id
            .strip_prefix("yt:")
            .ok_or_else(|| err("Song is already in the library"))?;
        self.queue_acquisition(serde_json::from_str(&song_json).map_err(|_|err("Invalid acquisition song"))?,json!({"videoId":video,"overrides":{"title":song.title,"artist":song.artist,"album":song.album,"track":song.track,"year":song.year}}), &mut crate::observer::AttentionChange::new(self))
    }

    pub fn warm_upcoming(&self) -> Result<()> {
        let v: Value = serde_json::from_str(&self.queue_command("{}".into())?)
            .map_err(|_| err("Invalid queue"))?;
        let ids: Vec<_> = list(&v["upcoming"])
            .iter()
            .filter_map(|s| {
                s["id"]
                    .as_str()
                    .and_then(|s| s.strip_prefix("yt:"))
                    .map(str::to_owned)
            })
            .take(2)
            .collect();
        if !ids.is_empty() {
            self.api(
                "fetch".into(),
                "preview/warm".into(),
                "POST".into(),
                json!({"videoIds":ids}).to_string(),
            )?;
        }
        Ok(())
    }
}
