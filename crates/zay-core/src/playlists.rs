//! Shared playlist mutations, including identity-preserving reorder and preview acquisition.
use crate::{catalog, err, observer::AttentionChange, queue::position, NativeCore, Result};
use serde_json::{json, Value};
use std::collections::HashSet;
#[uniffi::export]
impl NativeCore {
    /// Count distinct selected songs in each playlist, ordered like the Playlists page.
    pub fn playlist_membership(&self, songs_json: String) -> Result<String> {
        let songs: Vec<Value> =
            serde_json::from_str(&songs_json).map_err(|_| err("Invalid songs"))?;
        let ids: HashSet<_> = songs.iter().map(song_id).collect::<Result<_>>()?;
        let _mutation = self
            .playlist_mutations
            .lock()
            .map_err(|_| err("Playlist unavailable"))?;
        let page: Value = serde_json::from_str(&self.browse("Playlists".into(), "".into())?)
            .map_err(|_| err("Invalid playlist list"))?;
        let offline = page["offline"] == true;
        let mut incomplete = false;
        let playlists = catalog::parallel_lookup(&catalog::list(&page["rows"]), |summary| {
            let id = song_id(summary)?;
            let cached: Value =
                serde_json::from_str(&self.cached_collection("playlists".into(), id.into())?)
                    .map_err(|_| err("Invalid saved playlist"))?;
            let matches = matches_playlist_revision(summary, &cached);
            let playlist = if offline || matches || ids.is_empty() {
                cached
            } else {
                match self.open_collection("playlists".into(), id.into()) {
                    Ok(text) => serde_json::from_str(&text).map_err(|_| err("Invalid playlist"))?,
                    Err(_) => json!({"offline":true}),
                }
            };
            let entries = playlist["rows"].as_array().into_iter().flatten();
            let contains: HashSet<_> = entries
                .filter_map(|song| song["id"].as_str())
                .filter(|id| ids.contains(id))
                .collect();
            let mut summary = summary.clone();
            summary["contains"] = json!(contains.len());
            Ok((summary, playlist["offline"] == true))
        })
        .into_iter()
        .collect::<Result<Vec<_>>>()?;
        let playlists: Vec<_> = playlists
            .into_iter()
            .map(|(row, stale)| {
                incomplete |= stale;
                row
            })
            .collect();
        Ok(json!({"playlists":playlists,"offline":offline || incomplete}).to_string())
    }

    /// Edit a playlist. Supports adding missing songs, removing all occurrences, and undo insertion.
    pub fn playlist_command(&self, command: String) -> Result<String> {
        let v: Value =
            serde_json::from_str(&command).map_err(|_| err("Invalid playlist action"))?;
        let mut attention = AttentionChange::new(self);
        let mutation = self
            .playlist_mutations
            .lock()
            .map_err(|_| err("Playlist unavailable"))?;
        let op = v["op"].as_str().unwrap_or("");
        let id = v["id"].as_str().unwrap_or("");
        let name = v["name"].as_str().unwrap_or("").trim();
        let post = |endpoint: &str, p: Value| -> Result<Value> {
            serde_json::from_str(&if endpoint == "createPlaylist" {
                self.attach(endpoint, p)?
            } else {
                self.api("rest".into(), endpoint.into(), "POST".into(), p.to_string())?
            })
            .map_err(|_| err("Invalid playlist response"))
        };
        let result = match op {
            "create" => {
                if name.is_empty() {
                    return Err(err("Choose a playlist name"));
                }
                let mut ids = v["songIds"].as_array().cloned().unwrap_or_default();
                let songs = v["songs"].as_array().cloned().unwrap_or_default();
                let mut previews = vec![];
                for song in songs {
                    if song["id"].as_str().is_some_and(|id| id.starts_with("yt:")) {
                        previews.push(song);
                    } else if song["id"].is_string() {
                        ids.push(song["id"].clone());
                    }
                }
                let mut created = post("createPlaylist", json!({"name":name,"songId":ids}))?;
                if !previews.is_empty() {
                    if let Some(key) = created["playlist"]["id"].as_str() {
                        match self.add_playlist_songs(key, &previews, &mut attention) {
                            Ok(result) => {
                                created["queued"] = result["queued"].clone();
                            }
                            Err(_) => {
                                created["warning"] = json!("Playlist created; preview download could not be queued. Add the song again to retry.");
                            }
                        }
                    }
                }
                created
            }
            "rename" => {
                if id.is_empty() || name.is_empty() {
                    return Err(err("Choose a playlist name"));
                }
                post("updatePlaylist", json!({"playlistId":id,"name":name}))?
            }
            "delete" => {
                if id.is_empty() {
                    return Err(err("Choose a playlist"));
                }
                if cfg!(target_os = "ios") {
                    self.detach(json!({"op":"delete","id":id}))?
                } else {
                    post("deletePlaylist", json!({"id":id}))?
                }
            }
            "add" | "addMissing" => {
                if id.is_empty() {
                    return Err(err("Choose a playlist"));
                }
                let songs = v["songs"]
                    .as_array()
                    .ok_or_else(|| err("Choose songs to add"))?;
                if op == "addMissing" {
                    let current = self.playlist_entries(id)?;
                    let mut seen: HashSet<_> =
                        current.iter().map(song_id).collect::<Result<_>>()?;
                    let mut missing = vec![];
                    for song in songs {
                        if seen.insert(song_id(song)?) {
                            missing.push(song.clone());
                        }
                    }
                    self.add_playlist_songs(id, &missing, &mut attention)?
                } else {
                    self.add_playlist_songs(id, songs, &mut attention)?
                }
            }
            "labelAdd" => {
                if id.is_empty() {
                    return Err(err("Choose a playlist"));
                }
                let songs = v["songs"]
                    .as_array()
                    .ok_or_else(|| err("Choose songs to add"))?;
                self.add_label_missing(id, songs, &mut attention)?
            }
            "labelRemove" => {
                if id.is_empty() {
                    return Err(err("Choose a playlist"));
                }
                self.remove_label_songs(id, &v["songIds"])?
            }
            "removeSongs" => {
                let ids: HashSet<String> = serde_json::from_value(v["songIds"].clone())
                    .map_err(|_| err("Choose songs to remove"))?;
                let current = self.playlist_entries(id)?;
                let removed: Vec<_> = current
                    .iter()
                    .enumerate()
                    .filter_map(|(index, song)| {
                        let song_id = song["id"].as_str()?;
                        ids.contains(song_id)
                            .then_some(json!({"songId":song_id,"index":index}))
                    })
                    .collect();
                let mut retired = json!([]);
                if !removed.is_empty() {
                    let positions: Vec<_> = removed.iter().map(|row| &row["index"]).collect();
                    if cfg!(target_os = "ios") {
                        let expected: Vec<_> = removed.iter().map(|row| &row["songId"]).collect();
                        retired = self.detach(json!({"op":"remove","id":id,"positions":positions,"expected":expected}))?["removedIds"].clone();
                    } else {
                        post(
                            "updatePlaylist",
                            json!({"playlistId":id,"songIndexToRemove":positions}),
                        )?;
                    }
                }
                if retired == json!([]) {
                    json!({"removed":removed})
                } else {
                    json!({"removed":removed,"removedIds":retired})
                }
            }
            "insert" => {
                let song_id = v["songId"]
                    .as_str()
                    .filter(|id| !id.is_empty())
                    .ok_or_else(|| err("Choose a song to restore"))?;
                let mut songs = self.playlist_entries(id)?;
                let index = position(&v["index"])?;
                if index > songs.len() {
                    return Err(err("Playlist changed. Refresh it before editing."));
                }
                songs.insert(index, json!({"id":song_id}));
                let ids: Vec<_> = songs.iter().map(|song| &song["id"]).collect();
                post("createPlaylist", json!({"playlistId":id,"songId":ids}))?
            }
            "remove" | "move" => {
                if id.is_empty() {
                    return Err(err("Choose a playlist"));
                }
                let mut songs = self.playlist_entries(id)?;
                let from = v[if op == "remove" { "index" } else { "from" }]
                    .as_u64()
                    .ok_or_else(|| err("Invalid playlist position"))?
                    as usize;
                if from >= songs.len() {
                    return Err(err("Playlist changed. Refresh it before editing."));
                }
                if let Some(expected) = v["songId"].as_str() {
                    if songs[from]["id"] != expected {
                        return Err(err("Playlist changed. Refresh it before editing."));
                    }
                }
                if op == "remove" {
                    if cfg!(target_os = "ios") {
                        self.detach(json!({"op":"remove","id":id,"positions":[from],"expected":[songs[from]["id"]]}))?
                    } else {
                        post(
                            "updatePlaylist",
                            json!({"playlistId":id,"songIndexToRemove":[from]}),
                        )?
                    }
                } else {
                    let to = v["to"]
                        .as_u64()
                        .ok_or_else(|| err("Invalid playlist position"))?
                        as usize;
                    if to >= songs.len() {
                        return Err(err("Invalid playlist position"));
                    }
                    if from != to {
                        let song = songs.remove(from);
                        songs.insert(to, song);
                        let ids: Vec<_> = songs.iter().map(|s| s["id"].clone()).collect();
                        post("createPlaylist", json!({"playlistId":id,"songId":ids}))?
                    } else {
                        json!({})
                    }
                }
            }
            _ => return Err(err("Unknown playlist action")),
        };
        let db = self.db.lock().map_err(|_| err("Catalog unavailable"))?;
        db.execute(
            "DELETE FROM kv WHERE key=?1 OR key=?2",
            [
                format!("browse:{}", json!(["Playlists", ""])),
                format!("collection:{}", json!(["playlists", id])),
            ],
        )
        .map_err(|_| err("Cannot refresh playlist cache"))?;
        if op == "delete" {
            db.execute(
                "DELETE FROM kv WHERE key=?1",
                [format!("context:playlists:{id}")],
            )
            .map_err(|_| err("Cannot update recent collections"))?;
        }
        drop(db);
        drop(mutation);
        self.notify("playlists");
        Ok(result.to_string())
    }
}

impl NativeCore {
    fn playlist_entries(&self, id: &str) -> Result<Vec<Value>> {
        if id.is_empty() {
            return Err(err("Choose a playlist"));
        }
        let value = self.catalog_get("rest", "getPlaylist", json!({"id":id}))?;
        if !value["playlist"].is_object() {
            return Err(err("Playlist unavailable"));
        }
        Ok(catalog::list(&value["playlist"]["entry"]))
    }

    fn add_playlist_songs(
        &self,
        id: &str,
        songs: &[Value],
        attention: &mut AttentionChange<'_>,
    ) -> Result<Value> {
        let mut ids = vec![];
        let mut queued = 0;
        for song in songs {
            let key = song["id"]
                .as_str()
                .ok_or_else(|| err("Invalid playlist song"))?;
            if let Some(video) = key.strip_prefix("yt:") {
                let mut request = preview_request(id, video, song);
                if songs.len() == 1 {
                    request["singleSave"] = json!(true);
                }
                self.queue_acquisition(song.clone(), request, attention)?;
                queued += 1;
            } else {
                ids.push(key);
            }
        }
        if !ids.is_empty() {
            self.attach("updatePlaylist", json!({"playlistId":id,"songIdToAdd":ids}))?;
        }
        Ok(json!({"added":ids.len(),"queued":queued}))
    }

    /// Send a whole selection in one request. A single preview retains the
    /// normal individual-save job, including its singleSave semantics.
    fn add_label_missing(
        &self,
        id: &str,
        songs: &[Value],
        attention: &mut AttentionChange<'_>,
    ) -> Result<Value> {
        let mut seen = HashSet::new();
        let mut ids = vec![];
        let mut previews = vec![];
        for song in songs {
            let key = song_id(song)?;
            if !seen.insert(key) {
                continue;
            }
            if let Some(video) = key.strip_prefix("yt:") {
                previews.push((song, preview_request(id, video, song)));
            } else {
                ids.push(key);
            }
        }
        if seen.is_empty() {
            return Ok(json!({"added":0, "queued":0}));
        }
        if seen.len() == 1 && !previews.is_empty() {
            return self.add_playlist_songs(id, std::slice::from_ref(previews[0].0), attention);
        }

        let mut command = json!({"op":"addMissing","id":id,"songIds":ids});
        let mut keys = Vec::with_capacity(previews.len());
        if !previews.is_empty() {
            for (song, request) in &mut previews {
                keys.push(self.prepare_acquisition(song, request)?);
            }
            command["jobs"] = Value::Array(
                previews
                    .iter()
                    .map(|(_, request)| request.clone())
                    .collect(),
            );
        }
        let result = self
            .api(
                "fetch".into(),
                "library/label".into(),
                "POST".into(),
                command.to_string(),
            )
            .and_then(|text| {
                let response: Value =
                    serde_json::from_str(&text).map_err(|_| err("Invalid playlist response"))?;
                if !previews.is_empty()
                    && response["queued"].as_u64() != Some(previews.len() as u64)
                {
                    return Err(err("Incomplete playlist response"));
                }
                response["added"]
                    .as_u64()
                    .ok_or_else(|| err("Invalid playlist response"))
            });
        for (key, (song, request)) in keys.iter().zip(&previews) {
            self.finish_acquisition(key, song, request, result.is_ok(), attention)?;
        }
        Ok(json!({"added":result?, "queued":previews.len()}))
    }

    /// One-round-trip label remove via `detach` (which persists removed ids),
    /// never a pre-read. Dedupe/validate ids before the single request.
    fn remove_label_songs(&self, id: &str, song_ids: &Value) -> Result<Value> {
        let raw = song_ids
            .as_array()
            .ok_or_else(|| err("Choose songs to remove"))?;
        let mut seen: HashSet<&str> = HashSet::new();
        let mut ids = vec![];
        for raw_id in raw {
            let song_id = raw_id
                .as_str()
                .filter(|id| !id.is_empty())
                .ok_or_else(|| err("Choose songs to remove"))?;
            if seen.insert(song_id) {
                ids.push(song_id.to_owned());
            }
        }
        if ids.is_empty() {
            return Ok(json!({"removed":[],"removedIds":[]}));
        }
        let response = self.detach(json!({"op":"removeSongs","id":id,"songIds":ids}))?;
        if !response["removed"].is_array()
            || response
                .get("removedIds")
                .is_some_and(|value| !value.is_array())
        {
            return Err(err("Invalid removal response"));
        }
        Ok(response)
    }
}

fn preview_request(id: &str, video: &str, song: &Value) -> Value {
    json!({"videoId":video, "playlistIds":[id], "overrides":{
        "title":song["title"], "artist":song["artist"], "album":song["album"],
        "track":song["track"], "year":song["year"]
    }})
}

fn song_id(song: &Value) -> Result<&str> {
    song["id"]
        .as_str()
        .filter(|id| !id.is_empty())
        .ok_or_else(|| err("Invalid song identifier"))
}

fn matches_playlist_revision(summary: &Value, cached: &Value) -> bool {
    if !cached.is_object() {
        return false;
    }
    let context = &cached["context"];
    if let Some(changed) = summary["changed"]
        .as_str()
        .filter(|changed| !changed.is_empty())
    {
        return context["changed"] == changed;
    }
    let duration = context["playlistDuration"]
        .as_f64()
        .or(context["duration"].as_f64());
    summary["songCount"].is_number()
        && summary["songCount"] == context["songCount"]
        && summary["duration"]
            .as_f64()
            .is_some_and(|value| Some(value) == duration)
}
