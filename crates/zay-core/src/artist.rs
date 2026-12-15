//! Artist pages from the library or YouTube Music, with a shared offline cache.
mod local;
mod remote;
use crate::{catalog::list, err, NativeCore, Result};
pub(crate) use local::index_artist_library;
use serde_json::{json, Value};
use std::{
    cmp::Reverse,
    collections::{HashMap, HashSet},
    sync::Arc,
};

#[uniffi::export]
impl NativeCore {
    /// Return artist context, popular tracks, albums and singles, falling back to the saved page.
    pub fn artist_page(&self, id: String) -> Result<String> {
        Ok(self.artist_catalog(&id)?["page"].to_string())
    }

    /// The phone displays release shelves before waiting for optional track-number recovery.
    pub fn artist_overview(&self, id: String) -> Result<String> {
        Ok(self.load_artist(&id, ArtistRead::Overview)?["page"].to_string())
    }

    /// Expand the release shelves after displaying the initial online page.
    pub fn artist_discography(&self, id: String) -> Result<String> {
        Ok(self.refresh_artist_catalog(&id, ArtistRead::Discography)?["page"].to_string())
    }

    /// Collect a slow Popular playlist once the completed releases are visible.
    pub fn artist_popular(&self, id: String) -> Result<String> {
        Ok(self.refresh_artist_catalog(&id, ArtistRead::Popular)?["page"].to_string())
    }

    /// Return every library track by the artist in album, disc and track order.
    pub fn artist_songs(&self, id: String) -> Result<String> {
        Ok(self.artist_catalog(&id)?["songs"].to_string())
    }
}

#[derive(Clone, Copy, PartialEq)]
enum ArtistRead {
    Overview,
    Discography,
    Popular,
    Ordered,
}

impl NativeCore {
    pub(crate) fn artist_catalog(&self, id: &str) -> Result<Value> {
        self.load_artist(id, ArtistRead::Ordered)
    }

    fn load_artist(&self, id: &str, mode: ArtistRead) -> Result<Value> {
        match self.refresh_artist_catalog(id, mode) {
            Ok(result) => Ok(result),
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
                } else if page["previewSongs"].is_array() {
                    page["previewSongs"].clone()
                } else {
                    serde_json::from_str(&self.setting(format!("artistSongs:{id}"), None)?)
                        .map_err(|_| err("Invalid saved artist songs"))?
                };
                Ok(json!({"page":page,"songs":songs}))
            }
        }
    }

    /// An iPhone refresh can supersede an in-flight expansion. Only the newest
    /// request for this artist may replace the offline page and Play queue.
    fn refresh_artist_catalog(&self, id: &str, mode: ArtistRead) -> Result<Value> {
        let ticket = Arc::new(());
        let requests = || {
            self.artist_requests
                .lock()
                .map_err(|_| err("Catalog unavailable"))
        };
        requests()?.insert(id.to_owned(), ticket.clone());
        let full = matches!(mode, ArtistRead::Discography | ArtistRead::Popular);
        let response = if full || crate::catalog::is_remote_artist(id) {
            self.remote_artist_catalog(id, full, mode == ArtistRead::Popular)
        } else {
            self.fetch_artist_catalog(id, mode)
        };
        let mut active = requests()?;
        if !active
            .get(id)
            .is_some_and(|current| Arc::ptr_eq(current, &ticket))
        {
            return response;
        }
        active.remove(id);
        self.save_artist_catalog(id, response?)
    }

    fn save_artist_catalog(&self, id: &str, mut result: Value) -> Result<Value> {
        let key = format!("collection:{}", json!(["artistPage", id]));
        let mut db = self.db.lock().map_err(|_| err("Catalog unavailable"))?;
        let tx = db.transaction().map_err(|_| err("Cannot save artist"))?;
        if result["page"]["hasMore"] == true || result["page"]["popularPending"] == true {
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

    fn fetch_artist_catalog(&self, id: &str, mode: ArtistRead) -> Result<Value> {
        let artist = self.catalog_get("rest", "getArtist", json!({"id":id}))?["artist"].clone();
        let title = artist["name"]
            .as_str()
            .ok_or_else(|| err("Artist unavailable"))?;
        let mut releases = list(&artist["album"]);
        let mut seen = HashSet::new();
        releases.retain(|release| {
            release["id"]
                .as_str()
                .is_some_and(|key| !key.is_empty() && seen.insert(key.to_owned()))
        });
        let mut unnumbered = Vec::new();
        let (songs, popular) = std::thread::scope(|scope| {
            let top = scope.spawn(|| {
                self.catalog_get(
                    "rest",
                    "getTopSongs",
                    json!({"artist":title,"id":id,"count":10}),
                )
            });
            let songs = self.artist_tracks(&mut releases, id, title, &mut unnumbered);
            (
                songs,
                top.join()
                    .unwrap_or_else(|_| Err(err("Popularity unavailable"))),
            )
        });
        let mut songs = songs?;
        if mode == ArtistRead::Ordered {
            self.restore_album_order(&mut songs, &unnumbered);
        }
        let mut catalog =
            self.finish_artist_catalog(id, title, &artist, releases, popular, songs)?;
        if mode == ArtistRead::Overview && !unnumbered.is_empty() {
            catalog["page"]["pendingOrder"] = json!(unnumbered);
        }
        Ok(catalog)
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
        sort_songs(&mut songs);
        let library: HashMap<_, _> = songs
            .iter()
            .filter_map(|song| Some((song["id"].as_str()?, song)))
            .collect();
        let removed = self.removed_ids()?;
        let mut top = popular
            .ok()
            .into_iter()
            .flat_map(|value| list(&value["topSongs"]["song"]))
            .filter_map(|song| {
                let key = song["id"].as_str()?;
                if removed.contains(key) {
                    return None;
                }
                if let Some(full) = library.get(key) {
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

fn sort_songs(songs: &mut [Value]) {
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
