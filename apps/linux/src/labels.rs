//! Optimistic membership edits live in the catalog until the server acknowledges
//! them. A single writer preserves tap order and never detaches an old home
//! before a preceding add has succeeded.
use super::{adw, gtk, json, library::Snapshot, parse, songs, App, Msg, NativeCore, Value};
use gtk::{gdk, prelude::*};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;

const STORE: &str = "desktop.labelEdits.v1";
#[derive(Clone, Debug, Serialize, Deserialize)]
struct Edit {
    serial: u64,
    command: Value,
    attempts: u32,
    #[serde(skip)]
    due: u64,
}

#[derive(Default, Serialize, Deserialize)]
pub(super) struct Edits {
    pending: Vec<Edit>,
    sequence: u64,
    // A preview remains checked after a job is accepted, until the library
    // contains its resolved recording. Persist that state across restarts.
    accepted: Vec<Value>,
    #[serde(skip)]
    active: Option<u64>,
    #[serde(skip)]
    aliases: HashMap<String, String>,
}

fn op(v: &Value) -> &str {
    v["op"].as_str().unwrap_or("")
}
fn target(v: &Value) -> &str {
    v["id"].as_str().unwrap_or("")
}
fn includes(edit: &Value, song: &Value) -> bool {
    edit["songs"]
        .as_array()
        .into_iter()
        .flatten()
        .any(|s| s["id"] == song["id"])
}
fn preview(v: &Value) -> bool {
    target(v).starts_with("yt:")
}
fn matches(snapshot: &Snapshot, label: &str, song: &Value) -> bool {
    let row = snapshot.saved(song).unwrap_or(song);
    snapshot.contains(label, target(row))
}

impl Edits {
    pub(super) fn load(core: &NativeCore) -> Self {
        core.setting(STORE.into(), None)
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default()
    }
    fn save(&self, core: &NativeCore) -> bool {
        serde_json::to_string(self)
            .ok()
            .is_some_and(|s| core.setting(STORE.into(), Some(s)).is_ok())
    }
    pub(super) fn reconcile(&mut self, snapshot: &Snapshot, core: &NativeCore) {
        let before = self.accepted.len();
        self.accepted.retain_mut(|cmd| {
            if op(cmd) != "labelAdd" {
                return false;
            }
            let id = target(cmd).to_owned();
            if let Some(rows) = cmd["songs"].as_array_mut() {
                rows.retain(|s| preview(s) && !matches(snapshot, &id, s));
                !rows.is_empty()
            } else {
                false
            }
        });
        if before != 0 {
            self.save(core);
        }
    }
    pub(super) fn decorate(&self, labels: &mut Vec<Value>) {
        for edit in self.all() {
            match op(edit) {
                "create" if !labels.iter().any(|r| r["id"] == edit["id"]) => {
                    labels.insert(0,json!({"kind":"playlists","browseKind":"playlists","id":edit["id"],"name":edit["name"],"songCount":0}));
                }
                "rename" => {
                    if let Some(row) = labels.iter_mut().find(|r| r["id"] == edit["id"]) {
                        row["name"] = edit["name"].clone();
                    }
                }
                "delete" => labels.retain(|row| row["id"] != edit["id"]),
                _ => {}
            }
        }
    }
    pub(super) fn affects(&self, id: &str) -> bool {
        self.all().any(|cmd| target(cmd) == id)
    }

    /// Only a confirmed, surviving home can suppress the last-label prompt.
    /// A second removal can arrive while the first is still on the wire.
    pub(super) fn other_home(&self, snapshot: &Snapshot, label: &str, song: &Value) -> bool {
        let saved = snapshot.saved(song).unwrap_or(song);
        snapshot.album_saved(saved)
            || snapshot.labels_for(saved).any(|other| {
                other != label
                    && !self.all().any(|edit| {
                        target(edit) == other
                            && (op(edit) == "delete"
                                || op(edit) == "labelRemove"
                                    && (includes(edit, saved) || includes(edit, song)))
                    })
            })
    }

    // Drop only dependent operations. Losing an unrelated unchecked label on
    // another song would silently revert an edit made while offline.
    fn reject(&mut self, failed: &Value) {
        if op(failed) == "create" {
            self.pending.retain(|e| {
                target(&e.command) != target(failed) && e.command["needsHome"] != failed["id"]
            });
        } else if op(failed) == "labelAdd" {
            self.pending.retain(|edit| {
                let later = &edit.command;
                let dependent = op(later) == "like" && target(later) == target(failed)
                    || op(later) == "labelRemove" && later["needsHome"] == failed["id"];
                !dependent || !includes(failed, &later["songs"][0])
            });
        }
    }

    fn all(&self) -> impl Iterator<Item = &Value> {
        self.accepted
            .iter()
            .chain(self.pending.iter().map(|e| &e.command))
    }
    pub(super) fn contains(&self, snapshot: Option<&Snapshot>, label: &str, song: &Value) -> bool {
        let mut included = snapshot.is_some_and(|s| matches(s, label, song));
        for cmd in self
            .all()
            .filter(|v| target(v) == label && includes(v, song))
        {
            match op(cmd) {
                "labelRemove" => included = false,
                "labelAdd" | "insert" => included = true,
                _ => {}
            }
        }
        included
    }
    pub(super) fn overlay(&self, id: &str, rows: &mut Vec<Value>) {
        for cmd in self.all().filter(|v| target(v) == id) {
            match op(cmd) {
                "labelRemove" => rows.retain(|song| !includes(cmd, song)),
                "move" => {
                    let (Some(from), Some(to)) = (cmd["from"].as_u64(), cmd["to"].as_u64()) else {
                        continue;
                    };
                    let (from, to) = (from as usize, to as usize);
                    if to < rows.len() && rows.get(from).is_some_and(|s| s["id"] == cmd["songId"]) {
                        let row = rows.remove(from);
                        rows.insert(to, row);
                    }
                }
                "labelAdd" | "insert" => {
                    for mut song in songs(&cmd["songs"]) {
                        let pos = cmd["index"]
                            .as_u64()
                            .map(|n| n as usize)
                            .unwrap_or(rows.len())
                            .min(rows.len());
                        let included = if op(cmd) == "insert" {
                            rows.get(pos).is_some_and(|row| row["id"] == song["id"])
                        } else {
                            rows.iter().any(|row| row["id"] == song["id"])
                        };
                        if !included {
                            song["playlistId"] = json!(id);
                            rows.insert(pos, song);
                        }
                    }
                }
                _ => {}
            }
        }
        for (pos, song) in rows.iter_mut().enumerate() {
            song["playlistIndex"] = json!(pos);
        }
    }
    fn push(&mut self, mut cmd: Value) {
        if let Some(id) = self.aliases.get(target(&cmd)) {
            cmd["id"] = json!(id);
        }
        // An unstarted add followed by its exact inverse need not acquire
        // anything. Never coalesce a dispatched write with an unknown result.
        if let Some(last) = self.pending.last() {
            if last.command == cmd {
                return;
            }
            if op(&cmd) == "labelRemove"
                && op(&last.command) == "labelAdd"
                && target(&cmd) == target(&last.command)
                && last.attempts == 0
                && last.command["songs"] == cmd["songs"]
            {
                self.pending.pop();
                return;
            }
        }
        self.sequence += 1;
        self.pending.push(Edit {
            serial: self.sequence,
            command: cmd,
            attempts: 0,
            due: 0,
        });
    }
    fn materialize(&mut self, old: &str, id: &str) {
        self.aliases.insert(old.into(), id.into());
        for cmd in self
            .pending
            .iter_mut()
            .map(|e| &mut e.command)
            .chain(&mut self.accepted)
        {
            if target(cmd) == old {
                cmd["id"] = json!(id);
            }
            if cmd["needsHome"] == old {
                cmd["needsHome"] = json!(id);
            }
        }
    }
    fn next(&self, tick: u64) -> Option<usize> {
        let mut waiting = Vec::new();
        for (i, e) in self.pending.iter().enumerate() {
            // Resolving a single pending preview can take minutes. Preserve
            // order for that recording and for operations on positions, but
            // don't block work on unrelated songs in the very same label.
            if waiting.iter().any(|older: &&Value| {
                target(older) == target(&e.command)
                    && (!matches!(op(&e.command), "labelAdd" | "labelRemove" | "like")
                        || includes(&e.command, &older["songs"][0]))
            }) {
                continue;
            }
            if e.due <= tick {
                return Some(i);
            }
            if !is_preview_removal(&e.command) {
                break;
            }
            waiting.push(&e.command);
        }
        None
    }
}
fn is_preview_removal(cmd: &Value) -> bool {
    op(cmd) == "labelRemove" && preview(&cmd["songs"][0])
}

fn execute(core: &NativeCore, mut cmd: Value, attempt: u32) -> Result<Value, String> {
    let request = |service: &str, endpoint: &str, method: &str, body: Value| {
        core.api(
            service.into(),
            endpoint.into(),
            method.into(),
            body.to_string(),
        )
        .map(|s| parse(&s))
        .map_err(|e| e.to_string())
    };
    match op(&cmd) {
        "create" => {
            if attempt > 1 {
                let page = request("rest", "getPlaylists", "GET", json!({}))?;
                if let Some(row) = songs(&page["playlists"]["playlist"])
                    .into_iter()
                    .find(|r| r["name"] == cmd["name"] && r["readonly"] != true)
                {
                    return Ok(json!({"playlist":row}));
                }
            }
            cmd = json!({"op":"create","name":cmd["name"]});
        }
        "labelRemove" => {
            let song = &cmd["songs"][0];
            let mut id = target(song).to_owned();
            if is_preview_removal(&cmd) {
                let data = request(
                    "fetch",
                    "library/label-membership",
                    "POST",
                    json!({"songIds":[id],"previews":{&id:{"title":song["title"],"artist":song["artist"].as_str().unwrap_or("")}}}),
                )?;
                if data["failedPreviews"]
                    .as_array()
                    .is_some_and(|ids| ids.contains(&json!(id)))
                {
                    return Ok(json!({"removed":[]}));
                }
                let Some(resolved) = data["resolvedPreviews"][&id].as_str() else {
                    return Err("Pending recording".into());
                };
                if !songs(&data["playlists"]).iter().any(|p| {
                    p["id"] == cmd["id"]
                        && p["matchedIds"]
                            .as_array()
                            .is_some_and(|ids| ids.contains(&json!(resolved)))
                }) {
                    return Err("Pending recording".into());
                }
                id = resolved.into();
            }
            cmd["songIds"] = json!([id]);
        }
        "insert" => {
            let data = request("rest", "getPlaylist", "GET", json!({"id":cmd["id"]}))?;
            let pos = cmd["index"].as_u64().unwrap_or_default() as usize;
            if data["playlist"]["entry"][pos]["id"] == cmd["songId"] {
                return Ok(json!({}));
            }
        }
        "like" => {
            let item = &cmd["songs"][0];
            return core.library_command(json!({"op":if preview(item){"likePreview"}else{"save"},"kind":"songs","item":item}).to_string())
                .map(|s|parse(&s)).map_err(|e|e.to_string());
        }
        _ => {}
    }
    let result = core
        .playlist_command(cmd.to_string())
        .map(|s| parse(&s))
        .map_err(|e| e.to_string())?;
    if op(&cmd) == "create" && result["playlist"]["id"].as_str().is_none_or(str::is_empty) {
        return Err("Missing label".into());
    }
    Ok(result)
}

impl App {
    pub(super) fn label_handle(
        input: &relm4::Sender<Msg>,
        row: &impl IsA<gtk::Widget>,
        song: &Value,
        index: usize,
    ) -> gtk::Box {
        let handle = gtk::Box::new(gtk::Orientation::Horizontal, 0);
        handle.set_size_request(44, 44);
        // Only the title column grows. Otherwise the grip inherits the
        // icon's expansion and the cover shifts with each title's length.
        handle.set_hexpand(false);
        handle.set_cursor_from_name(Some("grab"));
        handle.set_tooltip_text(Some(&format!("Drag to reorder: {}", super::title(song))));
        let icon = gtk::Image::from_icon_name("list-drag-handle-symbolic");
        icon.set_hexpand(true);
        icon.add_css_class("dim");
        handle.append(&icon);
        let drag = gtk::DragSource::new();
        drag.set_actions(gdk::DragAction::MOVE);
        let payload =
            json!({"label":song["playlistId"],"from":index,"song":song["id"]}).to_string();
        drag.connect_prepare(move |_, _, _| {
            Some(gdk::ContentProvider::for_value(&payload.to_value()))
        });
        handle.add_controller(drag);
        let drop = gtk::DropTarget::new(String::static_type(), gdk::DragAction::MOVE);
        let tx = input.clone();
        let label = song["playlistId"].clone();
        let weak_row = row.upcast_ref::<gtk::Widget>().downgrade();
        drop.connect_drop(move |_, value, _, y| {
            let Ok(text) = value.get::<String>() else {
                return false;
            };
            let payload = parse(&text);
            let Some(from) = payload["from"].as_u64() else {
                return false;
            };
            if payload["label"] != label || !payload["song"].is_string() {
                return false;
            }
            let after = weak_row
                .upgrade()
                .is_some_and(|r| y > r.height() as f64 / 2.);
            let position = index + usize::from(after);
            let to = position - usize::from((from as usize) < position);
            if to != from as usize {
                tx.emit(Msg::LabelEdit(
                    json!({"op":"move","id":label,"songId":payload["song"],"from":from,"to":to}),
                ));
            }
            true
        });
        row.add_controller(drop);
        handle
    }
    pub(super) fn label_tracks(&self, id: &str) -> Vec<Value> {
        let mut rows = self
            .library
            .snapshot
            .as_ref()
            .map(|s| s.label_tracks(id))
            .unwrap_or_default();
        self.edits.overlay(id, &mut rows);
        rows
    }
    pub(super) fn enqueue_edit(&mut self, edit: Value) {
        let mut edit = edit;
        if op(&edit) == "labelRemove"
            && self
                .library
                .snapshot
                .as_ref()
                .is_some_and(|s| !self.edits.other_home(s, target(&edit), &edit["songs"][0]))
        {
            if let Some(new_home) =
                self.edits
                    .pending
                    .iter()
                    .rev()
                    .map(|e| &e.command)
                    .find(|cmd| {
                        op(cmd) == "labelAdd"
                            && target(cmd) != target(&edit)
                            && includes(cmd, &edit["songs"][0])
                    })
            {
                edit["needsHome"] = new_home["id"].clone();
            }
        }
        self.edits.push(edit);
        if !self.edits.save(&self.core) {
            self.error("Couldn’t save the edit on this device.");
        }
        self.library.invalidate(self.tick);
        self.library_updated();
        self.drain_edits();
    }
    pub(super) fn drain_edits(&mut self) {
        if self.edits.active.is_some() {
            return;
        }
        let Some(i) = self.edits.next(self.tick) else {
            return;
        };
        let edit = &mut self.edits.pending[i];
        edit.attempts = edit.attempts.saturating_add(1);
        let current = edit.clone();
        self.edits.active = Some(current.serial);
        self.edits.save(&self.core);
        let tx = self.input.clone();
        let core = self.core.clone();
        std::thread::spawn(move || {
            tx.emit(Msg::LabelDone(
                current.serial,
                execute(&core, current.command, current.attempts),
            ))
        });
    }
    pub(super) fn finish_edit(&mut self, id: u64, result: Result<Value, String>) {
        if self.edits.active != Some(id) {
            return;
        }
        self.edits.active = None;
        let Some(i) = self.edits.pending.iter().position(|e| e.serial == id) else {
            return;
        };
        let mut cmd = self.edits.pending[i].command.clone();
        match result {
            Err(message)
                if ![
                    "HTTP 400",
                    "HTTP 403",
                    "HTTP 404",
                    "HTTP 409",
                    "Invalid playlist position",
                    "Playlist changed",
                ]
                .iter()
                .any(|s| message.contains(s)) =>
            {
                let edit = &mut self.edits.pending[i];
                edit.due = self.tick + (1u64 << edit.attempts.saturating_sub(1).min(6)).min(60);
                self.drain_edits();
                return;
            }
            Err(_) => {
                self.edits.pending.remove(i);
                self.edits.reject(&cmd);
                self.error("This label changed on another device. Check your selections.");
            }
            Ok(reply) => {
                self.edits.pending.remove(i);
                match op(&cmd) {
                    "delete" => {
                        let deleted = &cmd["id"];
                        self.trail.retain(|visit| !visit.is_label(deleted));
                        self.forward.retain(|visit| !visit.is_label(deleted));
                        if self.context["kind"] == "playlists" && self.context["id"] == *deleted {
                            if self.trail.is_empty() {
                                self.navigate("Home".into(), Value::Null, false);
                            } else {
                                self.history(false);
                                self.forward.clear();
                            }
                        }
                    }
                    "create" => {
                        let id = reply["playlist"]["id"].as_str().unwrap_or("");
                        self.edits.materialize(target(&cmd), id);
                        for visit in self.trail.iter_mut().chain(&mut self.forward) {
                            visit.materialize_label(&cmd["id"], id);
                        }
                        if self.context["id"] == cmd["id"] {
                            self.context["id"] = json!(id);
                        }
                        cmd["id"] = json!(id);
                    }
                    "labelRemove" => {
                        self.edits.accepted.retain_mut(|add| {
                            if op(add) != "labelAdd" || target(add) != target(&cmd) {
                                return true;
                            }
                            if let Some(rows) = add["songs"].as_array_mut() {
                                rows.retain(|s| !includes(&cmd, s));
                                return !rows.is_empty();
                            }
                            false
                        });
                        if reply["removed"][0]["songId"].is_string() {
                            let restored = &reply["removed"][0]["songId"];
                            if restored != &cmd["songs"][0]["id"] {
                                let mut row = restored
                                    .as_str()
                                    .and_then(|id| self.library.snapshot.as_ref()?.track(id))
                                    .cloned()
                                    .unwrap_or_else(|| cmd["songs"][0].clone());
                                row["id"] = restored.clone();
                                if let Some(obj) = row.as_object_mut() {
                                    obj.remove("previewUrl");
                                }
                                cmd["songs"] = json!([row]);
                            }
                            let tx = self.input.clone();
                            let mut undo: Vec<_> = songs(&reply["removed"]).into_iter()
                                .filter(|pos| pos["songId"] == *restored && pos["index"].is_u64())
                                .map(|pos| json!({"op":"insert","id":cmd["id"],"songId":restored,"index":pos["index"],"songs":cmd["songs"]}))
                                .collect();
                            undo.sort_by_key(|cmd| cmd["index"].as_u64());
                            let toast = adw::Toast::builder()
                                .title("Removed from label")
                                .button_label("Undo")
                                .timeout(7)
                                .build();
                            toast.connect_button_clicked(move |_| {
                                tx.emit(Msg::UndoLabel(undo.clone()))
                            });
                            self.present_toast(toast);
                        }
                    }
                    "like" => self.refresh_now(true),
                    _ => {}
                }
                self.edits.accepted.push(cmd);
            }
        }
        self.edits.save(&self.core);
        self.library.invalidate(self.tick);
        self.library_updated();
        self.refresh_library();
        self.drain_edits();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn a_removed_or_deleted_label_cannot_bypass_last_home_confirmation() {
        let snapshot = Snapshot::new(json!({
            "revision":"fresh", "removed":[], "albums":[{"id":"album"}],
            "songs":[{"id":"x"},{"id":"y","albumId":"album"}],
            "labels":[{"id":"a","songIds":["x","x","y"]},{"id":"b","songIds":["x"]}],
            "listenLater":{"streamOnlyIds":[],"items":[],"videos":{}}
        }))
        .unwrap();
        let song = snapshot.track("x").unwrap();
        for op in ["labelRemove", "delete"] {
            let mut edits = Edits::default();
            assert!(edits.other_home(&snapshot, "a", song));
            edits.push(json!({"op":op, "id":"b", "songs":[song]}));
            assert!(!edits.other_home(&snapshot, "a", song));
            edits.accepted.push(edits.pending.remove(0).command);
            assert!(!edits.other_home(&snapshot, "a", song));
            edits.push(json!({"op":"labelAdd","id":"c","songs":[song]}));
            assert!(!edits.other_home(&snapshot, "a", song));
            assert!(edits.other_home(&snapshot, "a", &json!({"id":"y"})));
        }
    }
    #[test]
    fn only_a_never_dispatched_add_can_be_cancelled_locally() {
        let add = json!({"op":"labelAdd","id":"a","songs":[{"id":"yt:video"}]});
        let remove = json!({"op":"labelRemove","id":"a","songs":add["songs"]});
        let mut e = Edits::default();
        e.push(add.clone());
        e.push(remove.clone());
        assert!(e.pending.is_empty());
        e.push(add);
        e.pending[0].attempts = 1;
        let mut restored: Edits =
            serde_json::from_str(&serde_json::to_string(&e).unwrap()).unwrap();
        restored.push(remove);
        assert_eq!(restored.pending.len(), 2);
        assert!(!restored.contains(None, "a", &json!({"id":"yt:video"})));
    }
    #[test]
    fn delayed_preview_does_not_block_unrelated_labels() {
        let mut e = Edits::default();
        e.push(json!({"op":"labelRemove","id":"a","songs":[{"id":"yt:pending"}]}));
        e.pending[0].due = 8;
        e.push(json!({"op":"labelAdd","id":"a","songs":[{"id":"x"}]}));
        e.push(json!({"op":"labelAdd","id":"temp","songs":[{"id":"x"}]}));
        e.materialize("temp", "actual");
        assert_eq!(e.next(4), Some(1));
        assert_eq!(e.next(8), Some(0));
        assert!(e.contains(None, "actual", &json!({"id":"x"})));
    }
    #[test]
    fn moves_and_undo_preserve_positions_for_repeated_recordings() {
        let mut edits = Edits::default();
        let mut rows = vec![
            json!({"id":"x"}),
            json!({"id":"b"}),
            json!({"id":"x"}),
            json!({"id":"a"}),
        ];
        edits.push(json!({"op":"labelRemove","id":"list","songs":[{"id":"x"}]}));
        for index in [0, 2] {
            edits.push(json!({"op":"insert","id":"list","songs":[{"id":"x"}],"index":index}));
        }
        edits.push(json!({"op":"move","id":"list","from":3,"to":2,"songId":"a"}));
        edits.overlay("list", &mut rows);
        assert_eq!(
            rows.iter().map(target).collect::<Vec<_>>(),
            ["x", "b", "a", "x"]
        );
        for (index, song) in rows.iter().enumerate() {
            assert_eq!(song["playlistIndex"], index);
        }
    }
    #[test]
    fn rejected_add_does_not_erase_other_songs_or_labels() {
        let mut edits = Edits::default();
        let failed = json!({"op":"labelAdd","id":"a","songs":[{"id":"song"}]});
        for (op, label, song) in [
            ("like", "a", "song"),
            ("like", "b", "other"),
            ("labelRemove", "b", "other"),
            ("rename", "a", "other"),
        ] {
            edits.push(json!({"op":op,"id":label,"songs":[{"id":song}]}));
        }
        edits.push(json!({"op":"labelRemove","id":"c","needsHome":"a","songs":[{"id":"song"}]}));
        edits.reject(&failed);
        assert_eq!(edits.pending.len(), 3);
        assert!(edits
            .pending
            .iter()
            .all(|e| e.command["songs"][0]["id"] == "other"));
    }
}
