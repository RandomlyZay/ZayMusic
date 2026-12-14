//! Artist pages from the library or YouTube Music, with a shared offline cache.
mod remote;
use crate::{
    catalog::{list, parallel_lookup},
    err, NativeCore, Result,
};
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
            let tracks = parallel_lookup(&releases, |album| {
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
            let mut tracks = list(&details["song"]);
            if release["songCount"].is_null() {
                release["songCount"] = json!(tracks.len());
            }
            tracks.retain(|song| is_artist_song(song, id, title, true));
            for mut track in tracks {
                if track["album"].is_null() {
                    track["album"] = json!(album_name(release));
                }
                if track["albumId"].is_null() {
                    track["albumId"] = release["id"].clone();
                }
                songs.push(track);
            }
        }
        let mut seen: HashSet<_> = songs.iter().map(|track| track["id"].clone()).collect();
        if let Ok(appearances) = appearances {
            songs.extend(list(&appearances["song"]).into_iter().filter(|track| {
                is_artist_song(track, id, title, false) && seen.insert(track["id"].clone())
            }));
        }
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
