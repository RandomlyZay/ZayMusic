//! Shared library saves, deletion and recent collection shortcuts.
use crate::{catalog, err, NativeCore, Result};
use serde_json::{json, Value};
#[uniffi::export]
impl NativeCore {
    pub fn library_command(&self, command: String) -> Result<String> {
        let v: Value = serde_json::from_str(&command).map_err(|_| err("Invalid library action"))?;
        let item = &v["item"];
        let kind = v["kind"].as_str().unwrap_or("songs");
        let op = v["op"].as_str().unwrap_or("");
        let mut attention = crate::observer::AttentionChange::new(self);
        let mut cache_edits = json!({});
        let result = match op {
            "save" | "unsave" => {
                let key = match kind {
                    "songs" => "id",
                    "albums" => "albumId",
                    "artists" => "artistId",
                    _ => return Err(err("Unsupported library item")),
                };
                let id = item["id"]
                    .as_str()
                    .filter(|s| !s.is_empty() && !s.starts_with("yt:"))
                    .ok_or_else(|| err("Choose a library item"))?;
                let response = if kind == "artists" && catalog::is_remote_artist(id) {
                    // Remote follows live only in the service seed/cache; never Navidrome.
                    let name = item["name"]
                        .as_str()
                        .or(item["title"].as_str())
                        .unwrap_or("")
                        .trim()
                        .to_owned();
                    let artist = json!({"id":id,"name":name,"artworkUrl":item["artworkUrl"]});
                    let (endpoint, payload) = if op == "save" {
                        ("library/followed-artists", artist.clone())
                    } else {
                        ("library/followed-artists/unfollow", json!({"id":id}))
                    };
                    let reply = self.api(
                        "fetch".into(),
                        endpoint.into(),
                        "POST".into(),
                        payload.to_string(),
                    )?;
                    // The server's list includes changes from the user's other devices.
                    // Older versions may only acknowledge the mutation.
                    let data: Value = serde_json::from_str(&reply).unwrap_or_default();
                    let mut follows = if data["artists"].is_array() {
                        catalog::remote_artists(&data["artists"])
                    } else {
                        self.followed_artists()
                    };
                    if op == "unsave" {
                        follows.retain(|row| row["id"] != id);
                    } else if !follows.iter().any(|row| row["id"] == id) {
                        if let Some(added) = catalog::remote_artist_row(&artist) {
                            follows.push(added);
                        }
                    }
                    self.setting(
                        "library.followedArtists".into(),
                        Some(json!(follows).to_string()),
                    )?;
                    reply
                } else if cfg!(target_os = "ios") && kind == "albums" && op == "unsave" {
                    self.detach(json!({"op":"unsaveAlbum","id":id}))?
                        .to_string()
                } else if cfg!(target_os = "ios") && kind == "albums" {
                    self.attach("star", json!({"albumId":id}))?
                } else {
                    self.api(
                        "rest".into(),
                        if op == "save" { "star" } else { "unstar" }.into(),
                        "GET".into(),
                        json!({key:id}).to_string(),
                    )?
                };
                let starred = if op == "save" {
                    json!(time::OffsetDateTime::now_utc()
                        .format(&time::format_description::well_known::Rfc3339)
                        .unwrap_or_default())
                } else {
                    Value::Null
                };
                cache_edits = json!({"starred":starred});
                if kind == "songs" {
                    self.queue_command(
                        json!({"op":"updateMetadata","id":id,"edits":{"starred":starred}})
                            .to_string(),
                    )?;
                }
                response
            }
            "likePreview" => {
                let video = item["id"]
                    .as_str()
                    .and_then(|id| id.strip_prefix("yt:"))
                    .ok_or_else(|| err("Choose a new song"))?;
                self.queue_acquisition(item.clone(),json!({"videoId":video,"likeOnSave":true,
                    "overrides":{"title":item["title"],"artist":item["artist"],"album":item["album"]}}), &mut attention)?
            }
            "acquireAlbum" => {
                let id = item["browseId"]
                    .as_str()
                    .or(item["id"].as_str())
                    .ok_or_else(|| err("Choose an album"))?;
                let collection: Value =
                    serde_json::from_str(&self.open_collection("newAlbums".into(), id.into())?)
                        .map_err(|_| err("Invalid album"))?;
                let mut queued = 0;
                let mut failed = 0;
                for song in catalog::list(&collection["rows"]) {
                    let mut request = json!({"videoId":song["id"].as_str().and_then(|id|id.strip_prefix("yt:")).unwrap_or(""),"overrides":{"title":song["title"],"artist":song["artist"],"album":song["album"],"track":song["track"],"year":song["year"]}});
                    if let Some(id) = v["playlistId"].as_str().filter(|s| !s.is_empty()) {
                        request["playlistIds"] = json!([id]);
                    }
                    if self
                        .queue_acquisition(song, request, &mut attention)
                        .is_ok()
                    {
                        queued += 1
                    } else {
                        failed += 1
                    }
                }
                if failed == 0 {
                    self.api("fetch".into(),"album-saves".into(),"POST".into(),json!({"title":item["title"].as_str().or(item["name"].as_str()).unwrap_or(""),"artist":item["artist"].as_str().unwrap_or("")}).to_string())?;
                }
                json!({"queued":queued,"failed":failed}).to_string()
            }
            "editTags" => {
                let id = item["id"]
                    .as_str()
                    .filter(|s| !s.is_empty() && !s.starts_with("yt:"))
                    .ok_or_else(|| err("Choose a library song"))?;
                let mut edits = json!({});
                if let Some(values) = v["edits"].as_object() {
                    for (key, value) in values {
                        if ["title", "artist", "album", "track", "year", "genre"]
                            .contains(&key.as_str())
                        {
                            edits[key] = value.clone();
                        }
                    }
                }
                let endpoint = format!(
                    "music/{}/tags",
                    url::form_urlencoded::byte_serialize(id.as_bytes()).collect::<String>()
                );
                let mut rest = edits.clone();
                rest["id"] = json!(id);
                let response = self
                    .api("fetch".into(), endpoint, "POST".into(), edits.to_string())
                    .or_else(|_| {
                        self.api(
                            "rest".into(),
                            "updateSong".into(),
                            "POST".into(),
                            rest.to_string(),
                        )
                    })
                    .or_else(|_| {
                        self.api(
                            "rest".into(),
                            "updateSong".into(),
                            "GET".into(),
                            rest.to_string(),
                        )
                    })?;
                self.queue_command(
                    json!({"op":"updateMetadata","id":id,"edits":edits}).to_string(),
                )?;
                cache_edits = edits;
                response
            }
            "deleteSong" => {
                let id = item["id"]
                    .as_str()
                    .filter(|s| !s.is_empty() && !s.starts_with("yt:"))
                    .ok_or_else(|| err("Choose a library song"))?;
                let path = url::form_urlencoded::byte_serialize(id.as_bytes()).collect::<String>();
                let result = self.api(
                    "fetch".into(),
                    format!("music/{path}"),
                    "DELETE".into(),
                    "{}".into(),
                )?;
                self.db
                    .lock()
                    .map_err(|_| err("Catalog unavailable"))?
                    .execute("DELETE FROM recent_songs WHERE id=?1", [id])
                    .map_err(|_| err("Cannot update history"))?;
                let snapshot: Value = serde_json::from_str(&self.queue_command("{}".into())?)
                    .map_err(|_| err("Invalid queue"))?;
                for (field, operation) in
                    [("queue", "remove"), ("secondaryQueue", "removeSecondary")]
                {
                    for (index, song) in catalog::list(&snapshot["state"][field])
                        .iter()
                        .enumerate()
                        .rev()
                    {
                        if song["id"] == id {
                            self.queue_command(json!({"op":operation,"index":index}).to_string())?;
                        }
                    }
                }
                result
            }
            _ => return Err(err("Unknown library action")),
        };
        self.update_library_cache(item, kind, &cache_edits, op == "deleteSong", op == "unsave")?;
        self.notify("library");
        Ok(result)
    }
    pub fn record_context(&self, context_json: String) -> Result<()> {
        let mut v: Value =
            serde_json::from_str(&context_json).map_err(|_| err("Invalid play context"))?;
        let kind = v["kind"].as_str().or(v["type"].as_str()).unwrap_or("");
        let kind = match kind {
            "albums" | "album" => "albums",
            "playlists" | "playlist" => "playlists",
            "liked" => "liked",
            "artists" | "artist" => "artists",
            "newAlbums" => "newAlbums",
            _ => return Ok(()),
        }
        .to_owned();
        let id = v["id"]
            .as_str()
            .filter(|s| !s.is_empty())
            .ok_or_else(|| err("Invalid play context"))?
            .to_owned();
        v["playedAt"] =
            json!((time::OffsetDateTime::now_utc().unix_timestamp_nanos() / 1_000_000) as i64);
        v["kind"] = json!(kind);
        v["id"] = json!(id);
        self.setting(format!("context:{kind}:{id}"), Some(v.to_string()))?;
        // REPLACE gives a fresh rowid and therefore stable most-recent ordering.
        self.db.lock().map_err(|_|err("Catalog unavailable"))?.execute("DELETE FROM kv WHERE key LIKE 'context:%' AND key NOT IN (SELECT key FROM kv WHERE key LIKE 'context:%' ORDER BY rowid DESC LIMIT 100)",[]).map_err(|_|err("Cannot trim history"))?;
        Ok(())
    }
    pub fn recent_contexts(&self) -> Result<String> {
        let db = self.db.lock().map_err(|_| err("Catalog unavailable"))?;
        let mut stmt = db
            .prepare(
                "SELECT value FROM kv WHERE key LIKE 'context:%' ORDER BY rowid DESC LIMIT 100",
            )
            .map_err(|_| err("Cannot read contexts"))?;
        let rows = stmt
            .query_map([], |r| r.get::<_, String>(0))
            .map_err(|_| err("Cannot read contexts"))?;
        let contexts: Vec<Value> = rows
            .filter_map(|r| r.ok().and_then(|s| serde_json::from_str(&s).ok()))
            .collect();
        Ok(json!(contexts).to_string())
    }
}

pub(crate) fn stamp(value: &Value) -> i64 {
    value.as_i64().unwrap_or_else(|| {
        value
            .as_str()
            .and_then(|s| {
                time::OffsetDateTime::parse(s, &time::format_description::well_known::Rfc3339).ok()
            })
            .map(|d| (d.unix_timestamp_nanos() / 1_000_000) as i64)
            .unwrap_or(0)
    })
}
#[uniffi::export]
impl NativeCore {
    pub fn metadata_lookup(&self, query: String) -> Result<String> {
        self.api(
            "fetch".into(),
            "metadata/lookup".into(),
            "GET".into(),
            json!({"q":query}).to_string(),
        )
    }
}
impl NativeCore {
    pub(crate) fn library_rows(&self, query: &str) -> Result<Value> {
        let options: Value = serde_json::from_str(query).unwrap_or_else(|_| json!({"text":query}));
        let filter = options["filter"].as_str().unwrap_or("all");
        let sort = options["sort"].as_str().unwrap_or("recent");
        let text = options["text"].as_str().unwrap_or("").to_lowercase();
        let starred: Value = serde_json::from_str(&self.api(
            "rest".into(),
            "getStarred2".into(),
            "GET".into(),
            "{}".into(),
        )?)
        .map_err(|_| err("Invalid library"))?;
        let playlists: Value = serde_json::from_str(&self.api(
            "rest".into(),
            "getPlaylists".into(),
            "GET".into(),
            "{}".into(),
        )?)
        .map_err(|_| err("Invalid playlists"))?;
        let contexts = catalog::list(
            &serde_json::from_str::<Value>(&self.recent_contexts()?)
                .map_err(|_| err("Invalid contexts"))?,
        );
        let recent = catalog::list(
            &serde_json::from_str::<Value>(&self.recent_songs()?)
                .map_err(|_| err("Invalid history"))?,
        );
        let mut rows = vec![
            json!({"id":"liked","name":"Liked Songs","browseKind":"liked","songCount":catalog::list(&starred["starred2"]["song"]).len(),"addedAt":i64::MAX,"playedAt":0}),
        ];
        let followed = self.merge_followed_artists(catalog::list(&starred["starred2"]["artist"]));
        for (kind, items) in [
            (
                "playlists",
                catalog::list(&playlists["playlists"]["playlist"]),
            ),
            ("albums", catalog::list(&starred["starred2"]["album"])),
            ("artists", followed),
        ] {
            if filter != "all" && filter != kind {
                continue;
            }
            for mut item in items {
                item["browseKind"] = json!(kind);
                item["addedAt"] = json!(stamp(if kind == "playlists" {
                    &item["created"]
                } else {
                    &item["starred"]
                }));
                let context = contexts
                    .iter()
                    .find(|c| c["kind"] == kind && c["id"] == item["id"]);
                let played = context.map(|c| stamp(&c["playedAt"])).unwrap_or(0);
                let artist_play = if kind == "artists" {
                    recent
                        .iter()
                        .position(|s| s["artistId"] == item["id"])
                        .map(|i| time::OffsetDateTime::now_utc().unix_timestamp() * 1000 - i as i64)
                        .unwrap_or(0)
                } else {
                    0
                };
                item["playedAt"] = json!(played.max(artist_play));
                rows.push(item);
            }
        }
        rows.retain(|row| {
            text.is_empty()
                || format!(
                    "{} {}",
                    row["name"].as_str().unwrap_or(""),
                    row["artist"].as_str().unwrap_or("")
                )
                .to_lowercase()
                .contains(&text)
        });
        rows.sort_by(|a, b| {
            if a["browseKind"] == "liked" {
                return std::cmp::Ordering::Less;
            }
            if b["browseKind"] == "liked" {
                return std::cmp::Ordering::Greater;
            }
            let rank = |v: &Value| {
                if sort == "added" {
                    stamp(&v["addedAt"])
                } else {
                    stamp(&v["addedAt"]).max(stamp(&v["playedAt"]))
                }
            };
            (if sort == "name" {
                std::cmp::Ordering::Equal
            } else {
                rank(b).cmp(&rank(a))
            })
            .then_with(|| {
                a["name"]
                    .as_str()
                    .unwrap_or("")
                    .to_lowercase()
                    .cmp(&b["name"].as_str().unwrap_or("").to_lowercase())
            })
        });
        Ok(json!({"rows":rows,"extra":options}))
    }
    fn update_library_cache(
        &self,
        item: &Value,
        kind: &str,
        edits: &Value,
        deleting: bool,
        unsave: bool,
    ) -> Result<()> {
        let id = item["id"].as_str().unwrap_or("");
        let remote = kind == "artists" && catalog::is_remote_artist(id);
        let follows = remote.then(|| self.followed_artists());
        let db = self.db.lock().map_err(|_| err("Catalog unavailable"))?;
        // Legacy keys predate the JSON [page, query] / [kind, id] format.
        // Test keys first so modern blobs are only parsed if they match below.
        db.execute(
            "DELETE FROM kv WHERE (key GLOB 'browse:*' OR key GLOB 'collection:*')
             AND instr(key, ':[') = 0 AND NOT json_valid(value)",
            [],
        )
        .map_err(|_| err("Cannot clean cache"))?;
        if id.is_empty() || (!deleting && edits.as_object().is_none_or(|fields| fields.is_empty()))
        {
            return Ok(());
        }
        let patch = |value: &mut Value| -> bool {
            let mut changed = false;
            if let Some(edits) = edits.as_object() {
                for (key, item) in edits {
                    if value.get(key) != Some(item) {
                        changed = true;
                    }
                    value[key] = item.clone();
                }
            }
            changed
        };
        let update_rows = |rows: &mut Vec<Value>, remove: bool| -> (bool, bool) {
            if remove {
                let before = rows.len();
                rows.retain(|row| row["id"] != id);
                let removed = before != rows.len();
                return (removed, removed);
            }
            let (mut changed, mut matched) = (false, false);
            for row in rows.iter_mut().filter(|row| row["id"] == id) {
                matched = true;
                changed |= patch(row);
            }
            (changed, matched)
        };
        let owned_prefix = match kind {
            "songs" => r#"browse:["Liked Songs","#,
            "albums" => r#"browse:["Albums","#,
            "artists" => r#"browse:["Artists","#,
            _ => "",
        };
        let inserting = edits["starred"].is_string();
        // Search for the JSON-escaped ID. Only the owning lists can gain a
        // new row, and a collection named "Artists" is never an owning list.
        let cached = {
            let mut stmt = db.prepare(
                r#"SELECT key,value FROM kv
                   WHERE (key LIKE 'browse:%' OR key LIKE 'collection:%' OR key LIKE 'artistSongs:%')
                     AND (instr(value, ?1) > 0 OR key LIKE ?2
                          OR (?3 AND key LIKE 'browse:["Library",%'))"#
            ).map_err(|_| err("Cannot read cache"))?;
            let owned = ((inserting || remote) && !owned_prefix.is_empty())
                .then(|| format!("{owned_prefix}%"));
            let rows = stmt
                .query_map(
                    rusqlite::params![json!(id).to_string(), owned, remote],
                    |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?)),
                )
                .map_err(|_| err("Cannot read cache"))?;
            rows.collect::<rusqlite::Result<Vec<_>>>()
                .map_err(|_| err("Cannot read cache"))?
        };
        for (key, text) in cached {
            let Ok(mut value) = serde_json::from_str::<Value>(&text) else {
                db.execute("DELETE FROM kv WHERE key=?1", [key])
                    .map_err(|_| err("Cannot update cache"))?;
                continue;
            };
            let mut changed = false;
            let mut affected = false;
            let owned = !owned_prefix.is_empty() && key.starts_with(owned_prefix);
            let library = key.starts_with(r#"browse:["Library","#);
            if let Some(rows) = value.get_mut("rows").and_then(Value::as_array_mut) {
                let (rows_changed, rows_matched) =
                    update_rows(rows, deleting || (unsave && (owned || (library && remote))));
                changed |= rows_changed;
                affected |= rows_matched;
                if let Some(saved) = follows.as_ref().filter(|_| owned || library) {
                    changed |= reconcile_follows(rows, saved, &key, library);
                } else if owned && inserting && !rows_matched {
                    let mut row = item.clone();
                    patch(&mut row);
                    rows.insert(0, row);
                    changed = true;
                }
            }
            if value["context"]["id"] == id {
                affected = true;
                changed |= patch(&mut value["context"]);
            }
            if kind == "songs" {
                if let Some(songs) = value.as_array_mut() {
                    let (songs_changed, songs_matched) = update_rows(songs, deleting);
                    changed |= songs_changed;
                    affected |= songs_matched;
                }
                if let Some(top) = value.get_mut("topSongs").and_then(Value::as_array_mut) {
                    let (top_changed, top_matched) = update_rows(top, deleting);
                    changed |= top_changed;
                    affected |= top_matched;
                }
            }
            if let Some(shelves) = value
                .pointer_mut("/extra/shelves")
                .and_then(Value::as_array_mut)
            {
                for shelf in shelves {
                    if shelf["kind"] == "songs" && kind == "songs" {
                        if let Some(rows) = shelf["items"].as_array_mut() {
                            let (shelf_changed, shelf_matched) = update_rows(rows, deleting);
                            changed |= shelf_changed;
                            affected |= shelf_matched;
                        }
                    }
                }
            }
            if deleting && value.is_object() && affected {
                let empty = json!([]);
                if value.pointer("/extra/sections") != Some(&empty) {
                    value["extra"]["sections"] = empty;
                    changed = true;
                }
            }
            if changed {
                db.execute(
                    "UPDATE kv SET value=?1 WHERE key=?2",
                    rusqlite::params![value.to_string(), key],
                )
                .map_err(|_| err("Cannot update cache"))?;
            }
        }
        if edits.as_object().is_some_and(|e| !e.is_empty()) {
            for (table, column) in [("recent_songs", "song"), ("downloads", "meta")] {
                let sql = format!("SELECT {column} FROM {table} WHERE id=?1");
                if let Ok(text) = db.query_row(&sql, [id], |r| r.get::<_, String>(0)) {
                    if let Ok(mut value) = serde_json::from_str::<Value>(&text) {
                        if patch(&mut value) {
                            db.execute(
                                &format!("UPDATE {table} SET {column}=?1 WHERE id=?2"),
                                rusqlite::params![value.to_string(), id],
                            )
                            .map_err(|_| err("Cannot update local metadata"))?;
                        }
                    }
                }
            }
        }
        Ok(())
    }
}

/// Keep the offline Library and Artists lists in sync with the authoritative
/// remote follows. Preserve the liked shortcut, local artists and client sort keys.
fn reconcile_follows(rows: &mut Vec<Value>, follows: &[Value], key: &str, library: bool) -> bool {
    let query = key
        .strip_prefix("browse:")
        .and_then(|s| serde_json::from_str::<[String; 2]>(s).ok())
        .map(|[_, query]| query)
        .unwrap_or_default();
    let options: Value = serde_json::from_str(&query).unwrap_or_else(|_| json!({"text":query}));
    let include = !library || matches!(options["filter"].as_str(), None | Some("all" | "artists"));
    let filter = if library {
        options["text"].as_str().unwrap_or("").to_lowercase()
    } else {
        String::new()
    };
    let mut wanted: std::collections::HashSet<_> = follows
        .iter()
        .filter(|row| {
            include
                && (filter.is_empty()
                    || row["name"]
                        .as_str()
                        .unwrap_or("")
                        .to_lowercase()
                        .contains(&filter))
        })
        .filter_map(|row| row["id"].as_str())
        .collect();
    let previous = rows.len();
    rows.retain(|row| match row["id"].as_str() {
        Some(id) if catalog::is_remote_artist(id) => wanted.remove(id),
        _ => true,
    });
    let changed = rows.len() != previous || !wanted.is_empty();
    for artist in follows
        .iter()
        .filter(|row| row["id"].as_str().is_some_and(|id| wanted.contains(id)))
    {
        let mut row = artist.clone();
        row["browseKind"] = json!("artists");
        rows.push(row);
    }
    changed
}
