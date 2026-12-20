//! Stock Adwaita form over the core's `editTags`, with candidates from `metadata_lookup`.
//! Validation and partial edits follow the iPhone tag editor and zayfetch's tag limits.
use super::{parse, songs, Msg};
use relm4::{
    adw::{self, prelude::*},
    gtk::{self, glib},
    Sender,
};
use serde_json::{json, Map, Value};
use std::{
    cell::{Cell, RefCell},
    rc::Rc,
    sync::Arc,
};
use zay_core::NativeCore;

const TEXT_TAGS: [(&str, &str, usize); 4] = [
    ("title", "Title", 512),
    ("artist", "Artist", 512),
    ("album", "Album", 512),
    ("genre", "Genre", 256),
];

#[derive(Clone, Debug, Default, PartialEq, Eq)]
struct TagDraft {
    title: String,
    artist: String,
    album: String,
    genre: String,
    track: String,
    year: String,
}

/// Editable text as the form shows it: strings only, trimmed like the server.
fn tag_text(value: &Value) -> String {
    value.as_str().unwrap_or("").trim().to_owned()
}

/// A positive whole number as text; unset, zero and junk all read as blank.
fn tag_number_text(value: &Value) -> String {
    let number = match value {
        Value::Number(number) => number
            .as_u64()
            .or_else(|| number.as_i64().filter(|n| *n > 0).map(|n| n as u64)),
        Value::String(text) => {
            let trimmed = text.trim();
            if !trimmed.is_empty() && trimmed.bytes().all(|b| b.is_ascii_digit()) {
                trimmed.parse::<u64>().ok()
            } else {
                None
            }
        }
        _ => None,
    };
    number
        .filter(|n| *n > 0)
        .map(|n| n.to_string())
        .unwrap_or_default()
}

fn tag_draft(song: &Value) -> TagDraft {
    TagDraft {
        title: tag_text(&song["title"]),
        artist: tag_text(&song["artist"]),
        album: tag_text(&song["album"]),
        genre: tag_text(&song["genre"]),
        track: tag_number_text(&song["track"]),
        year: tag_number_text(&song["year"]),
    }
}

/// Only ASCII digits that the server accepts as a whole number.
fn tag_digits(text: &str) -> Option<u64> {
    let trimmed = text.trim();
    if trimmed.is_empty() || !trimmed.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    trimmed.parse::<u64>().ok()
}

/// Blank clears the year. Anything else must be a year the server accepts (1000–9999).
fn year_problem(text: &str) -> Option<String> {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return None;
    }
    match tag_digits(trimmed) {
        Some(value) if (1000..=9999).contains(&value) => None,
        _ => Some("Enter a year like 2019".into()),
    }
}

/// Blank clears the track number. Anything else must be 1–999; zero is not "clear" here.
fn track_problem(text: &str) -> Option<String> {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return None;
    }
    match tag_digits(trimmed) {
        None => Some("Enter a track number like 3".into()),
        Some(value) if !(1..=999).contains(&value) => {
            Some("Enter a track number from 1 to 999".into())
        }
        Some(_) => None,
    }
}

fn text_limit(key: &str) -> Option<usize> {
    TEXT_TAGS
        .iter()
        .find_map(|(field, _, limit)| (*field == key).then_some(*limit))
}

fn field_label(key: &str) -> &'static str {
    TEXT_TAGS
        .iter()
        .find_map(|(field, label, _)| (*field == key).then_some(*label))
        .unwrap_or("Field")
}

fn text_problem(key: &str, text: &str) -> Option<String> {
    let trimmed = text.trim();
    if key == "title" && trimmed.is_empty() {
        return Some("A title is required.".into());
    }
    if trimmed
        .chars()
        .any(|c| matches!(c, '\u{0}'..='\u{1f}' | '\u{7f}'))
    {
        return Some(format!("{} contains control characters.", field_label(key)));
    }
    if let Some(limit) = text_limit(key) {
        if trimmed.chars().count() > limit {
            return Some(format!("{} is too long.", field_label(key)));
        }
    }
    None
}

impl TagDraft {
    /// Trimming is applied on save, so " Dawn " and "Dawn" are the same tag.
    fn normalized(&self) -> TagDraft {
        TagDraft {
            title: self.title.trim().to_owned(),
            artist: self.artist.trim().to_owned(),
            album: self.album.trim().to_owned(),
            genre: self.genre.trim().to_owned(),
            track: self.track.trim().to_owned(),
            year: self.year.trim().to_owned(),
        }
    }

    fn is_changed(&self, original: &TagDraft) -> bool {
        self.normalized() != original.normalized()
    }
}

/// Inline problems for the fields the user actually edited, so an old odd value they
/// left alone neither worries them nor blocks saving another field.
#[derive(Debug, Default, PartialEq, Eq)]
struct TagProblems {
    title: Option<String>,
    artist: Option<String>,
    album: Option<String>,
    genre: Option<String>,
    track: Option<String>,
    year: Option<String>,
}

impl TagProblems {
    fn is_empty(&self) -> bool {
        self.title.is_none()
            && self.artist.is_none()
            && self.album.is_none()
            && self.genre.is_none()
            && self.track.is_none()
            && self.year.is_none()
    }

    fn details_message(&self) -> Option<String> {
        let messages: Vec<&str> = [&self.title, &self.artist, &self.album, &self.genre]
            .into_iter()
            .flatten()
            .map(String::as_str)
            .collect();
        if messages.is_empty() {
            None
        } else {
            Some(messages.join(" "))
        }
    }

    fn field(&self, key: &str) -> Option<&str> {
        match key {
            "title" => self.title.as_deref(),
            "artist" => self.artist.as_deref(),
            "album" => self.album.as_deref(),
            "genre" => self.genre.as_deref(),
            "track" => self.track.as_deref(),
            "year" => self.year.as_deref(),
            _ => None,
        }
    }
}

fn tag_problems(original: &TagDraft, draft: &TagDraft) -> TagProblems {
    let before = original.normalized();
    let after = draft.normalized();
    let mut problems = TagProblems::default();
    if before.title != after.title {
        problems.title = text_problem("title", &after.title);
    }
    if before.artist != after.artist {
        problems.artist = text_problem("artist", &after.artist);
    }
    if before.album != after.album {
        problems.album = text_problem("album", &after.album);
    }
    if before.genre != after.genre {
        problems.genre = text_problem("genre", &after.genre);
    }
    if before.track != after.track {
        problems.track = track_problem(&after.track);
    }
    if before.year != after.year {
        problems.year = year_problem(&after.year);
    }
    problems
}

fn number_edit(text: &str) -> Value {
    tag_digits(text)
        .filter(|n| *n > 0)
        .map(Value::from)
        .unwrap_or(Value::Null)
}

/// Only the fields the user changed. A row that arrived without a tag never clears it by
/// accident, and a field they blanked is sent as an empty value, which clears it.
fn tag_edit_changes(original: &TagDraft, draft: &TagDraft) -> Map<String, Value> {
    let before = original.normalized();
    let after = draft.normalized();
    let mut edits = Map::new();
    for (key, old, new) in [
        ("title", &before.title, &after.title),
        ("artist", &before.artist, &after.artist),
        ("album", &before.album, &after.album),
        ("genre", &before.genre, &after.genre),
    ] {
        if old != new {
            edits.insert(key.into(), json!(new));
        }
    }
    if before.track != after.track {
        edits.insert("track".into(), number_edit(&after.track));
    }
    if before.year != after.year {
        edits.insert("year".into(), number_edit(&after.year));
    }
    edits
}

/// Save is enabled only when something changed and every changed field is valid.
fn can_save(original: &TagDraft, draft: &TagDraft) -> bool {
    !tag_edit_changes(original, draft).is_empty() && tag_problems(original, draft).is_empty()
}

fn read_draft(fields: &[(&str, adw::EntryRow)]) -> TagDraft {
    let mut draft = TagDraft::default();
    for (key, row) in fields {
        let text = row.text().to_string();
        match *key {
            "title" => draft.title = text,
            "artist" => draft.artist = text,
            "album" => draft.album = text,
            "genre" => draft.genre = text,
            "track" => draft.track = text,
            "year" => draft.year = text,
            _ => {}
        }
    }
    draft
}

fn error_label() -> gtk::Label {
    let label = gtk::Label::new(None);
    label.add_css_class("error");
    label.set_wrap(true);
    label.set_wrap_mode(gtk::pango::WrapMode::WordChar);
    label.set_xalign(0.);
    label.set_hexpand(true);
    label.set_halign(gtk::Align::Fill);
    label.set_margin_start(12);
    label.set_margin_end(12);
    label.set_margin_bottom(4);
    label.set_visible(false);
    label
}

fn set_message(label: &gtk::Label, message: Option<&str>) {
    match message.filter(|text| !text.is_empty()) {
        Some(text) => {
            label.set_label(text);
            label.set_visible(true);
        }
        None => label.set_visible(false),
    }
}

fn set_field_error(row: &adw::EntryRow, helper: &gtk::Label, invalid: bool) {
    let row = row.upcast_ref::<gtk::Widget>();
    if invalid {
        row.add_css_class("error");
        row.update_state(&[gtk::accessible::State::Invalid(
            gtk::AccessibleInvalidState::True,
        )]);
        row.update_relation(&[gtk::accessible::Relation::ErrorMessage(&[
            helper.upcast_ref()
        ])]);
    } else {
        row.remove_css_class("error");
        row.update_state(&[gtk::accessible::State::Invalid(
            gtk::AccessibleInvalidState::False,
        )]);
        row.update_relation(&[gtk::accessible::Relation::ErrorMessage(&[])]);
    }
}

fn save_alert() -> gtk::Box {
    let alert = gtk::Box::new(gtk::Orientation::Horizontal, 10);
    alert.add_css_class("card");
    alert.set_margin_top(12);
    alert.set_margin_start(12);
    alert.set_margin_end(12);
    alert.set_visible(false);
    let icon = gtk::Image::from_icon_name("dialog-error-symbolic");
    icon.add_css_class("error");
    icon.set_valign(gtk::Align::Center);
    icon.set_margin_start(14);
    let label = gtk::Label::new(Some(
        "Couldn’t save tags. Check your connection and try again.",
    ));
    label.add_css_class("error");
    label.set_wrap(true);
    label.set_wrap_mode(gtk::pango::WrapMode::WordChar);
    label.set_xalign(0.);
    label.set_hexpand(true);
    label.set_halign(gtk::Align::Fill);
    label.set_margin_top(12);
    label.set_margin_bottom(12);
    label.set_margin_end(14);
    label.set_accessible_role(gtk::AccessibleRole::Alert);
    alert.append(&icon);
    alert.append(&label);
    alert
}

fn positive_number(value: &Value) -> Option<u64> {
    value
        .as_u64()
        .or_else(|| value.as_i64().filter(|n| *n > 0).map(|n| n as u64))
        .filter(|n| *n > 0)
}

#[derive(Default)]
struct SearchState {
    generation: u64,
    searching: bool,
    query: String,
}

pub fn show(core: Arc<NativeCore>, tx: Sender<Msg>, song: Value, window: &adw::ApplicationWindow) {
    let original = tag_draft(&song);
    let dialog = adw::Dialog::builder()
        .title("Edit tags")
        .content_width(520)
        .content_height(690)
        .build();
    let header = adw::HeaderBar::new();
    header.set_show_end_title_buttons(false);
    let cancel = gtk::Button::with_label("Cancel");
    let save = gtk::Button::with_label("Save");
    save.add_css_class("suggested-action");
    save.add_css_class("tag-save");
    save.set_sensitive(false);
    header.pack_start(&cancel);
    header.pack_end(&save);
    let page = gtk::ScrolledWindow::builder()
        .hscrollbar_policy(gtk::PolicyType::Never)
        .overlay_scrolling(false)
        .vexpand(true)
        .build();
    let content = gtk::Box::new(gtk::Orientation::Vertical, 24);
    content.set_margin_top(24);
    content.set_margin_bottom(24);
    content.set_margin_start(12);
    content.set_margin_end(12);
    content.set_halign(gtk::Align::Fill);
    content.set_hexpand(true);
    let clamp = adw::Clamp::builder()
        .maximum_size(600)
        .tightening_threshold(400)
        .child(&content)
        .build();
    page.set_child(Some(&clamp));
    let details = adw::PreferencesGroup::builder().title("Song").build();
    let numbers = adw::PreferencesGroup::new();
    let fields: Vec<(&str, adw::EntryRow)> = [
        ("title", "Title"),
        ("artist", "Artist"),
        ("album", "Album"),
        ("genre", "Genre"),
        ("track", "Track number"),
        ("year", "Year"),
    ]
    .into_iter()
    .map(|(key, title)| {
        let text = match key {
            "title" => original.title.clone(),
            "artist" => original.artist.clone(),
            "album" => original.album.clone(),
            "genre" => original.genre.clone(),
            "track" => original.track.clone(),
            "year" => original.year.clone(),
            _ => String::new(),
        };
        let row = adw::EntryRow::builder().title(title).text(text).build();
        if ["track", "year"].contains(&key) {
            row.set_input_purpose(gtk::InputPurpose::Digits);
            numbers.add(&row);
        } else {
            details.add(&row);
        }
        (key, row)
    })
    .collect();
    let details_error = error_label();
    let track_error = error_label();
    let year_error = error_label();
    let number_hint = gtk::Label::new(Some("Leave track number or year blank to clear it."));
    number_hint.add_css_class("dim");
    number_hint.set_xalign(0.);
    number_hint.set_margin_start(12);
    number_hint.set_margin_end(12);
    number_hint.set_margin_bottom(4);
    number_hint.set_wrap(true);
    let details_block = gtk::Box::new(gtk::Orientation::Vertical, 6);
    details_block.append(&details);
    details_block.append(&details_error);
    content.append(&details_block);
    let numbers_block = gtk::Box::new(gtk::Orientation::Vertical, 6);
    numbers_block.append(&numbers);
    numbers_block.append(&number_hint);
    numbers_block.append(&track_error);
    numbers_block.append(&year_error);
    content.append(&numbers_block);
    let lookup_group = adw::PreferencesGroup::builder()
        .title("Find metadata")
        .description("Choose a match to fill the form, then review and save.")
        .build();
    let lookup = adw::EntryRow::builder()
        .title("Artist and title")
        .text(
            [original.artist.as_str(), original.title.as_str()]
                .into_iter()
                .filter(|s| !s.is_empty())
                .collect::<Vec<_>>()
                .join(" "),
        )
        .build();
    let spinner = gtk::Spinner::new();
    spinner.set_spinning(false);
    spinner.set_visible(false);
    let find = gtk::Button::from_icon_name("system-search-symbolic");
    find.set_tooltip_text(Some("Find"));
    find.update_property(&[gtk::accessible::Property::Label("Find metadata")]);
    find.set_valign(gtk::Align::Center);
    find.add_css_class("flat");
    find.set_sensitive(!lookup.text().trim().is_empty());
    lookup.add_suffix(&spinner);
    lookup.add_suffix(&find);
    lookup_group.add(&lookup);
    let message = gtk::Label::new(None);
    message.add_css_class("dim");
    message.set_xalign(0.);
    message.set_wrap(true);
    message.set_visible(false);
    message.set_margin_top(8);
    lookup_group.add(&message);
    let results = gtk::ListBox::new();
    results.add_css_class("boxed-list");
    results.set_selection_mode(gtk::SelectionMode::None);
    results.set_margin_top(8);
    results.set_visible(false);
    lookup_group.add(&results);
    content.append(&lookup_group);
    let alert = save_alert();
    let body = gtk::Box::new(gtk::Orientation::Vertical, 0);
    body.append(&alert);
    body.append(&page);
    let toolbar = adw::ToolbarView::new();
    toolbar.add_top_bar(&header);
    toolbar.set_content(Some(&body));
    dialog.set_child(Some(&toolbar));
    let fields = Rc::new(fields);

    let saving = Rc::new(Cell::new(false));
    let closed = Rc::new(Cell::new(false));
    let confirming = Rc::new(Cell::new(false));
    let refresh: Rc<dyn Fn()> = {
        let fields = Rc::downgrade(&fields);
        let original = original.clone();
        let details_error = details_error.clone();
        let track_error = track_error.clone();
        let year_error = year_error.clone();
        let save = save.downgrade();
        let dialog = dialog.downgrade();
        let saving = saving.clone();
        Rc::new(move || {
            let (Some(fields), Some(save), Some(dialog)) =
                (fields.upgrade(), save.upgrade(), dialog.upgrade())
            else {
                return;
            };
            let draft = read_draft(&fields);
            let problems = tag_problems(&original, &draft);
            set_message(&details_error, problems.details_message().as_deref());
            number_hint.set_visible(problems.track.is_none() && problems.year.is_none());
            set_message(&track_error, problems.track.as_deref());
            set_message(&year_error, problems.year.as_deref());
            for (key, row) in fields.iter() {
                let helper = match *key {
                    "track" => &track_error,
                    "year" => &year_error,
                    _ => &details_error,
                };
                set_field_error(row, helper, problems.field(key).is_some());
            }
            let ready = !saving.get() && can_save(&original, &draft);
            save.set_sensitive(ready);
            let dirty = draft.is_changed(&original);
            dialog.set_can_close(!dirty && !saving.get());
        })
    };
    for (_, row) in fields.iter() {
        let refresh = refresh.clone();
        row.connect_changed(move |_| refresh());
    }
    refresh();

    let candidates: Rc<RefCell<Vec<Value>>> = Default::default();
    {
        let fields = fields.clone();
        let candidates = candidates.clone();
        let refresh = refresh.clone();
        results.connect_row_activated(move |_, row| {
            let Some(candidate) = candidates.borrow().get(row.index() as usize).cloned() else {
                return;
            };
            for (key, entry) in fields.iter() {
                let value = if ["track", "year"].contains(key) {
                    positive_number(&candidate[*key]).map(|n| n.to_string())
                } else {
                    candidate[*key]
                        .as_str()
                        .filter(|text| !text.is_empty())
                        .map(str::to_owned)
                };
                if let Some(text) = value {
                    entry.set_text(&text);
                }
            }
            refresh();
        });
    }

    let search_state = Rc::new(RefCell::new(SearchState::default()));
    {
        let find = find.clone();
        let spinner = spinner.downgrade();
        let search_state = search_state.clone();
        lookup.connect_changed(move |row| {
            let query = row.text().trim().to_owned();
            let invalidated = {
                let mut state = search_state.borrow_mut();
                if state.searching && state.query != query {
                    state.generation = state.generation.wrapping_add(1);
                    state.searching = false;
                    true
                } else {
                    false
                }
            };
            if invalidated {
                if let Some(spinner) = spinner.upgrade() {
                    spinner.set_spinning(false);
                    spinner.set_visible(false);
                }
                find.set_visible(true);
            }
            if !search_state.borrow().searching {
                find.set_sensitive(!query.is_empty());
            }
        });
    }
    let search = {
        let core = core.clone();
        let lookup = lookup.downgrade();
        let results = results.clone();
        let message = message.clone();
        let find = find.downgrade();
        let spinner = spinner.clone();
        let search_state = search_state.clone();
        let closed = closed.clone();
        let candidates = candidates.clone();
        move || {
            if closed.get() {
                return;
            }
            let (Some(lookup), Some(find)) = (lookup.upgrade(), find.upgrade()) else {
                return;
            };
            let query = lookup.text().trim().to_owned();
            if query.is_empty() {
                return;
            }
            let serial = {
                let mut state = search_state.borrow_mut();
                if state.searching && state.query == query {
                    return;
                }
                state.generation = state.generation.wrapping_add(1);
                state.searching = true;
                state.query = query.clone();
                state.generation
            };
            find.set_visible(false);
            spinner.set_visible(true);
            spinner.set_spinning(true);
            message.set_visible(false);
            let core = core.clone();
            let results = results.clone();
            let message = message.clone();
            let find = find.clone();
            let spinner = spinner.clone();
            let lookup = lookup.clone();
            let search_state = search_state.clone();
            let closed = closed.clone();
            let candidates = candidates.clone();
            glib::spawn_future_local(async move {
                let found = gtk::gio::spawn_blocking(move || core.metadata_lookup(query))
                    .await
                    .ok()
                    .and_then(|r| r.ok())
                    .map(|text| {
                        let v = parse(&text);
                        if v.is_array() {
                            songs(&v)
                        } else {
                            songs(&v["candidates"])
                        }
                    });
                if closed.get() {
                    return;
                }
                {
                    let mut state = search_state.borrow_mut();
                    if state.generation != serial || state.query.as_str() != lookup.text().trim() {
                        return;
                    }
                    state.searching = false;
                }
                spinner.set_spinning(false);
                spinner.set_visible(false);
                find.set_visible(true);
                find.set_sensitive(!lookup.text().trim().is_empty());
                while let Some(child) = results.first_child() {
                    results.remove(&child);
                }
                let list = found.clone().unwrap_or_default();
                for candidate in &list {
                    let details: Vec<String> = [
                        candidate["artist"].as_str().map(str::to_owned),
                        candidate["album"].as_str().map(str::to_owned),
                        candidate["year"].as_u64().map(|y| y.to_string()),
                    ]
                    .into_iter()
                    .flatten()
                    .filter(|s| !s.is_empty())
                    .collect();
                    let row = adw::ActionRow::builder()
                        .title(glib::markup_escape_text(
                            candidate["title"].as_str().unwrap_or("Untitled"),
                        ))
                        .subtitle(glib::markup_escape_text(&details.join(" · ")))
                        .activatable(true)
                        .build();
                    if let Some(source) = candidate["source"].as_str().filter(|s| !s.is_empty()) {
                        let label = gtk::Label::new(Some(source));
                        label.add_css_class("dim");
                        label.add_css_class("caption");
                        row.add_suffix(&label);
                    }
                    results.append(&row);
                }
                results.set_visible(!list.is_empty());
                *candidates.borrow_mut() = list;
                let text = match &found {
                    None => "Metadata search is unavailable. Check the connection and retry.",
                    Some(list) if list.is_empty() => "No matches. Try a shorter search.",
                    _ => "",
                };
                message.set_label(text);
                message.set_visible(!text.is_empty());
            });
        }
    };
    let run = search.clone();
    find.connect_clicked(move |_| run());
    lookup.connect_entry_activated(move |_| search());

    cancel.connect_clicked({
        let close = dialog.downgrade();
        move |_| {
            if let Some(dialog) = close.upgrade() {
                dialog.close();
            }
        }
    });
    save.connect_clicked({
        let saving = saving.clone();
        let dialog = dialog.downgrade();
        let page = page.downgrade();
        let alert = alert.downgrade();
        move |button| {
            if saving.get() {
                return;
            }
            let (Some(page), Some(dialog)) = (page.upgrade(), dialog.upgrade()) else {
                return;
            };
            let draft = read_draft(&fields);
            if !can_save(&original, &draft) {
                return;
            }
            let command = json!({
                "op":"editTags","kind":"songs","item":song,
                "edits":Value::Object(tag_edit_changes(&original, &draft))
            });
            saving.set(true);
            button.set_sensitive(false);
            button.set_label("Saving…");
            page.set_sensitive(false);
            cancel.set_sensitive(false);
            let (button, cancel, saving) = (button.clone(), cancel.clone(), saving.clone());
            let (core, tx, refresh) = (core.clone(), tx.clone(), refresh.clone());
            let alert = alert.clone();
            // Preserve the draft on a failed write. A successful write still
            // goes through the same app-level cache and queue refresh.
            glib::spawn_future_local(async move {
                let body = command.to_string();
                let reply = gtk::gio::spawn_blocking(move || core.library_command(body)).await;
                if let Ok(Ok(text)) = reply {
                    dialog.force_close();
                    tx.emit(Msg::LibraryDone(command, parse(&text)));
                } else {
                    saving.set(false);
                    cancel.set_sensitive(true);
                    page.set_sensitive(true);
                    button.set_label("Save");
                    if let Some(alert) = alert.upgrade() {
                        alert.set_visible(true);
                    }
                    refresh();
                }
            });
        }
    });
    dialog.connect_close_attempt({
        let window = window.downgrade();
        let saving = saving.clone();
        let confirming = confirming.clone();
        move |dialog| {
            let Some(window) = window.upgrade() else {
                return;
            };
            if saving.get() || confirming.get() {
                return;
            }
            confirming.set(true);
            let alert = adw::AlertDialog::new(
                Some("Discard changes?"),
                Some("Your edits haven't been saved."),
            );
            alert.add_responses(&[("keep", "Keep editing"), ("discard", "Discard")]);
            alert.set_response_appearance("discard", adw::ResponseAppearance::Destructive);
            alert.set_close_response("keep");
            let close = dialog.clone();
            let response_pending = confirming.clone();
            alert.connect_response(None, move |_, response| {
                response_pending.set(false);
                if response == "discard" {
                    close.force_close();
                }
            });
            let confirming = confirming.clone();
            alert.connect_closed(move |_| confirming.set(false));
            alert.present(Some(&window));
        }
    });
    dialog.connect_closed({
        let closed = closed.clone();
        move |_| closed.set(true)
    });
    dialog.present(Some(window));
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn reads_existing_tags_and_treats_unset_numbers_as_blank() {
        let draft = tag_draft(&json!({
            "title": " Dawn ",
            "artist": "Mira",
            "album": "Morning",
            "genre": "Folk",
            "track": 3,
            "year": "2019"
        }));
        assert_eq!(
            draft,
            TagDraft {
                title: "Dawn".into(),
                artist: "Mira".into(),
                album: "Morning".into(),
                genre: "Folk".into(),
                track: "3".into(),
                year: "2019".into(),
            }
        );
        assert_eq!(
            tag_draft(&json!({"track": 0, "year": "not a year"})).track,
            ""
        );
        assert_eq!(
            tag_draft(&json!({"track": 0, "year": "not a year"})).year,
            ""
        );
        assert_eq!(tag_draft(&json!({"track": null, "year": "85"})).year, "85");
        assert_eq!(tag_draft(&json!({"track": "7"})).track, "7");
    }

    #[test]
    fn year_and_track_validation_matches_server_constraints() {
        assert_eq!(year_problem(""), None);
        assert_eq!(year_problem("   "), None);
        assert_eq!(year_problem("2019"), None);
        assert_eq!(year_problem(" 1999 "), None);
        assert_eq!(
            year_problem("19").as_deref(),
            Some("Enter a year like 2019")
        );
        assert_eq!(
            year_problem("20199").as_deref(),
            Some("Enter a year like 2019")
        );
        assert_eq!(
            year_problem("20x9").as_deref(),
            Some("Enter a year like 2019")
        );
        assert_eq!(
            year_problem("٢٠١٩").as_deref(),
            Some("Enter a year like 2019")
        );

        assert_eq!(track_problem(""), None);
        assert_eq!(track_problem("1"), None);
        assert_eq!(track_problem("999"), None);
        assert_eq!(
            track_problem("0").as_deref(),
            Some("Enter a track number from 1 to 999")
        );
        assert_eq!(
            track_problem("1000").as_deref(),
            Some("Enter a track number from 1 to 999")
        );
        assert_eq!(
            track_problem("4a").as_deref(),
            Some("Enter a track number like 3")
        );
        assert_eq!(
            track_problem("-2").as_deref(),
            Some("Enter a track number like 3")
        );
    }

    #[test]
    fn problems_only_apply_to_edited_fields_and_block_invalid_save() {
        let original = TagDraft {
            title: "Dawn".into(),
            track: "3".into(),
            year: "85".into(),
            ..Default::default()
        };
        assert!(tag_problems(&original, &original).is_empty());
        assert!(!can_save(&original, &original));

        let mut draft = original.clone();
        draft.title = "Dawn (Live)".into();
        assert!(tag_problems(&original, &draft).is_empty());
        assert!(
            can_save(&original, &draft),
            "An old two-digit year left alone doesn't block another edit"
        );

        draft.year = "2020".into();
        assert!(can_save(&original, &draft));
        draft.year = "19".into();
        assert_eq!(
            tag_problems(&original, &draft).year.as_deref(),
            Some("Enter a year like 2019")
        );
        assert!(
            !can_save(&original, &draft),
            "An edited invalid year blocks saving"
        );

        let mut blank_title = original.clone();
        blank_title.title = " ".into();
        assert_eq!(
            tag_problems(&original, &blank_title).title.as_deref(),
            Some("A title is required.")
        );
        assert!(!can_save(&original, &blank_title));

        let mut track = original.clone();
        track.track = "abc".into();
        assert_eq!(
            tag_problems(&original, &track).track.as_deref(),
            Some("Enter a track number like 3")
        );
        assert!(!can_save(&original, &track));
    }

    #[test]
    fn edits_include_only_changes_and_clear_blank_numbers() {
        let original = TagDraft {
            title: "Dawn".into(),
            artist: "Mira".into(),
            album: "Morning".into(),
            track: "3".into(),
            year: "2019".into(),
            ..Default::default()
        };
        assert!(tag_edit_changes(&original, &original).is_empty());
        let mut spaced = original.clone();
        spaced.title = " Dawn ".into();
        assert!(
            tag_edit_changes(&original, &spaced).is_empty(),
            "Trimming alone is not an edit"
        );

        let mut draft = original.clone();
        draft.title = "Dawn (Remastered)".into();
        let edits = tag_edit_changes(&original, &draft);
        assert_eq!(edits.len(), 1);
        assert_eq!(edits.get("title"), Some(&json!("Dawn (Remastered)")));

        let missing = TagDraft {
            title: "Dawn".into(),
            ..Default::default()
        };
        assert!(tag_edit_changes(&missing, &missing).is_empty());
        let mut with_album = missing.clone();
        with_album.album = "Morning".into();
        assert_eq!(
            tag_edit_changes(&missing, &with_album).get("album"),
            Some(&json!("Morning"))
        );
        assert_eq!(
            tag_edit_changes(&with_album, &missing).get("album"),
            Some(&json!("")),
            "A blanked field clears it"
        );

        let mut cleared = original.clone();
        cleared.track = "".into();
        cleared.year = "2020".into();
        let edits = tag_edit_changes(&original, &cleared);
        assert!(matches!(edits.get("track"), Some(Value::Null)));
        assert_eq!(edits.get("year"), Some(&json!(2020)));
        assert!(!edits.contains_key("artist"));
    }

    #[test]
    fn text_constraints_match_server_limits() {
        let original = TagDraft {
            title: "Dawn".into(),
            ..Default::default()
        };
        let mut too_long = original.clone();
        too_long.title = "x".repeat(513);
        assert_eq!(
            tag_problems(&original, &too_long).title.as_deref(),
            Some("Title is too long.")
        );
        assert!(!can_save(&original, &too_long));

        let mut genre = original.clone();
        genre.genre = "g".repeat(256);
        assert!(tag_problems(&original, &genre).is_empty());
        genre.genre.push('g');
        assert_eq!(
            tag_problems(&original, &genre).genre.as_deref(),
            Some("Genre is too long.")
        );

        let mut control = original.clone();
        control.artist = "A\u{1}B".into();
        assert_eq!(
            tag_problems(&original, &control).artist.as_deref(),
            Some("Artist contains control characters.")
        );
    }
}
