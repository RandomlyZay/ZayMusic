//! Artist pages: staged local/YouTube Music browse with release shelves and radio actions.
use super::{App, Msg};
use crate::ui;
use relm4::{
    adw::{self, prelude::*},
    gtk, RelmWidgetExt, Sender,
};
use serde_json::{json, Value};
use std::{
    cell::{Cell, RefCell},
    rc::Rc,
    sync::Arc,
};
use zay_core::NativeCore;

pub(super) const CSS: &str = "
.artist-hero { padding: 4px 0 0 0; }
.artist-actions { margin-top: 4px; }
.artist-actions button.pill { min-height: 34px; padding-top: 5px; padding-bottom: 5px; }
.artist-actions button.pill { padding-left: 16px; padding-right: 16px; }
.artist-actions > flowboxchild { padding: 0; }
button.following { color: #f6f7f7; background: transparent; box-shadow: inset 0 0 0 1px alpha(white,.58); }
button.following:hover { background-color: alpha(white,.08); box-shadow: inset 0 0 0 1px white; }
.artist-shelf-header { margin-top: 4px; }
.artist-shelf-title { font-size: 1.35em; font-weight: 800; }
.artist-see-all { color: alpha(white, 0.62); min-height: 44px; padding-left: 10px; padding-right: 10px; }
.artist-see-all:hover { color: #ffffff; }
.artist-shelf-scroll { background: transparent; }
.artist-card { padding: 10px; border-radius: 8px; border: none; background: transparent; }
.artist-card:hover { background-color: alpha(white, 0.07); }
.artist-release-status { min-height: 44px; }
.artist-release-status button { min-height: 44px; }
.artist-popular-toggle { color: alpha(white, 0.62); min-height: 44px; margin-left: 8px; }
.artist-popular-toggle:hover { color: #ffffff; }
.artist-empty { margin-top: 24px; }
.artist-discography-row { padding: 6px 8px; }
.artist-discography-row:hover { background-color: alpha(white, 0.07); border-radius: 6px; }
";

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum ArtistShelf {
    Albums,
    Singles,
}

impl ArtistShelf {
    fn title(self) -> &'static str {
        match self {
            Self::Albums => "Albums",
            Self::Singles => "Singles & EPs",
        }
    }
    fn extra_key(self) -> &'static str {
        match self {
            Self::Albums => "artistAlbums",
            Self::Singles => "artistSingles",
        }
    }
    fn fallback_kind(self) -> &'static str {
        "albums"
    }
    fn empty_message(self, searching: bool) -> &'static str {
        match (self, searching) {
            (Self::Albums, true) => "No matching albums",
            (Self::Albums, false) => "No albums yet",
            (Self::Singles, true) => "No matching singles or EPs",
            (Self::Singles, false) => "No singles or EPs yet",
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Stage {
    Cached,
    Overview,
    Expanded,
}

fn parse(text: &str) -> Value {
    serde_json::from_str(text).unwrap_or(Value::Null)
}

fn present_text(value: &Value) -> Option<&str> {
    value.as_str().map(str::trim).filter(|s| !s.is_empty())
}

fn is_song_row(row: &Value) -> bool {
    row["browseKind"]
        .as_str()
        .is_none_or(|kind| kind == "songs")
}

fn playable_rows(value: &Value) -> Vec<Value> {
    value
        .as_array()
        .into_iter()
        .flatten()
        .filter(|row| is_song_row(row))
        .cloned()
        .collect()
}

fn artist_id(item: &Value) -> String {
    if let Some(id) = present_text(&item["id"]) {
        return id.to_owned();
    }
    if let Some(id) = present_text(&item["browseId"]) {
        return if id.starts_with("ytartist:") {
            id.to_owned()
        } else {
            format!("ytartist:{id}")
        };
    }
    String::new()
}

fn cached_artist_songs(core: &NativeCore, id: &str) -> Vec<Value> {
    core.cached_collection("artistSongs".into(), id.into())
        .ok()
        .and_then(|text| serde_json::from_str::<Value>(&text).ok())
        .and_then(|value| value.as_array().cloned())
        .unwrap_or_default()
}

fn artist_page_title(response: &Value, context: &Value, seed: &Value) -> String {
    [
        &response["title"],
        &context["name"],
        &seed["name"],
        &seed["title"],
    ]
    .into_iter()
    .find_map(present_text)
    .unwrap_or("Artist")
    .to_owned()
}

fn ensure_artist_context(context: &mut Value, id: &str, title: &str, seed: &Value) {
    if !context.is_object() {
        *context = json!({});
    }
    let Some(map) = context.as_object_mut() else {
        return;
    };
    map.insert("kind".into(), json!("artists"));
    if !map.get("id").is_some_and(ui::present) {
        map.insert("id".into(), json!(id));
    }
    if !map.get("name").is_some_and(ui::present) {
        map.insert("name".into(), json!(title));
    }
    for key in ["artworkUrl", "coverArt"] {
        if !map.get(key).is_some_and(ui::present) && ui::present(&seed[key]) {
            map.insert(key.into(), seed[key].clone());
        }
    }
}

/// Normalize one release row the way the iOS artist logic does: cards may say
/// `album` or `name`, and remote releases may only carry a `browseId`.
fn normalize_release(release: &Value) -> Option<Value> {
    let mut row = release.as_object()?.clone();
    let has_title = row.get("title").is_some_and(ui::present);
    if !has_title {
        let title = artist_release_title(release);
        if title != "Untitled" {
            row.insert("title".into(), json!(title));
        }
    }
    if !row.get("id").is_some_and(ui::present) {
        if let Some(browse) = present_text(&release["browseId"]) {
            row.insert("id".into(), json!(browse));
        }
    }
    Some(Value::Object(row))
}

fn normalize_releases(value: &Value) -> Vec<Value> {
    value
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(normalize_release)
        .collect()
}

fn release_kind(release: &Value, shelf: ArtistShelf) -> String {
    present_text(&release["browseKind"])
        .unwrap_or(shelf.fallback_kind())
        .to_owned()
}

fn artist_release_title(release: &Value) -> &str {
    for key in ["title", "name", "album"] {
        if let Some(title) = present_text(&release[key]) {
            return title;
        }
    }
    "Untitled"
}

fn number_as_u64(value: &Value) -> Option<u64> {
    value
        .as_u64()
        .or_else(|| {
            value
                .as_f64()
                .filter(|n| n.is_finite() && *n > 0.)
                .map(|n| n as u64)
        })
        .or_else(|| value.as_str().and_then(|s| s.trim().parse::<u64>().ok()))
        .filter(|n| *n > 0)
}

fn artist_release_year(release: &Value) -> Option<u64> {
    if let Some(year) = number_as_u64(&release["year"]) {
        return Some(year);
    }
    for key in ["originalReleaseDate", "releaseDate"] {
        if let Some(year) = number_as_u64(&release[key]["year"]) {
            return Some(year);
        }
    }
    None
}

fn artist_release_song_count(release: &Value) -> Option<usize> {
    number_as_u64(&release["songCount"])
        .map(|n| n as usize)
        .or_else(|| {
            release["songs"]
                .as_array()
                .filter(|songs| !songs.is_empty())
                .map(Vec::len)
        })
}

fn artist_release_type(release: &Value, shelf: ArtistShelf) -> &'static str {
    let mut types: Vec<String> = Vec::new();
    if let Some(list) = release["releaseTypes"].as_array() {
        types.extend(
            list.iter()
                .filter_map(Value::as_str)
                .map(|s| s.trim().to_lowercase()),
        );
    }
    if let Some(single) = release["releaseTypes"].as_str() {
        types.push(single.trim().to_lowercase());
    }
    if let Some(single) = release["releaseType"].as_str() {
        types.push(single.trim().to_lowercase());
    }
    if types.iter().any(|t| t == "ep" || t == "extended play") {
        return "EP";
    }
    if types.iter().any(|t| t == "single" || t == "singles") {
        return "Single";
    }
    if types.iter().any(|t| t == "album" || t == "albums") {
        return "Album";
    }
    if types.iter().any(|t| t == "compilation") {
        return "Compilation";
    }
    match shelf {
        ArtistShelf::Albums => "Album",
        ArtistShelf::Singles => {
            if artist_release_song_count(release).is_some_and(|count| count > 1) {
                "EP"
            } else {
                "Single"
            }
        }
    }
}

/// "2026 · Album" or "2025 · EP"; the page already shows the artist.
fn artist_release_subtitle(release: &Value, shelf: ArtistShelf) -> String {
    let mut parts = Vec::new();
    if let Some(year) = artist_release_year(release) {
        parts.push(year.to_string());
    }
    parts.push(artist_release_type(release, shelf).to_owned());
    parts.join(" · ")
}

/// Search the complete discography by title, artist or year, keeping catalog order.
fn filtered_releases(releases: &[Value], query: &str) -> Vec<Value> {
    let needle = query.trim();
    if needle.is_empty() {
        return releases.to_vec();
    }
    let lower = needle.to_lowercase();
    releases
        .iter()
        .filter(|release| {
            if artist_release_title(release)
                .to_lowercase()
                .contains(&lower)
            {
                return true;
            }
            if let Some(artist) = release["artist"].as_str() {
                if artist.to_lowercase().contains(&lower) {
                    return true;
                }
            }
            if let Some(year) = artist_release_year(release) {
                if year.to_string().contains(needle) {
                    return true;
                }
            }
            false
        })
        .cloned()
        .collect()
}

/// Listener counts arrive as a number such as "70.6M"; some responses already name the unit.
fn artist_listeners_label(raw: Option<&str>) -> Option<String> {
    let text = raw?.trim();
    if text.is_empty() {
        return None;
    }
    if text.to_lowercase().contains("listener") {
        return Some(text.to_owned());
    }
    Some(format!("{text} monthly listeners"))
}

/// Popular is a selection, so its length is never an artist's total song count.
fn artist_meta_text(
    context: &Value,
    has_copy: bool,
    release_count: usize,
    pending: bool,
) -> String {
    if let Some(listeners) = artist_listeners_label(context["monthlyListeners"].as_str()) {
        return listeners;
    }
    if !has_copy || pending {
        return String::new();
    }
    let count = (context["albumCount"].as_u64().unwrap_or(0) as usize).max(release_count);
    if count == 0 {
        String::new()
    } else {
        format!("{count} release{}", if count == 1 { "" } else { "s" })
    }
}

/// Convert one core artist response into the stable page snapshot desktop renders.
/// `library_songs` is the complete saved-track list for a local artist; YouTube
/// Music artists always queue their ranked popular rows instead.
fn build_artist_page(
    response: &Value,
    stage: Stage,
    library_songs: Vec<Value>,
    seed: &Value,
    id: &str,
) -> Value {
    let remote = response["context"]["remote"] == true || id.starts_with("ytartist:");
    let popular = playable_rows(&response["topSongs"]);
    let partial = response["preview"] == true || (remote && response["hasMore"] == true);
    let offline = response["offline"] == true;
    let pending =
        partial && (stage == Stage::Cached || (stage == Stage::Overview && remote && !offline));
    let failed = partial && !pending;
    let synced_songs = response["previewSongs"]
        .as_array()
        .filter(|songs| !songs.is_empty())
        .cloned();
    let artist_songs = if remote {
        popular.clone()
    } else {
        synced_songs.unwrap_or(library_songs)
    };
    let albums = normalize_releases(&response["albums"]);
    let singles = normalize_releases(&response["singles"]);
    let mut context = response["context"].clone();
    let title = artist_page_title(response, &context, seed);
    ensure_artist_context(&mut context, id, &title, seed);
    json!({
        "kind": "artist",
        "title": title,
        "context": context,
        "rows": popular,
        "extra": {
            "artistAlbums": albums,
            "artistSingles": singles,
            "artistSongs": artist_songs,
            "artistReleasesPending": pending,
            "artistReleasesFailed": failed,
        },
        "offline": offline,
    })
}

fn mark_releases_failed(state: &mut Option<Value>) -> Option<Value> {
    let data = state.as_mut()?;
    data["extra"]["artistReleasesPending"] = json!(false);
    data["extra"]["artistReleasesFailed"] = json!(true);
    Some(data.clone())
}

fn emit(tx: &Sender<Msg>, request: u64, data: Value) {
    tx.emit(Msg::Loaded(request, "artists".into(), data));
}

/// Worker-side staged load for every artist open, whether the id is local or `ytartist:`.
/// Each stage emits a complete snapshot; a failed optional expansion keeps every loaded
/// section and only reports failure for the missing releases.
pub(super) fn load(core: Arc<NativeCore>, tx: Sender<Msg>, request: u64, item: Value) {
    let id = artist_id(&item);
    if id.is_empty() {
        tx.emit(Msg::LoadError(
            request,
            "Couldn't load this artist. Check your connection and retry.".into(),
        ));
        return;
    }

    let mut state: Option<Value> = None;

    // 1. Saved page or matching search/library preview, without waiting for the network.
    let cached = core
        .cached_collection("artistPage".into(), id.clone())
        .ok()
        .map(|text| parse(&text))
        .filter(|page| page.as_object().is_some_and(|object| !object.is_empty()));
    if let Some(page) = cached {
        let songs = cached_artist_songs(&core, &id);
        let data = build_artist_page(&page, Stage::Cached, songs, &item, &id);
        state = Some(data.clone());
        emit(&tx, request, data);
    }

    // 2. Live overview; the core falls back to the saved page when offline.
    let overview_page = match core.artist_overview(id.clone()) {
        Ok(text) => {
            let page = parse(&text);
            if page.as_object().is_some_and(|object| !object.is_empty()) {
                page
            } else if let Some(mut data) = state.clone() {
                data["offline"] = json!(true);
                if data["extra"]["artistReleasesPending"] == true {
                    data["extra"]["artistReleasesPending"] = json!(false);
                    data["extra"]["artistReleasesFailed"] = json!(true);
                }
                emit(&tx, request, data);
                return;
            } else {
                tx.emit(Msg::LoadError(
                    request,
                    "Couldn't load this artist. Check your connection and retry.".into(),
                ));
                return;
            }
        }
        Err(_) => {
            if let Some(mut data) = state.clone() {
                data["offline"] = json!(true);
                if data["extra"]["artistReleasesPending"] == true {
                    data["extra"]["artistReleasesPending"] = json!(false);
                    data["extra"]["artistReleasesFailed"] = json!(true);
                }
                emit(&tx, request, data);
                return;
            }
            tx.emit(Msg::LoadError(
                request,
                "Couldn't load this artist. Check your connection and retry.".into(),
            ));
            return;
        }
    };
    let remote = overview_page["context"]["remote"] == true || id.starts_with("ytartist:");
    let mut library_songs = cached_artist_songs(&core, &id);
    let overview_data = build_artist_page(
        &overview_page,
        Stage::Overview,
        library_songs.clone(),
        &item,
        &id,
    );
    if overview_data["extra"]["artistSongs"]
        .as_array()
        .is_some_and(|rows| !rows.is_empty())
        && !remote
    {
        library_songs = overview_data["extra"]["artistSongs"]
            .as_array()
            .cloned()
            .unwrap_or_default();
    }
    state = Some(overview_data.clone());
    emit(&tx, request, overview_data);

    // 3. Local albums saved without track numbers recover their order in the background.
    if overview_page["pendingOrder"]
        .as_array()
        .is_some_and(|pending| !pending.is_empty())
    {
        if let Ok(text) = core.complete_artist_order(id.clone()) {
            if let Some(ordered) = parse(&text)
                .as_array()
                .filter(|songs| !songs.is_empty())
                .cloned()
            {
                if let Some(data) = state.as_mut() {
                    data["extra"]["artistSongs"] = json!(ordered.clone());
                }
                if !remote {
                    library_songs = ordered;
                }
                if let Some(data) = state.clone() {
                    emit(&tx, request, data);
                }
            }
        }
    }

    // 4. Expand streaming release shelves when the overview only had the first screen.
    if state
        .as_ref()
        .is_some_and(|data| data["extra"]["artistReleasesPending"] == true)
    {
        let expanded = core
            .artist_discography(id.clone())
            .ok()
            .map(|text| parse(&text))
            .filter(|page| page.as_object().is_some_and(|object| !object.is_empty()));
        match expanded {
            Some(page) => {
                let next =
                    build_artist_page(&page, Stage::Expanded, library_songs.clone(), &item, &id);
                state = Some(next.clone());
                emit(&tx, request, next);
                // Optional Popular enrichment once the completed release shelves are visible.
                if page["popularPending"] == true
                    && page["hasMore"] == false
                    && page["offline"] != true
                {
                    if let Some(rows) = core
                        .artist_popular(id.clone())
                        .ok()
                        .map(|text| playable_rows(&parse(&text)["topSongs"]))
                        .filter(|rows| !rows.is_empty())
                    {
                        if let Some(data) = state.as_mut() {
                            data["rows"] = json!(rows.clone());
                            data["extra"]["artistSongs"] = json!(rows);
                        }
                        if let Some(data) = state.clone() {
                            emit(&tx, request, data);
                        }
                    }
                }
            }
            None => {
                if let Some(data) = mark_releases_failed(&mut state) {
                    emit(&tx, request, data);
                }
            }
        }
    }
}

thread_local! {
    static POPULAR_STATE: RefCell<Option<(String, bool)>> = const { RefCell::new(None) };
    static DISCOGRAPHY_DIALOGS: RefCell<Vec<DiscographyUi>> = const { RefCell::new(Vec::new()) };
    static NEXT_DIALOG_ID: Cell<u64> = const { Cell::new(1) };
}

fn popular_expanded(id: &str) -> bool {
    POPULAR_STATE.with(|state| {
        state
            .borrow()
            .as_ref()
            .is_some_and(|(key, expanded)| key == id && *expanded)
    })
}

fn set_popular_expanded(id: &str, expanded: bool) {
    POPULAR_STATE.with(|state| {
        *state.borrow_mut() = Some((id.to_owned(), expanded));
    });
}

#[derive(Clone)]
struct DiscographyModel {
    releases: Vec<Value>,
    pending: bool,
    failed: bool,
    query: String,
}

#[derive(Clone)]
struct DiscographyUi {
    id: u64,
    artist_id: String,
    shelf: ArtistShelf,
    art: ui::ArtLoader,
    tx: Sender<Msg>,
    dialog: adw::Dialog,
    list: gtk::ListBox,
    empty: gtk::Label,
    status: gtk::Box,
    entries: Rc<RefCell<Vec<(String, Value)>>>,
    model: Rc<RefCell<DiscographyModel>>,
}

impl DiscographyUi {
    fn update(&self, releases: Vec<Value>, pending: bool, failed: bool) {
        let changed = {
            let mut model = self.model.borrow_mut();
            let changed =
                model.releases != releases || model.pending != pending || model.failed != failed;
            if changed {
                model.releases = releases;
                model.pending = pending;
                model.failed = failed;
            }
            changed
        };
        if changed {
            self.render();
        }
    }

    fn set_query(&self, query: String) {
        self.model.borrow_mut().query = query;
        self.render();
    }

    fn render(&self) {
        let (releases, pending, failed, query) = {
            let model = self.model.borrow();
            (
                model.releases.clone(),
                model.pending,
                model.failed,
                model.query.clone(),
            )
        };
        let visible = filtered_releases(&releases, &query);
        let entries: Vec<(String, Value)> = visible
            .iter()
            .map(|release| (release_kind(release, self.shelf), release.clone()))
            .collect();
        *self.entries.borrow_mut() = entries.clone();

        while let Some(child) = self.list.first_child() {
            self.list.remove(&child);
        }
        for (_, release) in &entries {
            let line = gtk::Box::new(gtk::Orientation::Horizontal, 12);
            line.add_css_class("artist-discography-row");
            line.set_margin_top(6);
            line.set_margin_bottom(6);
            line.set_margin_start(8);
            line.set_margin_end(8);
            line.append(&self.art.tile(release, ui::Art::Album, 52, false));
            let text = gtk::Box::new(gtk::Orientation::Vertical, 2);
            text.set_valign(gtk::Align::Center);
            text.set_hexpand(true);
            let title = artist_release_title(release);
            text.append(&ui::label(title, &["track-title"]));
            let subtitle = artist_release_subtitle(release, self.shelf);
            if !subtitle.is_empty() {
                text.append(&ui::label(&subtitle, &["dim", "caption"]));
            }
            line.append(&text);
            let row = gtk::ListBoxRow::new();
            if let Some(id) = release["id"].as_str() {
                row.set_widget_name(&format!("release:{id}"));
            }
            row.set_child(Some(&line));
            row.update_property(&[gtk::accessible::Property::Label(&format!(
                "{title}, {subtitle}"
            ))]);
            self.list.append(&row);
        }

        let searching = !query.trim().is_empty();
        let waiting = pending || failed;
        self.empty.set_visible(visible.is_empty() && !waiting);
        self.empty.set_label(self.shelf.empty_message(searching));

        while let Some(child) = self.status.first_child() {
            self.status.remove(&child);
        }
        if pending {
            let line = gtk::Box::new(gtk::Orientation::Horizontal, 8);
            line.add_css_class("artist-release-status");
            line.set_margin_start(8);
            line.set_margin_end(8);
            let spinner = gtk::Spinner::new();
            spinner.set_spinning(true);
            spinner.set_size_request(16, 16);
            spinner.set_valign(gtk::Align::Center);
            line.append(&spinner);
            line.append(&ui::label("Loading releases…", &["dim", "caption"]));
            self.status.append(&line);
        } else if failed {
            let line = gtk::Box::new(gtk::Orientation::Horizontal, 8);
            line.add_css_class("artist-release-status");
            line.set_margin_start(8);
            line.set_margin_end(8);
            let label = ui::label("Couldn't load all releases", &["dim", "caption"]);
            label.set_hexpand(true);
            line.append(&label);
            let retry = gtk::Button::with_label("Retry");
            retry.add_css_class("flat");
            retry.set_valign(gtk::Align::Center);
            retry.set_tooltip_text(Some("Retry loading releases"));
            retry.update_property(&[gtk::accessible::Property::Label("Retry loading releases")]);
            let tx = self.tx.clone();
            retry.connect_clicked(move |_| tx.emit(Msg::Reload));
            line.append(&retry);
            self.status.append(&line);
        }
    }
}

fn show_discography(
    window: &adw::ApplicationWindow,
    art: &ui::ArtLoader,
    tx: &Sender<Msg>,
    artist_id: String,
    shelf: ArtistShelf,
    model: DiscographyModel,
) {
    let dialog = adw::Dialog::builder()
        .title(shelf.title())
        .content_width(540)
        .content_height(620)
        .build();
    let toolbar = adw::ToolbarView::new();
    toolbar.add_top_bar(&adw::HeaderBar::new());
    let body = gtk::Box::new(gtk::Orientation::Vertical, 10);
    body.set_margin_start(16);
    body.set_margin_end(16);
    body.set_margin_top(8);
    body.set_margin_bottom(8);

    let search = gtk::SearchEntry::new();
    search.set_placeholder_text(Some("Find releases"));
    search.set_tooltip_text(Some("Find releases"));
    search.set_search_delay(120);
    body.append(&search);

    let list = gtk::ListBox::new();
    list.add_css_class("track-list");
    list.set_selection_mode(gtk::SelectionMode::None);
    let empty = ui::label("", &["dim"]);
    empty.set_halign(gtk::Align::Center);
    empty.set_margin_top(24);
    empty.set_margin_bottom(12);
    let list_area = gtk::Box::new(gtk::Orientation::Vertical, 0);
    list_area.append(&list);
    list_area.append(&empty);
    let scrolled = gtk::ScrolledWindow::builder()
        .vexpand(true)
        .hscrollbar_policy(gtk::PolicyType::Never)
        .child(&list_area)
        .build();
    body.append(&scrolled);

    let status = gtk::Box::new(gtk::Orientation::Vertical, 0);
    body.append(&status);
    toolbar.set_content(Some(&body));
    dialog.set_child(Some(&toolbar));

    let id = NEXT_DIALOG_ID.with(|next| {
        let id = next.get();
        next.set(id + 1);
        id
    });
    let ui = DiscographyUi {
        id,
        artist_id,
        shelf,
        art: art.clone(),
        tx: tx.clone(),
        dialog: dialog.clone(),
        list: list.clone(),
        empty,
        status,
        entries: Rc::new(RefCell::new(Vec::new())),
        model: Rc::new(RefCell::new(model)),
    };
    search.connect_search_changed(move |entry| {
        let open = DISCOGRAPHY_DIALOGS
            .with(|dialogs| dialogs.borrow().iter().find(|ui| ui.id == id).cloned());
        if let Some(ui) = open {
            ui.set_query(entry.text().to_string());
        }
    });
    let activate_tx = tx.clone();
    let activate_entries = ui.entries.clone();
    let activate_dialog = dialog.downgrade();
    list.connect_row_activated(move |_, row| {
        let found = activate_entries.borrow().get(row.index() as usize).cloned();
        if let Some((kind, item)) = found {
            activate_tx.emit(Msg::Open(kind, item));
            if let Some(dialog) = activate_dialog.upgrade() {
                dialog.close();
            }
        }
    });
    ui.render();
    DISCOGRAPHY_DIALOGS.with(|dialogs| dialogs.borrow_mut().push(ui.clone()));
    let close_id = ui.id;
    dialog.connect_closed(move |_| {
        DISCOGRAPHY_DIALOGS.with(|dialogs| {
            dialogs.borrow_mut().retain(|dialog| dialog.id != close_id);
        });
    });
    dialog.present(Some(window));
}

/// Keep an already-open release list filling in when a staged update arrives,
/// and preserve its search query. Dialogs from another artist are closed.
fn refresh_discography_dialogs(artist_id: &str, extra: &Value) {
    let dialogs = DISCOGRAPHY_DIALOGS.with(|dialogs| dialogs.borrow().clone());
    for ui in dialogs {
        if !artist_id.is_empty() && ui.artist_id == artist_id {
            let releases = extra[ui.shelf.extra_key()]
                .as_array()
                .cloned()
                .unwrap_or_default();
            let pending = extra["artistReleasesPending"] == true;
            let failed = extra["artistReleasesFailed"] == true;
            ui.update(releases, pending, failed);
        } else {
            ui.dialog.close();
        }
    }
}

fn pill_button(icon: &str, label: &str, tooltip: &str, accessible: &str) -> gtk::Button {
    let button = gtk::Button::new();
    button.set_child(Some(
        &adw::ButtonContent::builder()
            .icon_name(icon)
            .label(label)
            .build(),
    ));
    button.add_css_class("pill");
    button.set_valign(gtk::Align::Center);
    button.set_tooltip_text(Some(tooltip));
    button.update_property(&[gtk::accessible::Property::Label(accessible)]);
    button
}

impl App {
    fn artist_title(&self) -> String {
        if !self.header.is_empty() {
            return self.header.clone();
        }
        present_text(&self.context["name"])
            .or_else(|| present_text(&self.context["title"]))
            .unwrap_or("Artist")
            .to_owned()
    }

    fn artist_id_value(&self) -> String {
        self.context["id"]
            .as_str()
            .or_else(|| self.context["browseId"].as_str())
            .unwrap_or("")
            .to_owned()
    }

    fn artist_hero(&self) -> gtk::Box {
        let hero = gtk::Box::new(gtk::Orientation::Horizontal, 24);
        hero.add_css_class("artist-hero");
        let mut context = self.context.clone();
        if !context.is_object() {
            context = json!({});
        }
        let title = self.artist_title();
        ensure_artist_context(&mut context, &self.artist_id_value(), &title, &self.context);
        hero.append(&self.art.tile(&context, ui::Art::Artist, 192, true));

        let text = gtk::Box::new(gtk::Orientation::Vertical, 6);
        text.set_valign(gtk::Align::End);
        text.set_hexpand(true);
        text.append(&ui::label("Artist", &["hero-kind"]));
        let heading = ui::label(&title, &["hero-title"]);
        heading.set_wrap(true);
        heading.set_lines(2);
        heading.set_wrap_mode(gtk::pango::WrapMode::WordChar);
        text.append(&heading);

        let pending = self.extra["artistReleasesPending"] == true
            || self.extra["artistReleasesFailed"] == true;
        let release_count = self.extra["artistAlbums"].as_array().map_or(0, Vec::len)
            + self.extra["artistSingles"].as_array().map_or(0, Vec::len);
        let meta = artist_meta_text(&context, !self.context.is_null(), release_count, pending);
        if !meta.is_empty() {
            text.append(&ui::label(&meta, &["hero-meta"]));
        }
        hero.append(&text);
        hero
    }

    fn artist_actions(&self) -> gtk::FlowBox {
        let actions = gtk::FlowBox::new();
        actions.set_halign(gtk::Align::Start);
        actions.set_selection_mode(gtk::SelectionMode::None);
        actions.set_min_children_per_line(1);
        actions.set_max_children_per_line(2);
        actions.set_column_spacing(12);
        actions.set_row_spacing(8);
        actions.add_css_class("artist-actions");
        let bar = gtk::Box::new(gtk::Orientation::Horizontal, 12);
        let tx = self.input.clone();
        let context = self.context.clone();
        let title = self.artist_title();

        let play = self.collection_button(Msg::ArtistPlay("play".into()));
        let has_tracks = self.rows.iter().any(ui::is_song)
            || self.extra["artistSongs"]
                .as_array()
                .is_some_and(|rows| !rows.is_empty());
        bar.append(&play);
        let shuffle = pill_button(
            "media-playlist-shuffle-symbolic",
            "Shuffle",
            "Shuffle play",
            &format!("Shuffle songs by {title}"),
        );
        shuffle.set_sensitive(has_tracks);
        let t = tx.clone();
        shuffle.connect_clicked(move |_| t.emit(Msg::ArtistPlay("shuffle".into())));
        bar.append(&shuffle);

        let saved = ui::present(&context["starred"]);
        let follow = gtk::Button::with_label(if saved { "Following" } else { "Follow" });
        follow.add_css_class("pill");
        if saved {
            follow.add_css_class("following");
        }
        follow.set_valign(gtk::Align::Center);
        follow.set_tooltip_text(Some(if saved {
            "Unfollow"
        } else {
            "Adds this artist to Your Library"
        }));
        let follow_label = if saved {
            format!("Unfollow {title}")
        } else {
            format!("Follow {title}")
        };
        follow.update_property(&[gtk::accessible::Property::Label(&follow_label)]);
        let t = tx.clone();
        let item = context.clone();
        let op = if saved { "unsave" } else { "save" };
        follow.connect_clicked(move |_| {
            t.emit(Msg::LibraryCommand(json!({
                "op": op,
                "kind": "artists",
                "item": item.clone(),
            })));
        });
        bar.append(&follow);
        actions.insert(&bar, -1);
        let bar = gtk::Box::new(gtk::Orientation::Horizontal, 12);

        let radio = pill_button(
            "audio-headphones-symbolic",
            "Artist Radio",
            &format!("{title} and similar artists"),
            &format!("Artist Radio for {title}"),
        );
        let t = tx.clone();
        radio.connect_clicked(move |_| t.emit(Msg::ArtistPlay("artistRadio".into())));
        bar.append(&radio);

        let shuffle = pill_button(
            "media-playlist-shuffle-symbolic",
            "Shuffle My Library",
            &format!("Only your saved songs by {title}"),
            &format!("Shuffle My Library for {title}"),
        );
        let t = tx.clone();
        shuffle.connect_clicked(move |_| t.emit(Msg::ArtistPlay("artistLibraryShuffle".into())));
        bar.append(&shuffle);
        actions.insert(&bar, -1);
        actions
    }

    fn artist_popular_section(&self) -> Option<gtk::Box> {
        if !self.rows.iter().any(ui::is_song) {
            return None;
        }
        let section = gtk::Box::new(gtk::Orientation::Vertical, 4);
        section.append(&ui::label("Popular", &["section-title"]));
        let count = self.rows.len();
        let artist_id = self.artist_id_value();
        let expanded = popular_expanded(&artist_id);
        let list = self.track_list(0, count);
        if count > 5 {
            for index in 5..count {
                if let Some(row) = list.row_at_index(index as i32) {
                    row.set_visible(expanded);
                }
            }
        }
        section.append(&list);
        if count > 5 {
            let toggle = gtk::Button::with_label(if expanded { "See less" } else { "See more" });
            toggle.add_css_class("flat");
            toggle.add_css_class("artist-popular-toggle");
            toggle.set_halign(gtk::Align::Start);
            toggle.set_tooltip_text(Some(if expanded {
                "Show fewer popular songs"
            } else {
                "See more popular songs"
            }));
            toggle.update_property(&[gtk::accessible::Property::Label(if expanded {
                "See fewer popular songs"
            } else {
                "See more popular songs"
            })]);
            let state = Rc::new(Cell::new(expanded));
            let list = list.clone();
            let button = toggle.clone();
            let key = artist_id;
            toggle.connect_clicked(move |_| {
                let next = !state.get();
                state.set(next);
                set_popular_expanded(&key, next);
                for index in 5..count {
                    if let Some(row) = list.row_at_index(index as i32) {
                        row.set_visible(next);
                    }
                }
                button.set_label(if next { "See less" } else { "See more" });
                button.set_tooltip_text(Some(if next {
                    "Show fewer popular songs"
                } else {
                    "See more popular songs"
                }));
                button.update_property(&[gtk::accessible::Property::Label(if next {
                    "See fewer popular songs"
                } else {
                    "See more popular songs"
                })]);
            });
            section.append(&toggle);
        }
        Some(section)
    }

    fn artist_shelf_section(&self, shelf: ArtistShelf) -> Option<gtk::Box> {
        let releases: Vec<Value> = self.extra[shelf.extra_key()]
            .as_array()
            .cloned()
            .unwrap_or_default();
        if releases.is_empty() {
            return None;
        }
        let section = gtk::Box::new(gtk::Orientation::Vertical, 8);
        let cards = gtk::Box::new(gtk::Orientation::Horizontal, 16);
        for release in releases.iter().take(8) {
            let title = artist_release_title(release);
            let subtitle = artist_release_subtitle(release, shelf);
            let kind = release_kind(release, shelf);
            let card = gtk::Button::new();
            card.add_css_class("flat");
            card.add_css_class("artist-card");
            card.set_valign(gtk::Align::Start);
            card.set_tooltip_text(Some(&format!("{title} · {subtitle}")));
            card.update_property(&[gtk::accessible::Property::Label(&format!(
                "{title}, {subtitle}"
            ))]);
            let content = gtk::Box::new(gtk::Orientation::Vertical, 4);
            content.set_width_request(156);
            content.append(&self.art.tile(release, ui::Art::Album, 148, true));
            let name = ui::label(title, &["track-title"]);
            name.set_width_chars(18);
            name.set_max_width_chars(18);
            content.append(&name);
            if !subtitle.is_empty() {
                let meta = ui::label(&subtitle, &["dim", "caption"]);
                meta.set_width_chars(22);
                meta.set_max_width_chars(22);
                content.append(&meta);
            }
            card.set_child(Some(&content));
            let tx = self.input.clone();
            let item = release.clone();
            card.connect_clicked(move |_| tx.emit(Msg::Open(kind.clone(), item.clone())));
            cards.append(&card);
        }
        let scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Automatic)
            .vscrollbar_policy(gtk::PolicyType::Never)
            .hexpand(true)
            .height_request(224)
            .child(&cards)
            .build();
        scroller.add_css_class("artist-shelf-scroll");

        let header = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        header.add_css_class("artist-shelf-header");
        let title = ui::label(shelf.title(), &["artist-shelf-title"]);
        title.set_hexpand(true);
        header.append(&title);

        let adjustment = scroller.hadjustment();
        let step = 540.;
        let left = ui::icon_button(
            "go-previous-symbolic",
            &format!("Scroll {} left", shelf.title()),
        );
        let right = ui::icon_button(
            "go-next-symbolic",
            &format!("Scroll {} right", shelf.title()),
        );
        let a = adjustment.clone();
        left.connect_clicked(move |_| {
            a.set_value((a.value() - step).max(a.lower()));
        });
        let a = adjustment.clone();
        right.connect_clicked(move |_| {
            a.set_value((a.value() + step).min((a.upper() - a.page_size()).max(a.lower())));
        });
        header.append(&left);
        header.append(&right);

        let see_all = gtk::Button::with_label("See all");
        see_all.add_css_class("flat");
        see_all.add_css_class("artist-see-all");
        see_all.set_valign(gtk::Align::Center);
        see_all.set_tooltip_text(Some(&format!("See all {}", shelf.title())));
        see_all.update_property(&[gtk::accessible::Property::Label(&format!(
            "See all {}",
            shelf.title()
        ))]);
        let tx = self.input.clone();
        let window = self.window.downgrade();
        let art = self.art.clone();
        let artist_id = self.artist_id_value();
        let initial = releases.clone();
        let pending = self.extra["artistReleasesPending"] == true;
        let failed = self.extra["artistReleasesFailed"] == true;
        see_all.connect_clicked(move |_| {
            let Some(window) = window.upgrade() else {
                return;
            };
            show_discography(
                &window,
                &art,
                &tx,
                artist_id.clone(),
                shelf,
                DiscographyModel {
                    releases: initial.clone(),
                    pending,
                    failed,
                    query: String::new(),
                },
            );
        });
        header.append(&see_all);
        section.append(&header);
        section.append(&scroller);
        Some(section)
    }

    fn artist_release_status(&self) -> Option<gtk::Box> {
        let pending = self.extra["artistReleasesPending"] == true;
        let failed = self.extra["artistReleasesFailed"] == true;
        if pending {
            let line = gtk::Box::new(gtk::Orientation::Horizontal, 8);
            line.add_css_class("artist-release-status");
            line.set_valign(gtk::Align::Center);
            let spinner = gtk::Spinner::new();
            spinner.set_spinning(true);
            spinner.set_size_request(16, 16);
            spinner.set_valign(gtk::Align::Center);
            line.append(&spinner);
            line.append(&ui::label("Loading releases…", &["dim", "caption"]));
            return Some(line);
        }
        if failed {
            let line = gtk::Box::new(gtk::Orientation::Horizontal, 8);
            line.add_css_class("artist-release-status");
            line.set_valign(gtk::Align::Center);
            let label = ui::label("Couldn't load all releases", &["dim", "caption"]);
            label.set_hexpand(true);
            line.append(&label);
            let retry = gtk::Button::with_label("Retry");
            retry.add_css_class("flat");
            retry.set_valign(gtk::Align::Center);
            retry.set_tooltip_text(Some("Retry loading releases"));
            retry.update_property(&[gtk::accessible::Property::Label("Retry loading releases")]);
            let tx = self.input.clone();
            retry.connect_clicked(move |_| tx.emit(Msg::Reload));
            line.append(&retry);
            return Some(line);
        }
        None
    }

    /// Self-contained artist page: portrait hero, actions, Popular, release shelves
    /// with a searchable see-all dialog, and staged release status/failure states.
    pub(super) fn artist_page(&self) {
        let artist_id = self.artist_id_value();
        refresh_discography_dialogs(&artist_id, &self.extra);
        while let Some(child) = self.body.first_child() {
            self.body.remove(&child);
        }
        self.body.set_orientation(gtk::Orientation::Vertical);
        self.body.set_spacing(16);
        self.body.set_margin_all(28);

        self.body.append(&self.artist_hero());
        self.body.append(&self.artist_actions());

        if let Some(popular) = self.artist_popular_section() {
            self.body.append(&popular);
        }
        if let Some(albums) = self.artist_shelf_section(ArtistShelf::Albums) {
            self.body.append(&albums);
        }
        if let Some(singles) = self.artist_shelf_section(ArtistShelf::Singles) {
            self.body.append(&singles);
        }
        if let Some(status) = self.artist_release_status() {
            self.body.append(&status);
        }

        let pending = self.extra["artistReleasesPending"] == true;
        let failed = self.extra["artistReleasesFailed"] == true;
        let has_releases = self.extra["artistAlbums"]
            .as_array()
            .is_some_and(|rows| !rows.is_empty())
            || self.extra["artistSingles"]
                .as_array()
                .is_some_and(|rows| !rows.is_empty());
        let has_songs = self.rows.iter().any(ui::is_song);
        if !has_songs && !has_releases && !pending && !failed {
            let empty = adw::StatusPage::builder()
                .icon_name("avatar-default-symbolic")
                .title("No releases or songs yet")
                .build();
            empty.add_css_class("artist-empty");
            self.body.append(&empty);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn release_rows_normalize_title_id_and_subtitles() {
        let rows = normalize_releases(&json!([
            {"browseId":"MPRE_ep","name":"An EP","year":2025,"releaseTypes":["single","EP"]},
            {"browseId":"MPRE_single","title":"A Single","releaseDate":{"year":"2024"}},
            {"id":"local","album":"Local Album","originalReleaseDate":{"year":2020},
             "releaseTypes":"compilation"},
            {"browseId":"skip-title"}
        ]));
        assert_eq!(rows[0]["id"], "MPRE_ep");
        assert_eq!(rows[0]["title"], "An EP");
        assert_eq!(rows[1]["id"], "MPRE_single");
        assert_eq!(rows[2]["id"], "local");
        assert_eq!(rows[2]["title"], "Local Album");
        assert!(rows[3].get("title").is_none());

        assert_eq!(
            artist_release_subtitle(&rows[0], ArtistShelf::Singles),
            "2025 · EP"
        );
        assert_eq!(
            artist_release_subtitle(&rows[1], ArtistShelf::Singles),
            "2024 · Single"
        );
        assert_eq!(
            artist_release_subtitle(&rows[2], ArtistShelf::Albums),
            "2020 · Compilation"
        );
        // Singles without metadata fall back to the release's song count.
        assert_eq!(
            artist_release_type(&json!({"songCount":3}), ArtistShelf::Singles),
            "EP"
        );
        assert_eq!(
            artist_release_type(&json!({"songCount":1}), ArtistShelf::Singles),
            "Single"
        );
        assert_eq!(
            artist_release_type(&json!({}), ArtistShelf::Albums),
            "Album"
        );
    }

    #[test]
    fn discography_search_matches_title_artist_and_year_in_catalog_order() {
        let releases = vec![
            json!({"title":"Blue","artist":"The Rivers","year":2026}),
            json!({"title":"Green","artist":"Other","year":1999}),
            json!({"title":"Night","artist":"The Rivers Band","year":2020}),
        ];
        let ids = |query: &str| -> String {
            filtered_releases(&releases, query)
                .iter()
                .map(|r| r["title"].as_str().unwrap())
                .collect::<Vec<_>>()
                .join(",")
        };
        assert_eq!(ids(""), "Blue,Green,Night");
        assert_eq!(ids("  rivers "), "Blue,Night");
        assert_eq!(ids("1999"), "Green");
        assert_eq!(ids("20"), "Blue,Night");
        assert_eq!(ids("missing"), "");
    }

    #[test]
    fn listener_and_release_meta_follow_artist_rules() {
        assert_eq!(
            artist_listeners_label(Some(" 70.6M ")),
            Some("70.6M monthly listeners".into())
        );
        assert_eq!(
            artist_listeners_label(Some("3.2M monthly listeners")),
            Some("3.2M monthly listeners".into())
        );
        assert_eq!(artist_listeners_label(Some("  ")), None);
        let context = json!({"albumCount":3});
        assert_eq!(artist_meta_text(&context, true, 4, false), "4 releases");
        assert_eq!(artist_meta_text(&context, true, 1, false), "3 releases");
        assert_eq!(
            artist_meta_text(&json!({"albumCount":1}), true, 1, false),
            "1 release"
        );
        assert_eq!(artist_meta_text(&context, true, 4, true), "");
        assert_eq!(
            artist_meta_text(&json!({"monthlyListeners":"12.4M"}), true, 0, true),
            "12.4M monthly listeners"
        );
    }

    #[test]
    fn staged_page_shapes_context_rows_releases_and_pending_flags() {
        let seed = json!({"id":"artist","name":"The Rivers"});
        let cached = json!({
            "title":"The Rivers",
            "context":{"kind":"artists","id":"artist","name":"The Rivers","starred":"x"},
            "topSongs":[{"id":"a"},{"id":"bad","browseKind":"albums"}],
            "preview":true,
            "previewSongs":[{"id":"a"},{"id":"b"}],
            "albums":[{"browseId":"r1","title":"First","browseKind":"newAlbums"}],
            "singles":[]
        });
        let page = build_artist_page(&cached, Stage::Cached, Vec::new(), &seed, "artist");
        assert_eq!(page["kind"], "artist");
        assert_eq!(page["context"]["kind"], "artists");
        assert_eq!(page["rows"].as_array().unwrap().len(), 1);
        assert_eq!(page["extra"]["artistSongs"].as_array().unwrap().len(), 2);
        assert_eq!(page["extra"]["artistReleasesPending"], true);
        assert_eq!(page["extra"]["artistReleasesFailed"], false);
        assert_eq!(page["extra"]["artistAlbums"][0]["id"], "r1");

        // A cached-stage preview of a local artist with no previewSongs uses saved songs.
        let local = json!({
            "title":"The Rivers",
            "context":{"kind":"artists","id":"artist","name":"The Rivers"},
            "topSongs":[],
            "preview":true
        });
        let saved = vec![json!({"id":"saved"})];
        let page = build_artist_page(&local, Stage::Cached, saved, &seed, "artist");
        assert_eq!(page["extra"]["artistSongs"][0]["id"], "saved");
        assert_eq!(page["extra"]["artistReleasesPending"], true);

        // Remote overview with more releases keeps pending; offline cached overview fails.
        let remote_id = "ytartist:UCstudio";
        let remote = json!({
            "title":"Studio",
            "context":{"kind":"artists","id":remote_id,"name":"Studio","remote":true},
            "topSongs":[{"id":"yt:one"}],
            "albums":[],
            "singles":[],
            "hasMore":true
        });
        let page = build_artist_page(&remote, Stage::Overview, Vec::new(), &seed, remote_id);
        assert_eq!(page["extra"]["artistReleasesPending"], true);
        assert_eq!(page["extra"]["artistReleasesFailed"], false);
        assert_eq!(page["extra"]["artistSongs"][0]["id"], "yt:one");
        let mut offline = remote.clone();
        offline["offline"] = json!(true);
        let page = build_artist_page(&offline, Stage::Overview, Vec::new(), &seed, remote_id);
        assert_eq!(page["extra"]["artistReleasesPending"], false);
        assert_eq!(page["extra"]["artistReleasesFailed"], true);
        assert_eq!(page["offline"], true);
    }
}
