//! YouTube Music artist pages. One browse supplies the first screen. The
//! optional second request expands the artist's own release and song shelves.
use crate::{catalog, err, search::thumbnail, NativeCore, Result};
use serde_json::{json, Value};
use std::collections::HashSet;

impl NativeCore {
    pub(super) fn remote_artist_catalog(
        &self,
        id: &str,
        full: bool,
        wait_for_songs: bool,
    ) -> Result<Value> {
        if !catalog::is_remote_artist(id) {
            return Err(err("Choose an online artist"));
        }
        let browse = &id["ytartist:".len()..];
        let mut params = json!({"browseId":browse,"full":full});
        if wait_for_songs {
            params["waitForSongs"] = json!(true);
        }
        let data = match self.catalog_get("fetch", "artist", params) {
            Ok(data) => data,
            // Older gateways don't serve artist pages. Only fall back on a
            // missing route, never repeat a timed-out request by artist name.
            Err(error) if !full && error.to_string().contains("HTTP 404") => {
                return self.legacy_artist_catalog(id);
            }
            Err(error) => return Err(error),
        };
        if data["browseId"] != browse || !data["hasMore"].is_boolean() {
            return Err(err("Invalid artist page"));
        }

        let followed = self.followed_artist(id);
        let fallback = if text(&data["name"]).is_none() || text(thumbnail(&data)).is_none() {
            followed
                .clone()
                .or_else(|| self.searched_artist(id).map(|(artist, _)| artist))
        } else {
            None
        };
        let name = text(&data["name"])
            .or_else(|| text(&fallback.as_ref()?["name"]))
            .ok_or_else(|| err("Artist unavailable"))?;
        let artwork = text(thumbnail(&data)).or_else(|| text(&fallback.as_ref()?["artworkUrl"]));
        let mut seen = HashSet::new();
        let mut releases = |kind: &str| {
            data[kind]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|release| {
                    let browse = safe_id(&release["browseId"])?;
                    let title = text(&release["title"])?;
                    if !seen.insert(browse) {
                        return None;
                    }
                    // Cards use the same remote album route as a search hit. Keep
                    // the preferred artwork URL, not every thumbnail of every LP.
                    Some(json!({
                        "id":browse, "browseId":browse, "browseKind":"newAlbums",
                        "title":title, "artist":text(&release["artist"]).unwrap_or(name),
                        "year":release["year"].as_u64(), "explicit":release["explicit"],
                        "releaseType":text(&release["releaseType"]),
                        "artworkUrl":text(thumbnail(release))
                    }))
                })
                .collect::<Vec<_>>()
        };
        let albums = releases("albums");
        let singles = releases("singles");
        let mut videos = HashSet::new();
        let songs: Vec<_> = data["candidates"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|candidate| {
                let video = safe_id(&candidate["videoId"])?;
                text(&candidate["title"])?;
                videos.insert(video).then(|| catalog::preview(candidate))
            })
            .collect();
        let context = json!({
            "kind":"artists","id":id,"name":name,"remote":true,
            "starred":followed.as_ref().map(|row| &row["starred"]),
            "artworkUrl":artwork,"monthlyListeners":text(&data["monthlyListeners"]),
            "albumCount":albums.len()+singles.len(),"songCount":songs.len()
        });
        Ok(json!({"page":{
            "title":name,"context":context,"topSongs":songs,
            "albums":albums,"singles":singles,"hasMore":data["hasMore"],"offline":false,
            "popularPending":data["popularPending"] == true
        },"songs":songs}))
    }
}

fn text(value: &Value) -> Option<&str> {
    value.as_str().map(str::trim).filter(|s| !s.is_empty())
}

fn safe_id(value: &Value) -> Option<&str> {
    text(value).filter(|s| {
        s.bytes()
            .all(|c| c.is_ascii_alphanumeric() || c == b'-' || c == b'_')
    })
}

/// Keep a complete saved page usable during a subsequent partial refresh.
/// Only a successful full response is authoritative about removed releases.
pub(super) fn keep_saved_rows(result: &mut Value, saved: Value) {
    let page = &mut result["page"];
    let mut seen = HashSet::new();
    for key in ["albums", "singles", "topSongs"] {
        for row in page[key].as_array().into_iter().flatten() {
            if let Some(id) = row["id"].as_str() {
                seen.insert(id.to_owned());
            }
        }
    }
    for key in ["albums", "singles", "topSongs"] {
        if key != "topSongs" && page["hasMore"] != true {
            continue;
        }
        if let (Some(rows), Some(old)) = (page[key].as_array_mut(), saved[key].as_array()) {
            rows.extend(
                old.iter()
                    .filter(|row| {
                        row["id"]
                            .as_str()
                            .is_some_and(|id| seen.insert(id.to_owned()))
                    })
                    .cloned(),
            );
        }
    }
    page["context"]["albumCount"] =
        json!(catalog_len(page, "albums") + catalog_len(page, "singles"));
    page["context"]["songCount"] = json!(catalog_len(page, "topSongs"));
    result["songs"] = page["topSongs"].clone();
}

fn catalog_len(page: &Value, field: &str) -> usize {
    page[field].as_array().map_or(0, Vec::len)
}
