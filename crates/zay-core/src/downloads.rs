//! Shared native-file catalog and download lifecycle. OS transfers report progress
//! with a ticket so cancelled or superseded work cannot overwrite newer records.
use crate::{err, model::Song, safe_id, NativeCore, Result};
use rusqlite::{params, Connection, OptionalExtension};
use serde_json::{json, Value};
use std::{
    collections::VecDeque,
    io::Write,
    path::{Component, Path},
    sync::{
        atomic::{AtomicBool, Ordering},
        Mutex,
    },
    time::{Duration, Instant},
};
pub(crate) fn migrate(db: &Connection) -> Result<()> {
    let mut statement = db
        .prepare("PRAGMA table_info(downloads)")
        .map_err(|_| err("Cannot read catalog schema"))?;
    let columns: Vec<String> = statement
        .query_map([], |r| r.get(1))
        .map_err(|_| err("Cannot read catalog schema"))?
        .collect::<std::result::Result<_, _>>()
        .map_err(|_| err("Cannot read catalog schema"))?;
    for (name, definition) in [
        ("total", "INTEGER NOT NULL DEFAULT 0"),
        ("progress", "REAL NOT NULL DEFAULT 0"),
        ("generation", "INTEGER NOT NULL DEFAULT 0"),
        ("task_key", "TEXT NOT NULL DEFAULT ''"),
    ] {
        if !columns.iter().any(|c| c == name) {
            db.execute_batch(&format!(
                "ALTER TABLE downloads ADD COLUMN {name} {definition}"
            ))
            .map_err(|_| err("Cannot migrate download catalog"))?;
        }
    }
    db.execute(
        "UPDATE downloads SET progress=1,total=bytes WHERE state='ready' AND progress=0",
        [],
    )
    .map_err(|_| err("Cannot migrate ready downloads"))?;
    db.execute_batch(
        "CREATE TABLE IF NOT EXISTS download_tickets(id INTEGER PRIMARY KEY AUTOINCREMENT)",
    )
    .map_err(|_| err("Cannot initialize transfer tickets"))?;
    // Files an iPhone replacement may leave behind if the app dies between the
    // file system and catalog steps. Only these exact paths are ever swept.
    db.execute_batch("CREATE TABLE IF NOT EXISTS download_leftovers(path TEXT PRIMARY KEY)")
        .map_err(|_| err("Cannot initialize download recovery"))?;
    db.execute("UPDATE downloads SET state='failed',error='Download interrupted; retry.',task_key='' WHERE state='downloading' AND task_key LIKE 'desktop:%'",[]).map_err(|_|err("Cannot recover interrupted transfers"))?;
    Ok(())
}
pub(crate) fn clean_partial_files(root: &Path) -> Result<()> {
    for entry in
        std::fs::read_dir(root.join("audio")).map_err(|_| err("Cannot inspect offline files"))?
    {
        let entry = entry.map_err(|_| err("Cannot inspect offline files"))?;
        let name = entry.file_name();
        let name = name.to_string_lossy();
        if let Some(stem) = name
            .strip_suffix(".part")
            .or_else(|| name.strip_suffix(".incoming"))
        {
            if let Some((id, ticket)) = stem.split_once('-') {
                if !id.is_empty()
                    && id.bytes().all(|b| b.is_ascii_hexdigit())
                    && ticket.parse::<u64>().is_ok()
                {
                    std::fs::remove_file(entry.path())
                        .map_err(|_| err("Cannot recover partial download"))?;
                }
            }
        }
    }
    Ok(())
}
#[cfg(test)]
thread_local! {
    /// Lets host tests run the iPhone storage policy on their own thread.
    static TEST_IPHONE: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}
fn iphone() -> bool {
    #[cfg(test)]
    if TEST_IPHONE.get() {
        return true;
    }
    cfg!(target_os = "ios")
}
/// Original Ogg Opus, kept byte for byte and decoded on the phone. The private
/// extension separates it from the raw `.opus` files of the oldest builds.
const COMPACT: &str = "zopus";
fn compact_opus(song: &Song) -> bool {
    iphone()
        && song.preview_url.as_deref().is_none_or(str::is_empty)
        && song
            .suffix
            .as_deref()
            .is_some_and(|suffix| suffix.trim_start_matches('.').eq_ignore_ascii_case("opus"))
}
/// A ready file from an older iPhone build that should be fetched again.
fn outdated_copy(song: &Song, path: &str) -> bool {
    legacy_audio(path)
        || (needs_iphone_mp4(song) && path.ends_with(".m4a"))
        || (compact_opus(song) && path.ends_with(".mp4"))
}
pub(crate) fn needs_iphone_mp4(song: &Song) -> bool {
    compact_opus(song)
        || (iphone()
            && song.preview_url.is_none()
            && matches!(song.suffix.as_deref(), Some("ogg" | "oga" | "webm")))
}
pub(crate) fn legacy_audio(path: &str) -> bool {
    iphone() && matches!(path.rsplit('.').next(), Some("opus" | "ogg" | "oga"))
}
/// The size of the earlier copy that an unfinished iPhone replacement still plays.
/// The catalog keeps its path until the new file commits.
pub(crate) fn retained_bytes(root: &Path, path: &str) -> Option<u64> {
    if !iphone() || !owned_path(path) || legacy_audio(path) {
        return None;
    }
    let file = root.join(path).metadata().ok()?;
    (file.is_file() && file.len() > 0).then_some(file.len())
}
fn extension(song: &Song) -> &str {
    if compact_opus(song) {
        return COMPACT;
    }
    if needs_iphone_mp4(song) {
        return "mp4";
    }
    let suffix = song.suffix.as_deref().unwrap_or("");
    match suffix.trim_start_matches('.') {
        "mp3" => "mp3",
        "ogg" | "oga" => "ogg",
        "opus" => "opus",
        "m4a" | "mp4" => "m4a",
        "aac" => "aac",
        "flac" => "flac",
        "wav" => "wav",
        _ => match song.content_type.as_deref().unwrap_or("") {
            "audio/ogg" => "ogg",
            "audio/mpeg" => "mp3",
            "audio/mp4" | "audio/aac" => "m4a",
            "audio/flac" => "flac",
            "audio/wav" => "wav",
            _ => "media",
        },
    }
}
/// Remove a recorded leftover and its record. A file that cannot be removed yet,
/// such as one in protected storage, stays recorded for the next recovery.
fn remove_leftover(db: &Connection, root: &Path, path: &str) {
    let gone = match std::fs::remove_file(root.join(path)) {
        Ok(()) => true,
        Err(error) => error.kind() == std::io::ErrorKind::NotFound,
    };
    if gone {
        let _ = db.execute("DELETE FROM download_leftovers WHERE path=?1", [path]);
    }
}
fn owned_path(path: &str) -> bool {
    let parts: Vec<_> = Path::new(path).components().collect();
    matches!(parts.as_slice(),[Component::Normal(folder),Component::Normal(_)] if *folder==std::ffi::OsStr::new("audio"))
}
#[uniffi::export]
impl NativeCore {
    /// Read the state, progress and error for matching download IDs in one catalog query.
    /// An empty list returns every download.
    pub fn download_states(&self, song_ids_json: String) -> Result<String> {
        let ids: Vec<String> =
            serde_json::from_str(&song_ids_json).map_err(|_| err("Invalid song list"))?;
        let db = self.db.lock().map_err(|_| err("Catalog unavailable"))?;
        let mut statement = db.prepare(
            "SELECT id,state,progress,error,path FROM downloads WHERE json_array_length(?1)=0 OR id IN (SELECT value FROM json_each(?1))"
        ).map_err(|_| err("Cannot read downloads"))?;
        let rows = statement
            .query_map([json!(ids).to_string()], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, f64>(2)?,
                    row.get::<_, Option<String>>(3)?,
                    row.get::<_, String>(4)?,
                ))
            })
            .map_err(|_| err("Cannot read downloads"))?;
        let mut states = serde_json::Map::new();
        for row in rows {
            let (id, state, progress, error, path) =
                row.map_err(|_| err("Invalid download record"))?;
            let state = if state == "ready" && legacy_audio(&path) {
                "legacy".to_owned()
            } else {
                state
            };
            let retained = state != "ready"
                && state != "legacy"
                && retained_bytes(&self.root, &path).is_some();
            let mut mark = json!({"state":state,"progress":progress,"error":error});
            if retained {
                mark["retained"] = Value::Bool(true);
            }
            // The phone compares these with the original format in its sync snapshot.
            if iphone() && (state == "ready" || retained) {
                for format in ["m4a", "mp4"] {
                    if Path::new(&path).extension().is_some_and(|e| e == format) {
                        mark[format] = Value::Bool(true);
                    }
                }
            }
            states.insert(id, mark);
        }
        Ok(Value::Object(states).to_string())
    }

    pub fn queue_download(&self, song_json: String) -> Result<String> {
        let item: Value =
            serde_json::from_str(&song_json).map_err(|_| err("Invalid download item"))?;
        if item["browseKind"]
            .as_str()
            .is_some_and(|kind| kind != "songs")
        {
            return Err(err("Open the collection to download its songs"));
        }
        let song: Song =
            serde_json::from_str(&song_json).map_err(|_| err("Invalid download metadata"))?;
        if song.id.starts_with("yt:") || song.preview_url.as_ref().is_some_and(|s| !s.is_empty()) {
            return Err(err(
                "Add this preview to your library before downloading it",
            ));
        }
        if song.id.is_empty() {
            return Err(err("Missing song identifier"));
        }
        let mut metadata: Value =
            serde_json::from_str(&song_json).map_err(|_| err("Invalid download metadata"))?;
        if let Some(object) = metadata.as_object_mut() {
            for key in [
                "download",
                "queueLane",
                "queueIndex",
                "playlistId",
                "playlistIndex",
            ] {
                object.remove(key);
            }
        }
        let song_json = metadata.to_string();
        // Streaming retries still use the converted MP4; only offline copies are original.
        let url = if compact_opus(&song) {
            let mut url = self.endpoint("rest", "download")?;
            url.query_pairs_mut().append_pair("id", &song.id);
            url.to_string()
        } else {
            self.media_url(song_json.clone(), true)?
        };
        let db = self.db.lock().map_err(|_| err("Catalog unavailable"))?;
        let existing: Option<(String, String, u64)> = db
            .query_row(
                "SELECT state,path,generation FROM downloads WHERE id=?1",
                [&song.id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()
            .map_err(|_| err("Cannot read download"))?;
        if let Some((state, path, ticket)) = &existing {
            let file = self.root.join(path);
            // An inaccessible compact file on a locked phone is not a missing one.
            let present = file.is_file()
                || (path.ends_with(&format!(".{COMPACT}"))
                    && !matches!(file.try_exists(), Ok(false)));
            if state == "ready" && !outdated_copy(&song, path) && owned_path(path) && present {
                return Ok(json!({"id":song.id,"ticket":ticket,"ready":true,"url":url}).to_string());
            }
            if state == "queued" || state == "downloading" {
                return Ok(
                    json!({"id":song.id,"ticket":ticket,"ready":false,"url":url,"state":state})
                        .to_string(),
                );
            }
        }
        let was_failed = existing
            .as_ref()
            .is_some_and(|(state, _, _)| state == "failed");
        db.execute("INSERT INTO download_tickets DEFAULT VALUES", [])
            .map_err(|_| err("Cannot allocate transfer ticket"))?;
        let ticket = db.last_insert_rowid() as u64;
        db.execute("INSERT INTO downloads(id,state,path,meta,bytes,error,total,progress,generation,task_key) VALUES(?1,'queued','',?2,0,NULL,0,0,?3,'') ON CONFLICT(id) DO UPDATE SET state='queued',meta=excluded.meta,bytes=0,error=NULL,total=0,progress=0,generation=excluded.generation,task_key=''",params![song.id,song_json,ticket]).map_err(|_|err("Cannot queue download"))?;
        drop(db);
        self.notify("downloads");
        if was_failed {
            self.notify("attention");
        }
        Ok(
            json!({"id":song.id,"ticket":ticket,"ready":false,"url":url,"state":"queued"})
                .to_string(),
        )
    }
    pub fn begin_download(&self, id: String, ticket: u64, task_key: String) -> Result<bool> {
        let changed=self.db.lock().map_err(|_|err("Catalog unavailable"))?.execute("UPDATE downloads SET state='downloading',task_key=?3 WHERE id=?1 AND generation=?2 AND state='queued'",params![id,ticket,task_key]).map_err(|_|err("Cannot begin download"))?;
        if changed == 1 {
            self.notify("downloads");
        }
        Ok(changed == 1)
    }
    pub fn download_active(&self, id: String, ticket: u64) -> Result<bool> {
        self.db.lock().map_err(|_|err("Catalog unavailable"))?.query_row("SELECT EXISTS(SELECT 1 FROM downloads WHERE id=?1 AND generation=?2 AND state IN ('queued','downloading'))",params![id,ticket],|r|r.get(0)).map_err(|_|err("Cannot read download"))
    }
    pub fn download_progress(
        &self,
        id: String,
        ticket: u64,
        received: u64,
        total: u64,
    ) -> Result<()> {
        let progress = if total > 0 {
            (received as f64 / total as f64).clamp(0., 0.99)
        } else {
            0.
        };
        let changed = self.db.lock().map_err(|_|err("Catalog unavailable"))?.execute("UPDATE downloads SET bytes=?3,total=?4,progress=?5 WHERE id=?1 AND generation=?2 AND state='downloading'",params![id,ticket,received,total,progress]).map_err(|_|err("Cannot save download progress"))?;
        if changed > 0 {
            self.notify_download_progress();
        }
        Ok(())
    }
    pub fn fail_download(&self, id: String, ticket: u64, reason: String) -> Result<()> {
        let message = match reason.as_str() {
            "http" => "Server rejected the download.",
            "storage" => "Could not store the downloaded file.",
            "interrupted" => "Download interrupted; retry.",
            _ => "Download connection failed; retry.",
        };
        let changed = self.db.lock().map_err(|_|err("Catalog unavailable"))?.execute("UPDATE downloads SET state='failed',error=?3,task_key='' WHERE id=?1 AND generation=?2 AND state IN ('queued','downloading')",params![id,ticket,message]).map_err(|_|err("Cannot record download failure"))?;
        if changed > 0 {
            self.notify("downloads");
            self.notify("attention");
        }
        Ok(())
    }
    pub fn cancel_download(&self, id: String) -> Result<()> {
        let changed = self.db.lock().map_err(|_|err("Catalog unavailable"))?.execute("UPDATE downloads SET state='cancelled',generation=generation+1,error=NULL,task_key='' WHERE id=?1 AND state IN ('queued','downloading')",[id]).map_err(|_|err("Cannot cancel download"))?;
        if changed > 0 {
            self.notify("downloads");
        }
        Ok(())
    }
    pub fn complete_download(&self, id: String, ticket: u64, temporary_file: String) -> Result<()> {
        let commit = self
            .download_commit
            .lock()
            .map_err(|_| err("Offline storage unavailable"))?;
        let (metadata, previous): (String, String) = {
            let db = self.db.lock().map_err(|_| err("Catalog unavailable"))?;
            db.query_row("SELECT meta,path FROM downloads WHERE id=?1 AND generation=?2 AND state IN ('queued','downloading')",params![id,ticket],|r|Ok((r.get(0)?,r.get(1)?))).map_err(|_|err("Download was cancelled or superseded"))?
        };
        let song: Song =
            serde_json::from_str(&metadata).map_err(|_| err("Invalid download metadata"))?;
        let incoming = self
            .root
            .join(format!("audio/{}-{ticket}.incoming", safe_id(&id)));
        let result = (|| -> Result<()> {
            let mut source = std::fs::File::open(&temporary_file)
                .map_err(|_| err("Temporary download missing"))?;
            let mut output =
                std::fs::File::create(&incoming).map_err(|_| err("Cannot create offline file"))?;
            let bytes = std::io::copy(&mut source, &mut output)
                .map_err(|_| err("Cannot copy offline file"))?;
            if bytes == 0 {
                return Err(err("Downloaded file is empty"));
            }
            output
                .sync_all()
                .map_err(|_| err("Cannot finish offline file"))?;
            drop(output);
            let mut suffix = extension(&song);
            if compact_opus(&song) {
                let expected = serde_json::from_str::<Value>(&metadata)
                    .ok()
                    .and_then(|v| v["size"].as_u64())
                    .filter(|size| *size > 0);
                let format = crate::opus::verify_download(&incoming, expected, song.duration)?;
                if format == crate::opus::PlaybackFormat::Caf {
                    // Leave the original bytes intact. Signal the virtual file
                    // type before AVQueuePlayer requests data from the loader.
                    suffix = "caf.zopus";
                }
            }
            let name = format!("audio/{}-{ticket}.{suffix}", safe_id(&id));
            let mut db = self.db.lock().map_err(|_| err("Catalog unavailable"))?;
            let active:bool=db.query_row("SELECT EXISTS(SELECT 1 FROM downloads WHERE id=?1 AND generation=?2 AND state IN ('queued','downloading'))",params![id,ticket],|r|r.get(0)).map_err(|_|err("Cannot read download"))?;
            if !active {
                return Err(err("Download was cancelled or superseded"));
            }
            let target = self.root.join(&name);
            let replaced = (iphone()
                && previous != name
                && owned_path(&previous)
                && previous.starts_with(&format!("audio/{}-", safe_id(&id))))
            .then_some(&previous);
            if iphone() {
                // Recorded first, so a crash before the catalog commit leaves no orphan.
                db.execute(
                    "INSERT OR IGNORE INTO download_leftovers VALUES(?1)",
                    [&name],
                )
                .map_err(|_| err("Cannot prepare offline file"))?;
            }
            if std::fs::rename(&incoming, &target).is_err() {
                let _ = db.execute("DELETE FROM download_leftovers WHERE path=?1", [&name]);
                return Err(err("Cannot commit offline file"));
            }
            if iphone() {
                // Make the new name durable before the catalog points to it.
                let _ = std::fs::File::open(self.root.join("audio")).and_then(|d| d.sync_all());
            }
            let committed = (|| {
                let tx = db.transaction()?;
                tx.execute("UPDATE downloads SET state='ready',path=?3,bytes=?4,total=?4,progress=1,error=NULL,task_key='' WHERE id=?1 AND generation=?2",params![id,ticket,name,bytes])?;
                if iphone() {
                    tx.execute("DELETE FROM download_leftovers WHERE path=?1", [&name])?;
                }
                if let Some(path) = replaced {
                    tx.execute(
                        "INSERT OR IGNORE INTO download_leftovers VALUES(?1)",
                        [path],
                    )?;
                }
                tx.commit()
            })();
            if committed.is_err() {
                remove_leftover(&db, &self.root, &name);
                return Err(err("Cannot commit offline catalog"));
            }
            if let Some(path) = replaced {
                remove_leftover(&db, &self.root, path);
            }
            Ok(())
        })();
        let _ = std::fs::remove_file(incoming);
        drop(commit);
        if result.is_ok() {
            self.notify("downloads");
        }
        result
    }
    /// Compatibility helper for a local file import. Transfer delegates use ticketed completion.
    pub fn register_download(&self, song_json: String, temporary_file: String) -> Result<()> {
        let plan: Value = serde_json::from_str(&self.queue_download(song_json)?)
            .map_err(|_| err("Invalid download plan"))?;
        if plan["ready"] == true {
            return Ok(());
        }
        self.complete_download(
            plan["id"].as_str().unwrap_or("").into(),
            plan["ticket"].as_u64().unwrap_or(0),
            temporary_file,
        )
    }
    pub fn delete_download(&self, id: String) -> Result<()> {
        let db = self.db.lock().map_err(|_| err("Catalog unavailable"))?;
        let row: Option<(String, String)> = db
            .query_row("SELECT path,state FROM downloads WHERE id=?1", [&id], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .optional()
            .map_err(|_| err("Cannot read download"))?;
        if let Some((path, _)) = &row {
            if owned_path(path) {
                let file = self.root.join(path);
                if file.exists() {
                    std::fs::remove_file(file).map_err(|_| err("Cannot remove offline file"))?;
                }
            }
        }
        db.execute("DELETE FROM downloads WHERE id=?1", [id])
            .map_err(|_| err("Cannot remove download record"))?;
        drop(db);
        if let Some((_, state)) = row {
            self.notify("downloads");
            if state == "failed" {
                self.notify("attention");
            }
        }
        Ok(())
    }
    pub fn delete_all_downloads(&self) -> Result<()> {
        let rows: Value = serde_json::from_str(&self.downloads()?)
            .map_err(|_| err("Invalid download catalog"))?;
        for row in rows.as_array().unwrap_or(&vec![]) {
            if let Some(id) = row["song"]["id"].as_str() {
                self.delete_download(id.into())?;
            }
        }
        Ok(())
    }
    pub fn recover_downloads(&self, active_json: String) -> Result<()> {
        let active: Vec<Value> =
            serde_json::from_str(&active_json).map_err(|_| err("Invalid active download list"))?;
        // Leftovers only waste space; they must never block transfer recovery.
        let _ = self.remove_leftovers();
        let db = self.db.lock().map_err(|_| err("Catalog unavailable"))?;
        let mut statement = db
            .prepare("SELECT id,generation FROM downloads WHERE state IN ('queued','downloading')")
            .map_err(|_| err("Cannot recover downloads"))?;
        let rows: Vec<(String, u64)> = statement
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
            .map_err(|_| err("Cannot recover downloads"))?
            .collect::<std::result::Result<_, _>>()
            .map_err(|_| err("Cannot recover downloads"))?;
        drop(statement);
        let mut changed = 0;
        for (id, ticket) in rows {
            if !active
                .iter()
                .any(|v| v["id"] == id && v["ticket"] == ticket)
            {
                changed += db.execute("UPDATE downloads SET state='failed',error='Download interrupted; retry.',task_key='' WHERE id=?1 AND generation=?2",params![id,ticket]).map_err(|_|err("Cannot recover download"))?;
            }
        }
        // The catalog can survive an iPhone restore without its audio files.
        // Check once at session restoration, outside the database lock. Ignore
        // access errors while protected storage is unavailable on a locked phone.
        let mut ready = db
            .prepare("SELECT id,generation,path FROM downloads WHERE state='ready'")
            .map_err(|_| err("Cannot inspect offline catalog"))?;
        let files = ready
            .query_map([], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, u64>(1)?,
                    r.get::<_, String>(2)?,
                ))
            })
            .map_err(|_| err("Cannot inspect offline catalog"))?
            .collect::<std::result::Result<Vec<_>, _>>()
            .map_err(|_| err("Cannot inspect offline catalog"))?;
        drop(ready);
        drop(db);
        for (id, generation, path) in files {
            if owned_path(&path) && matches!(self.root.join(&path).try_exists(), Ok(false)) {
                let db = self.db.lock().map_err(|_| err("Catalog unavailable"))?;
                changed += db.execute("UPDATE downloads SET state='failed',error='Offline file missing; retry.',progress=0,bytes=0 WHERE id=?1 AND generation=?2 AND state='ready'",params![id,generation]).map_err(|_|err("Cannot recover downloads"))?;
            }
        }
        if changed > 0 {
            self.notify("downloads");
            self.notify("attention");
        }
        Ok(())
    }
    pub fn storage_stats(&self) -> Result<String> {
        let db = self.db.lock().map_err(|_| err("Catalog unavailable"))?;
        let mut statement = db
            .prepare("SELECT state,bytes,path FROM downloads")
            .map_err(|_| err("Cannot read downloads"))?;
        let rows = statement
            .query_map([], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, u64>(1)?,
                    r.get::<_, String>(2)?,
                ))
            })
            .map_err(|_| err("Cannot read downloads"))?;
        let mut stats = json!({"readyBytes":0_u64,"readyCount":0_u64,"queued":0_u64,"downloading":0_u64,"failed":0_u64,"cancelled":0_u64});
        for row in rows {
            let (state, bytes, path) = row.map_err(|_| err("Invalid download record"))?;
            // During a replacement `bytes` is transfer progress; the old copy still
            // takes its own space and still plays.
            let playable = if state == "ready" {
                Some(bytes)
            } else {
                retained_bytes(&self.root, &path)
            };
            if let Some(bytes) = playable {
                stats["readyBytes"] = json!(stats["readyBytes"].as_u64().unwrap() + bytes);
                stats["readyCount"] = json!(stats["readyCount"].as_u64().unwrap() + 1);
            }
            if ["queued", "downloading", "failed", "cancelled"].contains(&state.as_str()) {
                stats[&state] = json!(stats[&state].as_u64().unwrap() + 1);
            }
        }
        Ok(stats.to_string())
    }
    pub fn downloads(&self) -> Result<String> {
        let db = self.db.lock().map_err(|_| err("Catalog unavailable"))?;
        let mut statement=db.prepare("SELECT meta,state,bytes,error,total,progress,generation FROM downloads ORDER BY rowid DESC").map_err(|_|err("Cannot read downloads"))?;
        let rows = statement
            .query_map([], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, u64>(2)?,
                    r.get::<_, Option<String>>(3)?,
                    r.get::<_, u64>(4)?,
                    r.get::<_, f64>(5)?,
                    r.get::<_, u64>(6)?,
                ))
            })
            .map_err(|_| err("Cannot read downloads"))?;
        let mut out = vec![];
        for row in rows {
            let (meta, state, bytes, error, total, progress, ticket) =
                row.map_err(|_| err("Invalid download record"))?;
            out.push(json!({"song":serde_json::from_str::<Value>(&meta).unwrap_or(Value::Null),"state":state,"bytes":bytes,"error":error,"total":total,"progress":progress,"ticket":ticket}));
        }
        Ok(json!(out).to_string())
    }
    pub fn download(&self, song_json: String) -> Result<()> {
        let plan: Value = serde_json::from_str(&self.queue_download(song_json)?)
            .map_err(|_| err("Invalid download plan"))?;
        if plan["ready"] == true {
            return Ok(());
        }
        self.transfer_download(plan)
    }
    pub fn download_many(&self, songs_json: String) -> Result<String> {
        let songs: Vec<Value> =
            serde_json::from_str(&songs_json).map_err(|_| err("Invalid download list"))?;
        let mut plans = Vec::new();
        let mut seen = std::collections::HashSet::new();
        for song in songs
            .into_iter()
            .filter(|s| s["browseKind"].as_str().is_none_or(|kind| kind == "songs"))
            .filter(|s| {
                !s["id"].as_str().is_some_and(|id| id.starts_with("yt:"))
                    && s["previewUrl"].as_str().is_none_or(str::is_empty)
            })
        {
            let plan: Value = serde_json::from_str(&self.queue_download(song.to_string())?)
                .map_err(|_| err("Invalid download plan"))?;
            if seen.insert(plan["id"].as_str().unwrap_or("").to_owned()) {
                plans.push(plan);
            }
        }
        let pending = Mutex::new(VecDeque::from(plans));
        let counts = Mutex::new((0_u64, 0_u64, 0_u64, 0_u64));
        std::thread::scope(|scope| {
            for _ in 0..2 {
                let pending = &pending;
                let counts = &counts;
                scope.spawn(move || loop {
                    let Some(song) = pending.lock().unwrap().pop_front() else {
                        break;
                    };
                    let id = song["id"].as_str().unwrap_or("").to_owned();
                    let result = if song["ready"] == true {
                        Ok(())
                    } else {
                        self.transfer_download(song)
                    };
                    let state = self
                        .db
                        .lock()
                        .unwrap()
                        .query_row("SELECT state FROM downloads WHERE id=?1", [&id], |r| {
                            r.get::<_, String>(0)
                        })
                        .unwrap_or("cancelled".into());
                    let mut counts = counts.lock().unwrap();
                    if state == "ready" {
                        counts.0 += 1;
                    } else if state == "cancelled" {
                        counts.2 += 1;
                    } else if result.is_err() || state == "failed" {
                        counts.1 += 1;
                    } else {
                        counts.3 += 1;
                    }
                });
            }
        });
        let counts = counts.into_inner().unwrap();
        Ok(
            json!({"completed":counts.0,"failed":counts.1,"cancelled":counts.2,"pending":counts.3})
                .to_string(),
        )
    }
}

impl NativeCore {
    /// Finish the file removals that an interrupted iPhone replacement recorded.
    fn remove_leftovers(&self) -> Result<()> {
        let _commit = self
            .download_commit
            .lock()
            .map_err(|_| err("Offline storage unavailable"))?;
        let db = self.db.lock().map_err(|_| err("Catalog unavailable"))?;
        let paths = db
            .prepare("SELECT path FROM download_leftovers WHERE path NOT IN (SELECT path FROM downloads)")
            .and_then(|mut statement| {
                statement
                    .query_map([], |r| r.get::<_, String>(0))?
                    .collect::<std::result::Result<Vec<_>, _>>()
            })
            .map_err(|_| err("Cannot recover downloads"))?;
        for path in paths.iter().filter(|path| owned_path(path)) {
            remove_leftover(&db, &self.root, path);
        }
        Ok(())
    }
    /// Reserve the ticket on the coordinator thread, before passing work to a
    /// transfer thread. Removing a song can now invalidate even a waiting job.
    pub fn prepare_download(&self, song_json: String) -> Result<Option<PendingDownload>> {
        let plan: Value = serde_json::from_str(&self.queue_download(song_json)?)
            .map_err(|_| err("Invalid download plan"))?;
        Ok((plan["ready"] != true).then_some(PendingDownload(plan)))
    }

    pub fn run_download(&self, job: PendingDownload, paused: &AtomicBool) -> Result<()> {
        self.transfer_while_active(job.0, paused)
    }

    fn transfer_download(&self, plan: Value) -> Result<()> {
        self.transfer_while_active(plan, &AtomicBool::new(false))
    }

    fn transfer_while_active(&self, plan: Value, paused: &AtomicBool) -> Result<()> {
        let id = plan["id"].as_str().unwrap_or("").to_string();
        let ticket = plan["ticket"].as_u64().unwrap_or(0);
        if !self.begin_download(
            id.clone(),
            ticket,
            format!("desktop:{}", std::process::id()),
        )? {
            return Ok(());
        }
        let part = self
            .root
            .join(format!("audio/{}-{ticket}.part", safe_id(&id)));
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|_| {
                let _ = self.fail_download(id.clone(), ticket, "transport".into());
                err("Cannot initialize transfer")
            })?;
        let result = runtime.block_on(async {
            let client = reqwest::Client::builder().connect_timeout(Duration::from_secs(10)).read_timeout(Duration::from_secs(60)).timeout(Duration::from_secs(3600)).build().map_err(|_|err("Cannot initialize download"))?;
            let request = client.get(plan["url"].as_str().unwrap_or("")).send();
            tokio::pin!(request);
            let mut check = tokio::time::interval(Duration::from_millis(100));
            let mut response = loop {
                tokio::select! {
                    response = &mut request, if !paused.load(Ordering::Acquire) => break response.map_err(|_|err("Download connection failed"))?,
                    _ = check.tick() => { if !self.download_active(id.clone(),ticket)? { return Err(err("Download cancelled")); } }
                }
            };
            if !response.status().is_success() || response.headers().get(reqwest::header::CONTENT_TYPE).and_then(|v|v.to_str().ok()).is_some_and(|v|v.contains("json")||v.contains("text/html")) {return Err(err("Server rejected the download"));}
            let total=response.content_length().unwrap_or(0); let mut received=0; let mut last=Instant::now();
            let mut file=std::fs::File::create(&part).map_err(|_|err("Cannot create download file"))?;
            loop {
                let chunk = loop {
                    tokio::select! {
                        chunk = response.chunk(), if !paused.load(Ordering::Acquire) => break chunk.map_err(|_|err("Download interrupted"))?,
                        _ = check.tick() => { if !self.download_active(id.clone(),ticket)? {return Err(err("Download cancelled"));} }
                    }
                };
                let Some(chunk)=chunk else { break };
                file.write_all(&chunk).map_err(|_|err("Could not write download"))?; received+=chunk.len() as u64;
                if last.elapsed()>Duration::from_millis(250) {
                    // The observer can use blocking core APIs. Leave the Tokio runtime for progress callbacks.
                    std::thread::scope(|scope| {
                        scope.spawn(|| self.download_progress(id.clone(), ticket, received, total))
                            .join().map_err(|_| err("Cannot report download progress"))?
                    })?;
                    last=Instant::now();
                }
            }
            file.sync_all().map_err(|_|err("Cannot finish download"))?; drop(file);
            if total>0 && received!=total {return Err(err("Download interrupted"));}
            Ok(())
        }).and_then(|()| self.complete_download(id.clone(), ticket, part.to_string_lossy().into()));
        let _ = std::fs::remove_file(part);
        if result.is_err() {
            let _ = self.fail_download(id, ticket, "transport".into());
        }
        result
    }
}

/// Rust-only transfer handle. Its source URL and ticket are issued together
/// by the core, never supplied by a desktop widget or an imported snapshot.
pub struct PendingDownload(Value);

#[cfg(test)]
mod tests {
    use super::*;
    use std::{path::PathBuf, sync::Arc};

    /// A core running the iPhone policy, with a song saved by an older build.
    struct Phone {
        core: Arc<NativeCore>,
        root: PathBuf,
    }
    const OLD: &[u8] = b"an inflated older copy";
    fn original() -> &'static [u8] {
        static OPUS: std::sync::LazyLock<Vec<u8>> =
            std::sync::LazyLock::new(|| crate::opus::tests::fixture(false, 50).0);
        &OPUS
    }
    impl Phone {
        fn new() -> Self {
            TEST_IPHONE.set(true);
            let root = std::env::temp_dir().join(format!("zay-compact-{}", rand::random::<u64>()));
            Self {
                core: Self::open(&root),
                root,
            }
        }
        fn open(root: &Path) -> Arc<NativeCore> {
            NativeCore::new(
                "https://example.invalid".into(),
                root.to_string_lossy().into(),
            )
            .unwrap()
        }
        fn restart(&mut self) {
            self.core = Self::open(&self.root);
            self.core.recover_downloads("[]".into()).unwrap();
        }
        fn with_old(extension: &str) -> (Self, String) {
            let phone = Self::new();
            let path = phone.save_old("song", 900, extension);
            (phone, path)
        }
        fn save_old(&self, id: &str, ticket: u64, extension: &str) -> String {
            let path = format!("audio/{}-{ticket}.{extension}", safe_id(id));
            std::fs::write(self.root.join(&path), OLD).unwrap();
            self.core
                .db
                .lock()
                .unwrap()
                .execute(
                    "INSERT INTO downloads(id,state,path,meta,bytes,total,progress,generation) VALUES(?1,'ready',?2,?3,?4,?4,1,?5)",
                    params![id, path, song(id, "opus").to_string(), OLD.len() as u64, ticket],
                )
                .unwrap();
            path
        }
        fn queue(&self, song: Value) -> Value {
            serde_json::from_str(&self.core.queue_download(song.to_string()).unwrap()).unwrap()
        }
        fn start(&self) -> u64 {
            let ticket = self.queue(song("song", "opus"))["ticket"].as_u64().unwrap();
            assert!(self
                .core
                .begin_download("song".into(), ticket, "ios:1".into())
                .unwrap());
            ticket
        }
        fn complete(&self, ticket: u64, data: &[u8]) -> Result<()> {
            let file = self.root.join("transfer");
            std::fs::write(&file, data).unwrap();
            self.core
                .complete_download("song".into(), ticket, file.to_string_lossy().into())
        }
        fn mark(&self) -> Value {
            let all: Value =
                serde_json::from_str(&self.core.download_states("[]".into()).unwrap()).unwrap();
            all["song"].clone()
        }
        fn stats(&self) -> Value {
            serde_json::from_str(&self.core.storage_stats().unwrap()).unwrap()
        }
        /// What playback gets from a row that does not know the original format.
        fn playing(&self) -> Option<Vec<u8>> {
            let url = self
                .core
                .media_url(json!({"id":"song"}).to_string(), false)
                .unwrap();
            let file = url::Url::parse(&url).unwrap().to_file_path().ok()?;
            Some(std::fs::read(file).unwrap())
        }
        fn files(&self) -> Vec<String> {
            let mut names: Vec<_> = std::fs::read_dir(self.root.join("audio"))
                .unwrap()
                .map(|f| format!("audio/{}", f.unwrap().file_name().to_string_lossy()))
                .collect();
            names.sort();
            names
        }
        fn leftovers(&self) -> u64 {
            let db = self.core.db.lock().unwrap();
            db.query_row("SELECT count(*) FROM download_leftovers", [], |r| r.get(0))
                .unwrap()
        }
        fn assert_retained(&self, state: &str, path: &str) {
            let mark = self.mark();
            assert_eq!(mark["state"], state);
            assert_eq!(mark["retained"], true);
            assert_eq!(mark[path.rsplit('.').next().unwrap()], true);
            assert_eq!(self.playing().as_deref(), Some(OLD));
            assert_eq!(self.files(), [path]);
            let stats = self.stats();
            assert_eq!(stats["readyBytes"], OLD.len());
            assert_eq!(stats["readyCount"], 1);
            assert_eq!(stats[state], 1);
        }
    }
    impl Drop for Phone {
        fn drop(&mut self) {
            TEST_IPHONE.set(false);
            let _ = std::fs::remove_dir_all(&self.root);
        }
    }
    fn song(id: &str, suffix: &str) -> Value {
        json!({"id":id,"title":"Song","suffix":suffix,"size":original().len(),"duration":1})
    }

    #[test]
    fn older_copies_upgrade_once_to_the_original_opus() {
        for extension in ["mp4", "m4a"] {
            let (phone, old) = Phone::with_old(extension);
            let ready = phone.mark();
            assert_eq!(ready["state"], "ready");
            assert_eq!(ready[extension], true);
            assert!(ready["retained"].is_null());
            let plan = phone.queue(song("song", "opus"));
            assert_eq!(plan["ready"], false);
            assert_eq!(plan["url"], "https://example.invalid/rest/download?id=song");
            phone.assert_retained("queued", &old);
            let ticket = phone.start();
            assert_eq!(plan["ticket"], ticket);
            phone
                .core
                .download_progress("song".into(), ticket, 5, 10)
                .unwrap();
            phone.assert_retained("downloading", &old);

            phone.complete(ticket, original()).unwrap();
            let compact = format!("audio/{}-{ticket}.zopus", safe_id("song"));
            assert_eq!(phone.files(), [compact]);
            assert_eq!(phone.playing().as_deref(), Some(original()));
            assert_eq!(
                phone.mark(),
                json!({"state":"ready","progress":1.0,"error":null})
            );
            assert_eq!(phone.stats()["readyBytes"], original().len());
            assert_eq!(phone.leftovers(), 0);
            assert_eq!(phone.queue(song("song", "opus"))["ready"], true);
        }
    }

    #[test]
    fn failed_cancelled_and_stale_upgrades_keep_the_old_copy() {
        let (mut phone, old) = Phone::with_old("mp4");
        let first = phone.start();
        // The wrong bytes, such as an MP4 transfer queued by an older build.
        assert!(phone.complete(first, b"not the original").is_err());
        let mut damaged = original().to_vec();
        *damaged.last_mut().unwrap() ^= 1;
        assert!(phone.complete(first, &damaged).is_err());
        phone.assert_retained("downloading", &old);
        phone
            .core
            .fail_download("song".into(), first, "storage".into())
            .unwrap();
        phone.assert_retained("failed", &old);

        let second = phone.start();
        assert_ne!(second, first);
        assert!(phone.complete(first, original()).is_err());
        phone.assert_retained("downloading", &old);
        phone.core.cancel_download("song".into()).unwrap();
        assert!(phone.complete(second, original()).is_err());
        phone.assert_retained("cancelled", &old);

        let third = phone.start();
        phone.restart();
        phone.assert_retained("failed", &old);
        assert!(phone.complete(third, original()).is_err());
        let fourth = phone.start();
        phone.complete(fourth, original()).unwrap();
        assert_eq!(phone.playing().as_deref(), Some(original()));
        assert_eq!(phone.files().len(), 1);
    }

    #[test]
    fn catalog_failure_rolls_back_the_new_file_and_keeps_the_old_one() {
        let (phone, old) = Phone::with_old("mp4");
        let ticket = phone.start();
        let trigger = "CREATE TRIGGER refuse BEFORE UPDATE ON downloads WHEN NEW.state='ready' BEGIN SELECT RAISE(ABORT,'full'); END";
        phone
            .core
            .db
            .lock()
            .unwrap()
            .execute_batch(trigger)
            .unwrap();
        assert!(phone.complete(ticket, original()).is_err());
        phone.assert_retained("downloading", &old);
        assert_eq!(phone.leftovers(), 0);
        phone
            .core
            .db
            .lock()
            .unwrap()
            .execute_batch("DROP TRIGGER refuse")
            .unwrap();
        phone.complete(ticket, original()).unwrap();
        assert_eq!(phone.files().len(), 1);
    }

    #[test]
    fn recovery_removes_only_recorded_leftovers() {
        // Stopped after the new file was renamed, before the catalog commit.
        let (mut phone, old) = Phone::with_old("mp4");
        let ticket = phone.start();
        let renamed = format!("audio/{}-{ticket}.zopus", safe_id("song"));
        let stranger = "audio/unrelated.mp4";
        std::fs::write(phone.root.join(&renamed), original()).unwrap();
        std::fs::write(phone.root.join(stranger), OLD).unwrap();
        // A stale record must never remove the file that the catalog plays.
        phone
            .core
            .db
            .lock()
            .unwrap()
            .execute(
                "INSERT INTO download_leftovers VALUES(?1),(?2)",
                [&renamed, &old],
            )
            .unwrap();
        phone.restart();
        assert_eq!(phone.files(), [old.as_str(), stranger]);
        assert_eq!(phone.playing().as_deref(), Some(OLD));

        // The old file could not be removed after the commit.
        std::fs::remove_file(phone.root.join(&old)).unwrap();
        std::fs::create_dir(phone.root.join(&old)).unwrap();
        let ticket = phone.start();
        phone.complete(ticket, original()).unwrap();
        assert_eq!(phone.playing().as_deref(), Some(original()));
        assert_eq!(phone.leftovers(), 1);
        std::fs::remove_dir(phone.root.join(&old)).unwrap();
        std::fs::write(phone.root.join(&old), OLD).unwrap();
        phone.restart();
        assert!(!phone.root.join(&old).exists());
        assert!(phone.root.join(stranger).exists());
        assert_eq!(phone.playing().as_deref(), Some(original()));
        assert_eq!(phone.leftovers(), 0);
    }

    #[test]
    fn a_missing_old_copy_is_not_reported_as_retained() {
        let (mut phone, old) = Phone::with_old("mp4");
        std::fs::remove_file(phone.root.join(&old)).unwrap();
        phone.restart();
        let mark = phone.mark();
        assert_eq!(mark["state"], "failed");
        assert!(mark["retained"].is_null() && mark["mp4"].is_null());
        assert_eq!(phone.playing(), None);
        assert_eq!(phone.stats()["readyBytes"], 0);
        let ticket = phone.start();
        phone.complete(ticket, original()).unwrap();
        assert_eq!(phone.playing().as_deref(), Some(original()));
    }

    #[test]
    fn raw_legacy_files_are_fetched_again_and_never_played() {
        let (phone, _) = Phone::with_old("opus");
        assert_eq!(phone.mark()["state"], "legacy");
        let ticket = phone.start();
        assert!(phone.mark()["retained"].is_null());
        assert_eq!(phone.playing(), None);
        phone.complete(ticket, original()).unwrap();
        assert_eq!(phone.files().len(), 1);
        assert_eq!(phone.playing().as_deref(), Some(original()));
    }

    #[test]
    fn other_formats_and_streaming_keep_their_behavior() {
        let (phone, _) = Phone::with_old("mp4");
        assert_eq!(phone.queue(song("song", "webm"))["ready"], true);
        assert_eq!(phone.queue(song("song", "ogg"))["ready"], true);
        phone.save_old("native", 901, "m4a");
        assert_eq!(phone.queue(song("native", "m4a"))["ready"], true);
        phone.save_old("aac", 902, "m4a");
        let plan = phone.queue(song("aac", "webm"));
        assert_eq!(plan["ready"], false);
        let converted = "https://example.invalid/api/fetch/audio/aac/original.mp4";
        assert_eq!(plan["url"], converted);
        let stream = song("aac", "opus").to_string();
        assert_eq!(phone.core.media_url(stream, true).unwrap(), converted);
        let plan = phone.queue(song("flac", "flac"));
        assert_eq!(plan["url"], "https://example.invalid/rest/download?id=flac");

        TEST_IPHONE.set(false);
        let desktop = serde_json::from_value(song("song", "opus")).unwrap();
        assert_eq!(extension(&desktop), "opus");
        assert_eq!(phone.queue(song("song", "opus"))["ready"], true);
        assert_eq!(
            phone.mark(),
            json!({"state":"ready","progress":1.0,"error":null})
        );
    }
}
