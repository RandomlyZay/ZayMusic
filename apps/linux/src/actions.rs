//! Every copy of a song uses the same menu, including the player and search.
use super::picker::Selection;
use super::{adw, gtk, json, parse, songs, tags, title, ui, App, Msg, Value};
use adw::prelude::*;

pub(super) type Menu = Vec<Vec<(String, String)>>;
fn option(text: &str, op: &str) -> (String, String) {
    (text.into(), op.into())
}

pub(super) fn confirm(
    parent: &impl IsA<gtk::Widget>,
    heading: &str,
    detail: &str,
    verb: &str,
    action: impl Fn() + 'static,
) {
    let dialog = adw::AlertDialog::new(Some(heading), Some(detail));
    dialog.add_responses(&[("cancel", "Cancel"), ("confirm", verb)]);
    dialog.set_close_response("cancel");
    dialog.set_response_appearance("confirm", adw::ResponseAppearance::Destructive);
    dialog.connect_response(None, move |_, response| {
        if response == "confirm" {
            action();
        }
    });
    dialog.present(Some(parent));
}

pub(super) fn item_menu(
    input: &relm4::Sender<Msg>,
    item: &Value,
    sections: &Menu,
) -> gtk::MenuButton {
    let target = item.clone();
    let tx = input.clone();
    let menu = ui::action_menu(sections, "musicitem", move |op| {
        tx.emit(Msg::Action(target.clone(), op))
    });
    menu.set_tooltip_text(Some(&format!("Options for {}", title(item))));
    menu.set_direction(gtk::ArrowType::Left);
    menu
}

impl App {
    pub(super) fn item_menu(&self, item: &Value, sections: &Menu) -> gtk::MenuButton {
        item_menu(&self.input, item, sections)
    }
    pub(super) fn collection_menu(&self, row: &Value, kind: &str) -> Menu {
        let mut options = vec![];
        let mut manage = vec![];
        let mut shuffle = vec![];
        match kind {
            "playlists" => {
                options.push(option("Shuffle play", "playContext"));
                if row["readonly"] != true {
                    manage.push(option("Rename label", "rename"));
                    manage.push(option("Delete label", "deleteLabel"));
                }
            }
            "albums" | "newAlbums" => {
                options.push(option("Play album", "playContext"));
                options.push(option("Shuffle", "shuffleCollection"));
                let saved = self.is_saved_album(row);
                manage.push(if saved {
                    option("Remove from library", "unsaveAlbum")
                } else {
                    option("Save album", "saveAlbum")
                });
            }
            "artists" => {
                options.push(option("Play artist", "playContext"));
                manage.push(
                    if ui::present(&row["starred"])
                        || self.library.snapshot.as_ref().is_some_and(|s| {
                            s.data["artists"]
                                .as_array()
                                .into_iter()
                                .flatten()
                                .any(|a| a["id"] == row["id"])
                        })
                    {
                        option("Unfollow", "unfollow")
                    } else {
                        option("Follow", "follow")
                    },
                );
            }
            "liked" => options.push(option("Shuffle play", "playContext")),
            _ => {}
        }
        if !options.is_empty() && row["songCount"] != 0 {
            options.push(option("Play next", "nextCollection"));
            options.push(option("Add to queue", "queueCollection"));
            if matches!(kind, "playlists" | "liked") {
                options.push(option("Shuffle into queue", "mixCollection"));
            }
            shuffle.push(option("A few new songs", "fewCollection"));
            shuffle.push(option("Lots of new songs", "lotsCollection"));
            if matches!(kind, "playlists" | "albums" | "newAlbums") {
                manage.insert(0, option("Label all songs", "labelCollection"));
            }
        } else if row["songCount"] == 0 {
            options.clear();
        }
        [options, shuffle, manage]
            .into_iter()
            .filter(|s| !s.is_empty())
            .collect()
    }
    pub(super) fn is_saved_album(&self, row: &Value) -> bool {
        ui::present(&row["starred"])
            || self.library.snapshot.as_ref().is_some_and(|s| {
                s.data["albums"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .any(|a| a["id"] == row["id"])
            })
    }
    pub(super) fn song_menu(&self, row: &Value) -> Menu {
        let mut menu = vec![vec![
            option("Play next", "playNext"),
            option("Add to queue", "playLast"),
            option("Start Radio", "songRadio"),
        ]];
        let mut library = vec![
            option("Edit labels", "labels"),
            option(if self.is_liked(row) { "Unlike" } else { "Like" }, "like"),
        ];
        if let Some(snapshot) = &self.library.snapshot {
            if snapshot.in_inbox(row) {
                library.push(option("Remove from Listen Later", "laterRemove"));
            } else if snapshot.can_add_later(row) {
                library.push(option("Listen Later", "laterAdd"));
            }
        }
        menu.push(library);
        let mut links = vec![];
        if ui::artist_link(row).is_some() {
            links.push(option("Go to artist", "artist"));
        }
        if ui::album_link(row).is_some() {
            links.push(option("Go to album", "album"));
        }
        if !links.is_empty() {
            menu.push(links);
        }
        if ui::is_library_song(row) {
            menu.push(vec![option("Edit tags", "tags")]);
        }
        if row["playlistId"].is_string()
            && self.context["kind"] == "playlists"
            && row["playlistId"] == self.context["id"]
            && self.context["readonly"] != true
        {
            let mut edit = vec![];
            if let Some(index) = row["playlistIndex"]
                .as_u64()
                .filter(|_| self.find.is_empty() && self.sort.is_empty())
            {
                if index > 0 {
                    edit.push(option("Move up", "moveUp"));
                }
                if (index as usize) + 1 < self.rows.len() {
                    edit.push(option("Move down", "moveDown"));
                }
            }
            edit.push(option("Remove from label", "removeLabel"));
            menu.push(edit);
        }
        menu
    }
    pub(super) fn is_liked(&self, song: &Value) -> bool {
        let saved = self.library.saved(song).unwrap_or(song);
        let id = saved["id"].as_str().unwrap_or("");
        self.library
            .likes
            .get(id)
            .copied()
            .unwrap_or_else(|| ui::present(&saved["starred"]))
    }
    pub(super) fn action(&mut self, item: Value, op: &str) {
        let item = if item.is_null() && op != "newLabel" {
            self.current.clone()
        } else {
            item
        };
        let tx = self.input.clone();
        if matches!(op, "album" | "artist") {
            if let Some(dialog) = &self.queue_dialog {
                dialog.close();
            }
        }
        match op {
            "newLabel" => self.name_label(None, vec![], false),
            "rename" => self.name_label(Some(item), vec![], false),
            "deleteLabel" => {
                let name = title(&item);
                confirm(&self.window,&format!("Delete “{name}”?"),"Songs with no other label or saved album leave your library. The server keeps them for seven days.","Delete",move||{
                    tx.emit(Msg::LabelEdit(json!({"op":"delete","id":item["id"]})));
                });
            }
            "removeLabel" => {
                let cmd = json!({"op":"labelRemove","id":item["playlistId"],"songs":[item]});
                let label = item["playlistId"].as_str().unwrap_or_default();
                if !self.library.offline
                    && self
                        .library
                        .snapshot
                        .as_ref()
                        .is_some_and(|s| self.edits.other_home(s, label, &item))
                {
                    self.enqueue_edit(cmd);
                } else {
                    let detail = super::picker::removal_detail(&item, &self.header);
                    confirm(
                        &self.window,
                        "Remove this song from your library?",
                        &detail,
                        "Remove",
                        move || tx.emit(Msg::LabelEdit(cmd.clone())),
                    );
                }
            }
            "moveUp" | "moveDown" => {
                let Some(from) = item["playlistIndex"].as_u64() else {
                    return;
                };
                let to = if op == "moveUp" {
                    from.saturating_sub(1)
                } else {
                    from + 1
                };
                self.enqueue_edit(json!({"op":"move","id":item["playlistId"],"from":from,"to":to,"songId":item["id"]}));
            }
            "follow" | "unfollow" => self.library_command(
                json!({"op":if op=="follow"{"save"}else{"unsave"},"kind":"artists","item":item}),
            ),
            "saveAlbum" => {
                let acquire = item["kind"] == "newAlbums" || item["browseKind"] == "newAlbums";
                self.library_command(json!({"op":if acquire{"acquireAlbum"}else{"save"},"kind":"albums","item":item}));
            }
            "unsaveAlbum" => confirm(
                &self.window,
                "Remove this album?",
                "Songs without a label leave your library. The server keeps them for seven days.",
                "Remove",
                move || {
                    tx.emit(Msg::LibraryCommand(
                        json!({"op":"unsave","kind":"albums","item":item}),
                    ))
                },
            ),
            "like" => {
                let liked = self.is_liked(&item);
                if let Some(song) = self
                    .library
                    .saved(&item)
                    .cloned()
                    .or_else(|| liked.then(|| item.clone()))
                {
                    self.library_command(
                        json!({"op":if liked{"unsave"}else{"save"},"kind":"songs","item":song}),
                    );
                } else {
                    self.pick_labels(vec![item], Selection::FileAndLike);
                }
            }
            "laterAdd" | "laterRemove" => self
                .library_command(json!({"op":"listenLater","item":item,"included":op=="laterAdd"})),
            "suggestion" => {
                if let Some(text) = item["query"].as_str() {
                    self.search_for(text.into(), true);
                }
            }
            "labels" => self.pick_labels(vec![item], Selection::Song),
            "album" => {
                if let Some(album) = ui::album_link(&item) {
                    self.open("albums".into(), album);
                }
            }
            "artist" => {
                if let Some(artist) = ui::artist_link(&item) {
                    self.open("artists".into(), artist);
                }
            }
            "tags" => tags::show(self.core.clone(), tx, item, &self.window),
            "songRadio" => self.song_radio(item),
            "playContext" => self.play_shortcut(item),
            "nextCollection" | "queueCollection" | "mixCollection" | "labelCollection"
            | "fewCollection" | "lotsCollection" | "shuffleCollection" => {
                self.load_collection_action(item, op)
            }
            "playNext" | "playLast" | "queueAll" | "nextAll" | "mixAll" => {
                let (rows, context) = if op.ends_with("All") {
                    let rows = self
                        .rows
                        .iter()
                        .filter(|row| ui::is_song(row))
                        .cloned()
                        .collect();
                    (rows, self.play_context())
                } else {
                    (vec![item], Value::Null)
                };
                let op = match op {
                    "playNext" | "nextAll" => "playNext",
                    "mixAll" => "shuffleIn",
                    _ => "playLast",
                };
                self.enqueue_tracks(rows, op, context);
            }
            "editOrder" => self.edit_order(true),
            "select" => tx.emit(Msg::Select(true)),
            "allLabels" => self.pick_labels(
                self.rows
                    .iter()
                    .filter(|s| ui::is_song(s))
                    .cloned()
                    .collect(),
                Selection::Collection,
            ),
            "fresh" | "dense" => tx.emit(Msg::ShuffleList(
                if op == "fresh" { "sparse" } else { "dense" }.into(),
            )),
            _ => {}
        }
    }
    /// `op` is playNext, playLast or shuffleIn (mixed in with everything in
    /// Next in queue). A label or Liked Songs `context` makes the core add the
    /// songs shuffled, the way they play.
    fn enqueue_tracks(&mut self, rows: Vec<Value>, op: &str, context: Value) {
        if rows.is_empty() {
            self.toast("There are no songs to add.");
        } else if self.current_id.is_empty() {
            if zay_core::queue::shuffles_by_default(&context) {
                self.start_request(
                    json!({"op":"shuffle","density":"off","songs":rows,"context":context}),
                );
            } else {
                self.play_rows(rows, 0, context);
            }
        } else {
            let n = rows.len();
            self.queue_command(json!({"op":op,"songs":rows,"context":context}));
            let message = match op {
                "playNext" => "Playing next",
                "shuffleIn" => "Shuffled into queue",
                _ => "Added to queue",
            };
            if n > 1 {
                self.toast(&format!("{message} · {}", ui::count(n, "song")));
            } else {
                self.toast(message);
            }
        }
    }
    fn load_collection_action(&mut self, mut item: Value, op: &str) {
        if !item["id"].is_string() {
            item["id"] = item["browseId"].clone();
        }
        let id = item["id"].as_str().unwrap_or_default().to_owned();
        let kind = item["kind"].as_str().unwrap_or_default().to_owned();
        let local = match kind.as_str() {
            "playlists" => Some(self.label_tracks(&id)),
            "liked" => self.library.snapshot.as_ref().map(|s| s.liked()),
            _ => None,
        };
        let request = self.play_request;
        if let Some(rows) = local {
            self.use_collection(item, op, rows, request);
            return;
        }
        // Fetching a whole record or discography must leave the current
        // destination (and its scroll position) untouched.
        let tx = self.input.clone();
        let core = self.core.clone();
        let op = op.to_string();
        std::thread::spawn(move || {
            let result = if kind == "artists" {
                core.artist_songs(id).map(|text| songs(&parse(&text)))
            } else {
                core.open_collection(kind, id)
                    .map(|text| songs(&parse(&text)["rows"]))
            };
            match result {
                Ok(rows) => tx.emit(Msg::UseCollection(item, op, rows, request)),
                Err(_) => tx.emit(Msg::Error(
                    "Couldn’t load this collection. Try again.".into(),
                )),
            }
        });
    }
    pub(super) fn use_collection(
        &mut self,
        item: Value,
        op: &str,
        mut rows: Vec<Value>,
        request: u64,
    ) {
        rows.retain(ui::is_song);
        if rows.is_empty() {
            self.toast("This collection has no songs.");
            return;
        }
        match op {
            "nextCollection" => self.enqueue_tracks(rows, "playNext", item),
            "queueCollection" => self.enqueue_tracks(rows, "playLast", item),
            "mixCollection" => self.enqueue_tracks(rows, "shuffleIn", item),
            "labelCollection" => self.pick_labels(rows, Selection::Collection),
            _ if request == self.play_request => {
                let density = match op {
                    "fewCollection" => "sparse",
                    "lotsCollection" => "dense",
                    _ => "off",
                };
                self.start_request(
                    json!({"op":"shuffle","density":density,"songs":rows,"context":item}),
                );
            }
            _ => {}
        }
    }
    pub(super) fn library_command(&mut self, command: Value) {
        let key = format!("{}:{}", command["kind"], command["item"]["id"]);
        if !self.writes.insert(key.clone()) {
            return;
        }
        let tx = self.input.clone();
        let core = self.core.clone();
        std::thread::spawn(move || {
            let result = if command["op"] == "listenLater" {
                core.api(
                    "fetch".into(),
                    "library/listen-later".into(),
                    "POST".into(),
                    json!({"song":command["item"],"included":command["included"]}).to_string(),
                )
            } else {
                core.library_command(command.to_string())
            };
            tx.emit(Msg::WriteFinished(key));
            match result {
                Ok(text) => tx.emit(Msg::LibraryDone(command, parse(&text))),
                Err(_) => tx.emit(Msg::Error(
                    match command["op"].as_str() {
                        Some("listenLater") => "Couldn’t update Listen Later. Try again.",
                        _ => "Couldn’t update your library. Try again.",
                    }
                    .into(),
                )),
            }
        });
    }
    pub(super) fn library_done(&mut self, command: Value, result: Value) {
        let item = &command["item"];
        match command["op"].as_str() {
            Some("listenLater") => {
                self.toast(if command["included"] == true {
                    "Added to Listen Later"
                } else {
                    "Removed from Listen Later"
                });
            }
            Some("editTags") => self.toast("Tags updated"),
            Some("acquireAlbum") => {
                if result["failed"].as_u64().unwrap_or(0) > 0 {
                    self.error("Some songs couldn’t be saved. Try saving the album again.");
                } else {
                    self.toast("Saving album to your library");
                }
            }
            Some("save" | "unsave") => {
                let saved = command["op"] == "save";
                let message = match (command["kind"].as_str(), saved) {
                    (Some("artists"), true) => "Following artist",
                    (Some("artists"), false) => "Unfollowed artist",
                    (Some("albums"), true) => "Saved album",
                    (Some("albums"), false) => "Removed album",
                    (_, true) => "Added to Liked Songs",
                    (_, false) => "Removed from Liked Songs",
                };
                if command["kind"] == "albums" && !saved {
                    let undo = adw::Toast::builder()
                        .title(message)
                        .button_label("Undo")
                        .timeout(7)
                        .build();
                    let tx = self.input.clone();
                    let item = item.clone();
                    undo.connect_button_clicked(move |_| {
                        tx.emit(Msg::LibraryCommand(json!({
                            "op":"save","kind":"albums","item":item
                        })))
                    });
                    self.present_toast(undo);
                } else {
                    self.toast(message);
                }
                if command["kind"] == "songs" {
                    if let Some(id) = item["id"].as_str() {
                        self.library.likes.insert(id.into(), saved);
                    }
                    for row in self
                        .source_rows
                        .iter_mut()
                        .filter(|row| row["id"] == item["id"])
                    {
                        row["starred"] = if saved { json!("saved") } else { Value::Null };
                    }
                }
            }
            _ => {}
        }
        self.library.invalidate(self.tick);
        self.refresh_library();
        self.refresh_now(true);
        if self.page == "Search" {
            self.filter_rows();
            self.render(true);
        } else if self.page != "Now Playing" {
            self.reload();
        }
    }
}
