//! Spotify-style desktop Home: greeting, quick play tiles and horizontal music shelves.
use super::{App, Msg};
use crate::ui::{self, Art};
use relm4::{
    adw::{self, prelude::*},
    gtk::{self, glib},
    Sender,
};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};

pub(super) const CSS: &str = r#"
.home-card .home-play { opacity: 0; transition: opacity 140ms ease; }
.home-card:hover .home-play, .home-card:focus-within .home-play { opacity: 1; }
.home-shortcut .home-play { margin-right:10px; color: alpha(white,.72); background: transparent; }
.home-shortcut:hover .home-play, .home-shortcut:focus-within .home-play, .home-shortcut .home-play.current-play { color: #070807; background: #1ed760; }
.home-card .home-play.current-play { opacity: 1; }
.home-greeting { font-size: 34px; font-weight: 800; letter-spacing: -0.02em; margin: 2px 0 4px 0; }
.home-shortcut { background-color: alpha(white, 0.10); border-radius: 8px; min-width: 216px; }
.short-home .home-shortcut { min-width: 188px; }
.short-home .home-greeting { font-size: 26px; margin: 0; }
.short-home .home-shortcut .home-play { margin-right: 4px; }
.short-home flowboxchild { padding: 0; }
.small-home .home-greeting { font-size: 22px; }
.small-home .home-shortcut { min-width: 156px; }
.small-home .home-shortcut .home-play { margin-right: 0; }
.small-home .home-shortcut-title { font-size: .94em; }
.home-shortcut:hover { background-color: alpha(white, 0.16); }
.home-shortcut-open { padding: 0; border-radius: 8px 0 0 8px; }
.home-shortcut-open:hover { background-color: transparent; }
.home-shortcut-art { border-radius: 8px 0 0 8px; }
.home-shortcut-title { font-weight: 700; }
.home-play { min-width: 44px; min-height: 44px; padding: 0; background-color: #1ed760; color: #000000; border-radius: 9999px; }
.home-play:hover { background-color: #3be477; }
.home-play:active { background-color: #1db954; }
.home-shelf-title { font-size: 1.35em; font-weight: 800; }
.home-show-all { font-size: 0.9em; font-weight: 600; color: alpha(white, 0.70); padding: 4px 10px; min-height: 36px; border-radius: 9999px; }
.home-show-all:hover { color: #ffffff; background-color: alpha(white, 0.08); }
.home-card-art-button { padding: 0; min-width: 0; min-height: 0; border-radius: 8px; background: transparent; }
.home-card-art-button:hover { background: transparent; }
.home-card-text-button { padding: 0; min-width: 0; min-height: 0; border-radius: 4px; background: transparent; }
.home-card-text-button:hover { background-color: alpha(white, 0.05); }
.home-card-title { font-weight: 600; }
.home-card-title.now-playing { color: #1ed760; }
.home-card-copy { min-height: 4.4em; }
.home-card-copy .home-card-title { min-height: 2.65em; }
.home-card .home-card-menu { opacity: 0; transition: opacity 140ms ease; }
.home-card:hover .home-card-menu, .home-card:focus-within .home-card-menu { opacity: 1; }
.home-card-menu > button { color: white; background-color: alpha(black, .72); }
.home-card-menu > button:hover { background-color: alpha(black, .9); }
.home-empty { background-color: alpha(white, 0.06); border-radius: 12px; padding: 28px 24px; }
.home-empty-icon { color: alpha(white, 0.55); }
.home-empty-title { font-size: 1.4em; font-weight: 800; }
.home-empty-action { min-height: 40px; padding: 0 18px; border: none; box-shadow: none; border-radius: 9999px; background-color: alpha(white, 0.12); font-weight: 600; }
.home-empty-action:hover { background-color: alpha(white, 0.20); }
"#;

const SHORTCUT_LIMIT: usize = 6;
const SHELF_LIMIT: usize = 9;
const ART_SIZE: i32 = 160;
const SHORTCUT_ART: i32 = 64;
const CARD_WIDTH: i32 = 160;
const SHELF_GAP: i32 = 16;

#[derive(Debug, Clone, PartialEq)]
struct HomeShelf {
    id: String,
    title: String,
    kind: String,
    items: Vec<Value>,
}

fn liked_item() -> Value {
    json!({"kind":"liked","id":"liked","name":"Liked Songs"})
}

/// Text a collection or song row is known by, matching the mobile client.
fn row_title(row: &Value) -> String {
    ["title", "name", "value"]
        .iter()
        .find_map(|key| {
            row[*key]
                .as_str()
                .map(str::trim)
                .filter(|text| !text.is_empty())
        })
        .unwrap_or("Untitled")
        .to_owned()
}

/// Prefer a row's own kind; contexts and shelves fall back to their section's kind.
fn row_kind(row: &Value, fallback: &str) -> String {
    for key in ["browseKind", "kind"] {
        if let Some(kind) = row[key]
            .as_str()
            .map(str::trim)
            .filter(|kind| !kind.is_empty())
        {
            if !matches!(kind, "contexts" | "collections" | "library") {
                return kind.to_owned();
            }
        }
    }
    if fallback.is_empty() || matches!(fallback, "contexts" | "collections" | "library") {
        "other".into()
    } else {
        fallback.into()
    }
}

fn item_for_kind(item: &Value, kind: &str) -> Value {
    if kind == "liked" {
        return liked_item();
    }
    let mut item = item.clone();
    if let Some(object) = item.as_object_mut() {
        object.insert("kind".into(), json!(kind));
    }
    item
}

/// One quiet factual line under a collection name, as on the iPhone.
fn row_subtitle(row: &Value, kind: &str) -> String {
    let count = row["songCount"]
        .as_u64()
        .map(|count| ui::count(count as usize, "song"));
    let detail = match kind {
        "albums" | "newAlbums" => ["Album", row["artist"].as_str().unwrap_or("")]
            .into_iter()
            .filter(|text| !text.is_empty())
            .collect::<Vec<_>>()
            .join(" · "),
        "artists" => "Artist".into(),
        "playlists" => count
            .map(|count| format!("Label · {count}"))
            .unwrap_or_else(|| "Label".into()),
        "liked" => count.unwrap_or_else(|| "Favorites".into()),
        "genres" => count.unwrap_or_else(|| "Genre".into()),
        _ => String::new(),
    };
    detail
}

/// Valid shelves in the core's order; empty or malformed shelves never show.
fn home_shelves(extra: &Value) -> Vec<HomeShelf> {
    let Some(shelves) = extra["shelves"].as_array() else {
        return vec![];
    };
    shelves
        .iter()
        .filter_map(|shelf| {
            let id = shelf["id"].as_str().filter(|id| !id.is_empty())?;
            let title = shelf["title"].as_str().filter(|title| !title.is_empty())?;
            let kind = shelf["kind"]
                .as_str()
                .filter(|kind| ["collections", "songs"].contains(kind))?;
            let items: Vec<Value> = shelf["items"]
                .as_array()?
                .iter()
                .filter(|item| item.is_object())
                .cloned()
                .collect();
            if items.is_empty() {
                return None;
            }
            Some(HomeShelf {
                id: id.to_owned(),
                title: title.to_owned(),
                kind: kind.to_owned(),
                items,
            })
        })
        .collect()
}

/// Listening shelves in the phone's order; shortcuts already cover recent collections.
/// The full item list stays available for "Show all" while the page shows at most nine.
fn listening_shelves(extra: &Value) -> Vec<HomeShelf> {
    let all = home_shelves(extra);
    let order = [
        "recentlyPlayedSongs",
        "rediscover",
        "topSongs",
        "recentlyAddedAlbums",
    ];
    order
        .iter()
        .filter_map(|id| all.iter().find(|shelf| shelf.id.as_str() == *id).cloned())
        .take(3)
        .map(|mut shelf| {
            if shelf.id == "recentlyPlayedSongs" {
                shelf.title = "Recently played".into();
            }
            shelf
        })
        .collect()
}

/// Pin Liked Songs, always reserve one label, and refresh label metadata from the synced labels.
fn quick_play_items(recent: &[Value], labels: &[Value]) -> Vec<Value> {
    let mut fresh: HashMap<String, Value> = HashMap::new();
    let mut normalized_labels = vec![];
    for label in labels {
        let Some(id) = label["id"]
            .as_str()
            .filter(|id| !id.is_empty() && *id != "liked")
        else {
            continue;
        };
        if label["kind"]
            .as_str()
            .is_some_and(|kind| !kind.is_empty() && kind != "playlists")
            || label["browseKind"]
                .as_str()
                .is_some_and(|kind| !kind.is_empty() && kind != "playlists")
        {
            continue;
        }
        let mut label = label.clone();
        label["kind"] = json!("playlists");
        fresh.entry(id.to_owned()).or_insert_with(|| label.clone());
        normalized_labels.push(label);
    }
    let mut choices = vec![liked_item()];
    let recent_label = recent
        .iter()
        .find(|item| {
            item["kind"].as_str() == Some("playlists")
                && item["id"].as_str().is_some_and(|id| !id.is_empty())
        })
        .cloned();
    let first_label = recent_label.or_else(|| {
        normalized_labels
            .iter()
            .find(|label| label["id"].as_str().is_some_and(|id| !id.is_empty()))
            .cloned()
    });
    let mut candidates = vec![];
    if let Some(label) = first_label {
        candidates.push(label);
    }
    candidates.extend(recent.iter().cloned());
    candidates.extend(normalized_labels);
    let mut seen = HashSet::new();
    for item in candidates {
        let Some(id) = item["id"].as_str().filter(|id| !id.is_empty()) else {
            continue;
        };
        let kind = item["kind"]
            .as_str()
            .filter(|kind| !kind.is_empty())
            .or_else(|| item["browseKind"].as_str().filter(|kind| !kind.is_empty()))
            .unwrap_or("playlists");
        if !["playlists", "albums", "artists", "newAlbums"].contains(&kind) {
            continue;
        }
        if !seen.insert(format!("{kind}:{id}")) {
            continue;
        }
        let chosen = if kind == "playlists" {
            if !fresh.is_empty() {
                let Some(label) = fresh.get(id) else {
                    continue;
                };
                label.clone()
            } else {
                item
            }
        } else {
            item
        };
        // Empty labels are useful in the library, but have nothing to play.
        if chosen["songCount"] == 0 {
            continue;
        }
        choices.push(chosen);
        if choices.len() == SHORTCUT_LIMIT {
            break;
        }
    }
    choices
}

fn emit_open(tx: &Sender<Msg>, kind: &str, item: &Value) {
    if kind == "liked" {
        tx.emit(Msg::Page("Liked Songs".into()));
    } else {
        tx.emit(Msg::Open(kind.to_owned(), item.clone()));
    }
}

/// Playlists and Liked Songs start shuffled; albums and artists play their songs in order.
fn play_action(kind: &str) -> (&'static str, &'static str) {
    if matches!(kind, "playlists" | "liked") {
        ("media-playlist-shuffle-symbolic", "Shuffle")
    } else {
        ("media-playback-start-symbolic", "Play")
    }
}

fn play_button(kind: &str, title: &str) -> gtk::Button {
    let (icon, verb) = play_action(kind);
    let button = gtk::Button::from_icon_name(icon);
    button.add_css_class("home-play");
    button.set_valign(gtk::Align::Center);
    let text = format!("{verb} {title}");
    button.set_tooltip_text(Some(&text));
    button.update_property(&[gtk::accessible::Property::Label(&text)]);
    button
}

pub(super) struct Shortcut {
    button: gtk::glib::WeakRef<gtk::Button>,
    kind: String,
    id: String,
    title: String,
}

impl Shortcut {
    pub(super) fn sync(&self, app: &App) {
        let Some(button) = self.button.upgrade() else {
            return;
        };
        let current = !app.current_id.is_empty()
            && app.play_source["kind"] == self.kind
            && app.play_source["id"] == self.id;
        let (icon, action) = if current && app.playing {
            ("media-playback-pause-symbolic", "Pause")
        } else if current {
            ("media-playback-start-symbolic", "Resume")
        } else {
            play_action(&self.kind)
        };
        let label = format!("{action} {}", self.title);
        if button.tooltip_text().as_deref() != Some(&label) {
            button.set_icon_name(icon);
            button.set_tooltip_text(Some(&label));
            button.update_property(&[gtk::accessible::Property::Label(&label)]);
        }
        if current {
            button.add_css_class("current-play");
        } else {
            button.remove_css_class("current-play");
        }
    }
}

fn collection_play(app: &App, kind: &str, title: &str, item: &Value) -> gtk::Button {
    let play = play_button(kind, title);
    let control = Shortcut {
        button: play.downgrade(),
        kind: kind.into(),
        id: item["id"].as_str().unwrap_or_default().to_owned(),
        title: title.into(),
    };
    control.sync(app);
    app.shortcuts.borrow_mut().push(control);
    let tx = app.input.clone();
    let item = item.clone();
    play.connect_clicked(move |_| tx.emit(Msg::PlayContext(item.clone())));
    play
}

fn greeting_header() -> gtk::Widget {
    let header = gtk::Box::new(gtk::Orientation::Horizontal, 12);
    let greeting = ui::label(&super::greeting(), &["home-greeting"]);
    greeting.set_hexpand(true);
    header.append(&greeting);
    header.upcast()
}

fn short_window(height: i32) -> bool {
    (1..=640).contains(&height)
}

// Resize the cached picture in place without reloading a shelf or losing focus.
fn responsive_art(app: &App, art: &gtk::Widget, normal: i32, short: i32, small: i32) {
    for axis in ["width-request", "height-request"] {
        app.window
            .bind_property("default-height", art, axis)
            .transform_to(move |_, height: i32| {
                Some(match height {
                    1..=560 => small,
                    561..=640 => short,
                    _ => normal,
                })
            })
            .sync_create()
            .build();
    }
}

fn shortcut_card(app: &App, item: &Value) -> gtk::Widget {
    let kind = row_kind(item, "playlists");
    let mut normalized = item_for_kind(item, &kind);
    if kind == "liked" {
        if let Some(s) = &app.library.snapshot {
            normalized["songCount"] = json!(s.liked_count());
        }
    }
    let title = row_title(&normalized);
    let card = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    card.add_css_class("home-shortcut");

    card.set_hexpand(true);
    card.set_overflow(gtk::Overflow::Hidden);

    let open = gtk::Button::new();
    open.add_css_class("flat");
    open.add_css_class("home-shortcut-open");
    open.set_hexpand(true);
    open.set_valign(gtk::Align::Fill);
    let content = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    content.set_valign(gtk::Align::Center);
    let art = if kind == "liked" {
        app.art.tile(
            &json!({"name":"Liked Songs"}),
            Art::Liked,
            SHORTCUT_ART,
            true,
        )
    } else {
        app.art
            .tile(&normalized, Art::for_kind(&kind), SHORTCUT_ART, true)
    };
    responsive_art(app, &art, SHORTCUT_ART, 48, 38);
    art.add_css_class("home-shortcut-art");
    content.append(&art);
    let text = gtk::Box::new(gtk::Orientation::Vertical, 1);
    text.set_valign(gtk::Align::Center);
    text.set_hexpand(true);
    let title_label = ui::label(&title, &["home-shortcut-title"]);
    title_label.set_ellipsize(gtk::pango::EllipsizeMode::End);
    title_label.set_max_width_chars(1);
    title_label.set_hexpand(true);
    title_label.set_tooltip_text(Some(&title));
    text.append(&title_label);
    let subtitle = row_subtitle(&normalized, &kind);
    if !subtitle.is_empty() {
        let subtitle_label = ui::label(&subtitle, &["dim", "caption"]);
        subtitle_label.set_ellipsize(gtk::pango::EllipsizeMode::End);
        if let Some(count) = subtitle.strip_prefix("Label · ") {
            let count = count.to_owned();
            app.window
                .bind_property("default-height", &subtitle_label, "label")
                .transform_to(move |_, height: i32| {
                    Some(if short_window(height) {
                        count.clone()
                    } else {
                        subtitle.clone()
                    })
                })
                .sync_create()
                .build();
        }
        subtitle_label.set_max_width_chars(1);
        subtitle_label.set_hexpand(true);
        text.append(&subtitle_label);
    }
    content.append(&text);
    open.set_child(Some(&content));
    let open_text = format!("Open {title}");
    open.set_tooltip_text(Some(&open_text));
    open.update_property(&[gtk::accessible::Property::Label(&open_text)]);
    let tx = app.input.clone();
    let open_kind = kind.clone();
    let open_item = normalized.clone();
    open.connect_clicked(move |_| emit_open(&tx, &open_kind, &open_item));
    card.append(&open);

    let play = collection_play(app, &kind, &title, &normalized);

    card.append(&play);
    card.upcast()
}

fn shortcut_grid(app: &App, items: &[Value]) -> gtk::Widget {
    let flow = gtk::FlowBox::new();
    flow.set_selection_mode(gtk::SelectionMode::None);
    flow.set_homogeneous(true);
    flow.set_max_children_per_line(3);
    flow.set_min_children_per_line(2);
    flow.set_column_spacing(10);
    app.window
        .bind_property("default-height", &flow, "row-spacing")
        .transform_to(|_, h: i32| Some(if (1..=560).contains(&h) { 6_u32 } else { 10 }))
        .sync_create()
        .build();
    flow.set_valign(gtk::Align::Start);
    flow.set_hexpand(true);
    for item in items {
        flow.insert(&shortcut_card(app, item), -1);
    }
    flow.upcast()
}

fn shelf_collection_kind(item: &Value, shelf_id: &str) -> String {
    let fallback = if shelf_id == "recentlyAddedAlbums" {
        "albums"
    } else {
        "playlists"
    };
    row_kind(item, fallback)
}

fn collection_card(app: &App, item: &Value, shelf_id: &str) -> gtk::Widget {
    let kind = shelf_collection_kind(item, shelf_id);
    let normalized = item_for_kind(item, &kind);
    let title = row_title(&normalized);
    let subtitle = row_subtitle(&normalized, &kind);
    let card = gtk::Box::new(gtk::Orientation::Vertical, 0);
    card.add_css_class("home-card");
    card.set_hexpand(false);
    card.set_halign(gtk::Align::Start);

    let cover = gtk::Overlay::new();
    let art_button = gtk::Button::new();
    art_button.add_css_class("flat");
    art_button.add_css_class("home-card-art-button");
    let art = if kind == "liked" {
        app.art
            .tile(&json!({"name":"Liked Songs"}), Art::Liked, ART_SIZE, true)
    } else {
        app.art
            .tile(&normalized, Art::for_kind(&kind), ART_SIZE, true)
    };
    responsive_art(app, &art, ART_SIZE, 120, 96);
    art_button.set_child(Some(&art));
    let open_text = format!("Open {title}");
    art_button.set_tooltip_text(Some(&open_text));
    art_button.update_property(&[gtk::accessible::Property::Label(&open_text)]);
    let tx = app.input.clone();
    let open_kind = kind.clone();
    let open_item = normalized.clone();
    art_button.connect_clicked(move |_| emit_open(&tx, &open_kind, &open_item));
    cover.set_child(Some(&art_button));

    let play = collection_play(app, &kind, &title, &normalized);
    play.set_halign(gtk::Align::End);
    play.set_valign(gtk::Align::End);
    play.set_margin_end(8);
    play.set_margin_bottom(8);
    cover.add_overlay(&play);
    card.append(&cover);

    let text_button = gtk::Button::new();
    text_button.add_css_class("flat");
    text_button.add_css_class("home-card-text-button");
    text_button.set_halign(gtk::Align::Fill);
    text_button.set_hexpand(true);
    let text = gtk::Box::new(gtk::Orientation::Vertical, 1);
    text.set_halign(gtk::Align::Fill);
    text.set_hexpand(true);
    let title_label = ui::label(&title, &["home-card-title"]);
    title_label.set_ellipsize(gtk::pango::EllipsizeMode::End);
    title_label.set_max_width_chars(1);
    title_label.set_hexpand(true);
    title_label.set_tooltip_text(Some(&title));
    text.append(&title_label);
    if !subtitle.is_empty() {
        let subtitle_label = ui::label(&subtitle, &["dim", "caption"]);
        subtitle_label.set_ellipsize(gtk::pango::EllipsizeMode::End);
        subtitle_label.set_max_width_chars(1);
        subtitle_label.set_hexpand(true);
        subtitle_label.set_tooltip_text(Some(&subtitle));
        text.append(&subtitle_label);
    }
    text_button.set_child(Some(&text));
    text_button.set_margin_top(6);
    text_button.set_tooltip_text(Some(&open_text));
    text_button.update_property(&[gtk::accessible::Property::Label(&open_text)]);
    let tx = app.input.clone();
    let open_kind = kind.clone();
    let open_item = normalized.clone();
    text_button.connect_clicked(move |_| emit_open(&tx, &open_kind, &open_item));
    card.append(&text_button);
    card.upcast()
}

fn song_card(
    app: &App,
    row: &Value,
    shelf_rows: &[Value],
    index: usize,
    context: &Value,
    shelf_name: &str,
) -> gtk::Widget {
    let title = row_title(row);
    let id = row["id"].as_str().unwrap_or("");
    let current = !app.current_id.is_empty() && id == app.current_id;
    let card = gtk::Box::new(gtk::Orientation::Vertical, 0);
    card.add_css_class("home-card");
    card.set_hexpand(false);
    card.set_halign(gtk::Align::Start);

    let cover = gtk::Overlay::new();
    let art_button = gtk::Button::new();
    art_button.add_css_class("flat");
    art_button.add_css_class("home-card-art-button");
    let art = app.art.tile(row, Art::Song, ART_SIZE, true);
    responsive_art(app, &art, ART_SIZE, 120, 96);
    art_button.set_child(Some(&art));
    let play_text = format!("Play {title} from {shelf_name}");
    art_button.set_tooltip_text(Some(&play_text));
    art_button.update_property(&[gtk::accessible::Property::Label(&play_text)]);
    let tx = app.input.clone();
    let rows = shelf_rows.to_vec();
    let shelf_context = context.clone();
    art_button.connect_clicked(move |_| {
        tx.emit(Msg::PlayRows(rows.clone(), index, shelf_context.clone()))
    });
    cover.set_child(Some(&art_button));

    let play = play_button("songs", &title);
    play.set_halign(gtk::Align::End);
    play.set_valign(gtk::Align::End);
    play.set_margin_end(8);
    app.window
        .bind_property("default-height", &play, "margin-bottom")
        .transform_to(|_, h: i32| Some(if (1..=560).contains(&h) { 4 } else { 8 }))
        .sync_create()
        .build();
    let tx = app.input.clone();
    let rows = shelf_rows.to_vec();
    let shelf_context = context.clone();
    play.connect_clicked(move |_| {
        tx.emit(Msg::PlayRows(rows.clone(), index, shelf_context.clone()))
    });
    cover.add_overlay(&play);
    card.append(&cover);

    let text = gtk::Box::new(gtk::Orientation::Vertical, 1);
    text.set_margin_top(6);
    text.add_css_class("home-card-copy");
    text.set_hexpand(true);
    text.set_valign(gtk::Align::Start);
    let title_label = ui::label(&title, &["home-card-title"]);
    title_label.set_widget_name(&format!("track:{id}"));
    if current {
        title_label.add_css_class("now-playing");
    }
    title_label.set_wrap(true);
    title_label.set_yalign(0.);
    title_label.set_wrap_mode(gtk::pango::WrapMode::WordChar);
    title_label.set_lines(2);
    title_label.set_ellipsize(gtk::pango::EllipsizeMode::End);
    title_label.set_max_width_chars(1);
    title_label.set_hexpand(true);
    title_label.set_tooltip_text(Some(&title));
    text.append(&title_label);
    let byline = gtk::Box::new(gtk::Orientation::Horizontal, 5);
    if let Some(artist) = row["artist"].as_str().filter(|artist| !artist.is_empty()) {
        let artist_label = ui::label(artist, &["dim", "caption"]);
        artist_label.set_ellipsize(gtk::pango::EllipsizeMode::End);
        artist_label.set_max_width_chars(1);
        artist_label.set_hexpand(true);
        byline.append(&artist_label);
    }
    if id.starts_with("yt:") {
        let badge = ui::label("Preview", &["badge"]);
        badge.set_tooltip_text(Some("Streams from YouTube until added to your library"));
        byline.append(&badge);
    }
    if byline.first_child().is_some() {
        text.append(&byline);
    }
    card.append(&text);
    let menu = ui::action_menu(&app.song_menu(row), "homeRow", {
        let tx = app.input.clone();
        let item = row.clone();
        move |op| tx.emit(Msg::Action(item.clone(), op))
    });
    ui::context_menu(&card, &menu);
    menu.add_css_class("home-card-menu");
    // Center the menu vertically beside the cover, clear of the dock in
    // short windows. GTK can flip the side near a screen edge.
    menu.set_direction(gtk::ArrowType::Left);
    menu.set_valign(gtk::Align::Start);
    menu.set_halign(gtk::Align::End);
    menu.set_margin_end(8);
    // Both hover actions retain 44px hit areas on the smallest cover.
    app.window
        .bind_property("default-height", &menu, "margin-top")
        .transform_to(|_, h: i32| Some(if (1..=560).contains(&h) { 4 } else { 8 }))
        .sync_create()
        .build();
    let menu_text = format!("More options for {title}");
    menu.set_tooltip_text(Some(&menu_text));
    menu.update_property(&[gtk::accessible::Property::Label(&menu_text)]);
    cover.add_overlay(&menu);
    card.upcast()
}

fn update_arrow_sensitivity(
    adjustment: &gtk::Adjustment,
    left: Option<gtk::Button>,
    right: Option<gtk::Button>,
) {
    let max = (adjustment.upper() - adjustment.page_size()).max(adjustment.lower());
    if let Some(button) = left {
        button.set_opacity(if max > 0.5 { 1. } else { 0. });
        button.set_sensitive(adjustment.value() > adjustment.lower() + 0.5);
    }
    if let Some(button) = right {
        button.set_opacity(if max > 0.5 { 1. } else { 0. });
        button.set_sensitive(adjustment.value() < max - 0.5);
    }
}

fn shelf_section(app: &App, shelf: &HomeShelf) -> gtk::Widget {
    let section = gtk::Box::new(gtk::Orientation::Vertical, 8);
    section.add_css_class("home-shelf");
    let shown_count = shelf.items.len().min(SHELF_LIMIT);
    let shown = &shelf.items[..shown_count];

    let scroller = gtk::ScrolledWindow::new();
    scroller.add_css_class("home-shelf-scroller");
    scroller.set_policy(gtk::PolicyType::Automatic, gtk::PolicyType::Never);
    scroller.set_propagate_natural_height(true);
    scroller.set_hexpand(true);
    let row = gtk::Box::new(gtk::Orientation::Horizontal, SHELF_GAP);
    row.set_halign(gtk::Align::Start);
    row.set_valign(gtk::Align::Start);
    if shelf.kind == "songs" {
        let rows = shown.to_vec();
        let context = json!({"kind":"home","name":shelf.title});
        for (index, item) in shown.iter().enumerate() {
            row.append(&song_card(app, item, &rows, index, &context, &shelf.title));
        }
    } else {
        for item in shown {
            row.append(&collection_card(app, item, &shelf.id));
        }
    }
    scroller.set_child(Some(&row));

    let left = ui::icon_button(
        "go-previous-symbolic",
        &format!("Scroll {} left", shelf.title),
    );
    let right = ui::icon_button("go-next-symbolic", &format!("Scroll {} right", shelf.title));
    let adjustment = scroller.hadjustment();
    let step_left = adjustment.clone();
    left.connect_clicked(move |_| {
        let page = step_left.page_size();
        let step = if page > 1.0 {
            page * 0.85
        } else {
            3.0 * (CARD_WIDTH as f64 + SHELF_GAP as f64)
        };
        step_left.set_value((step_left.value() - step).max(step_left.lower()));
    });
    let step_right = adjustment.clone();
    right.connect_clicked(move |_| {
        let page = step_right.page_size();
        let step = if page > 1.0 {
            page * 0.85
        } else {
            3.0 * (CARD_WIDTH as f64 + SHELF_GAP as f64)
        };
        let max = (step_right.upper() - step_right.page_size()).max(step_right.lower());
        step_right.set_value((step_right.value() + step).min(max));
    });
    let weak_left = left.downgrade();
    let weak_right = right.downgrade();
    adjustment.connect_changed(move |adj| {
        update_arrow_sensitivity(adj, weak_left.upgrade(), weak_right.upgrade())
    });
    let weak_left = left.downgrade();
    let weak_right = right.downgrade();
    adjustment.connect_value_changed(move |adj| {
        update_arrow_sensitivity(adj, weak_left.upgrade(), weak_right.upgrade())
    });
    update_arrow_sensitivity(&adjustment, Some(left.clone()), Some(right.clone()));

    let header = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    let title = ui::label(&shelf.title, &["home-shelf-title"]);
    title.set_hexpand(true);
    title.set_valign(gtk::Align::Center);
    header.append(&title);
    if shelf.items.len() > shown_count {
        let show_all = gtk::Button::with_label("Show all");
        show_all.add_css_class("flat");
        show_all.add_css_class("home-show-all");
        show_all.set_valign(gtk::Align::Center);
        let show_text = format!("Show all in {}", shelf.title);
        show_all.set_tooltip_text(Some(&show_text));
        show_all.update_property(&[gtk::accessible::Property::Label(&show_text)]);
        let tx = app.input.clone();
        let name = shelf.title.clone();
        let items = shelf.items.clone();
        show_all.connect_clicked(move |_| tx.emit(Msg::Shelf(name.clone(), items.clone())));
        header.append(&show_all);
    }
    header.append(&left);
    header.append(&right);
    section.append(&header);
    section.append(&scroller);
    section.upcast()
}

fn welcome_panel(app: &App) -> gtk::Widget {
    let panel = gtk::Box::new(gtk::Orientation::Vertical, 12);
    panel.add_css_class("home-empty");
    panel.set_valign(gtk::Align::Start);
    let icon = gtk::Image::from_icon_name("audio-x-generic-symbolic");
    icon.set_pixel_size(40);
    icon.set_halign(gtk::Align::Center);
    icon.add_css_class("home-empty-icon");
    panel.append(&icon);
    let title = ui::label("Find something to play", &["home-empty-title"]);
    title.set_halign(gtk::Align::Center);
    title.set_xalign(0.5);
    panel.append(&title);
    let description = ui::label(
        "Search for songs, albums and artists, or explore new releases to add to your library.",
        &["dim", "home-empty-text"],
    );
    description.set_wrap(true);
    description.set_justify(gtk::Justification::Center);
    description.set_xalign(0.5);
    description.set_halign(gtk::Align::Center);
    description.set_max_width_chars(64);
    panel.append(&description);
    let actions = gtk::Box::new(gtk::Orientation::Horizontal, 10);
    actions.set_halign(gtk::Align::Center);
    actions.set_margin_top(4);
    for (text, page) in [
        ("Search music", "Search"),
        ("New music", "New music"),
        ("Your Library", "Library"),
    ] {
        let button = gtk::Button::with_label(text);
        button.add_css_class("home-empty-action");
        button.set_tooltip_text(Some(&format!("Open {text}")));
        let tx = app.input.clone();
        let target = page.to_owned();
        button.connect_clicked(move |_| tx.emit(Msg::Page(target.clone())));
        actions.append(&button);
    }
    panel.append(&actions);
    panel.upcast()
}

impl App {
    /// Fill the page body for Home from the current core response.
    pub(super) fn home(&self) {
        let recent = self.extra["contexts"]
            .as_array()
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        let shortcuts = quick_play_items(recent, &self.playlists);
        let shelves = listening_shelves(&self.extra);
        let content = gtk::Box::new(gtk::Orientation::Vertical, 16);
        content.set_halign(gtk::Align::Fill);
        content.set_hexpand(true);
        // Let the flow box keep its natural height when the number of
        // columns changes. Compact the shortcuts on short windows only.
        self.window
            .bind_property("default-height", &content, "css-classes")
            .transform_to(|_, height: i32| {
                Some(if (1..=560).contains(&height) {
                    glib::StrV::from(["short-home", "small-home"])
                } else if short_window(height) {
                    glib::StrV::from(["short-home"])
                } else {
                    glib::StrV::new()
                })
            })
            .sync_create()
            .build();
        self.window
            .bind_property("default-height", &content, "spacing")
            .transform_to(|_, height: i32| {
                Some(match height {
                    1..=560 => 4,
                    561..=640 => 8,
                    _ => 16,
                })
            })
            .sync_create()
            .build();
        content.append(&greeting_header());
        if !shortcuts.is_empty() {
            content.append(&shortcut_grid(self, &shortcuts));
        }
        for shelf in &shelves {
            content.append(&shelf_section(self, shelf));
        }
        if shelves.is_empty() {
            content.append(&welcome_panel(self));
        }
        let clamp = adw::Clamp::new();
        clamp.set_maximum_size(1360);
        clamp.set_tightening_threshold(1120);
        clamp.set_hexpand(true);
        clamp.set_child(Some(&content));
        self.body.append(&clamp);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shelves_keep_core_order_and_hide_empty_or_malformed_entries() {
        let extra = json!({"shelves": [
            {"id":"recentlyPlayedCollections","title":"Recently played collections","kind":"collections",
             "items":[{"id":"al-1","browseKind":"albums"}]},
            {"id":"recentlyAddedAlbums","title":"Recently added albums","kind":"collections","items":[]},
            {"id":"topSongs","title":"Your top songs","kind":"songs","items":[{"id":"s-1"},{"id":"s-2"}]},
            {"id":"unknown","title":"Unknown","kind":"albums","items":[{"id":"x"}]},
            {"title":"Missing id","kind":"songs","items":[{"id":"s-3"}]},
            {"id":"badItems","title":"Bad items","kind":"songs","items":"not a list"},
            {"id":"nullItems","title":"Null items","kind":"songs","items":[null]},
        ]});
        let shelves = home_shelves(&extra);
        assert_eq!(
            shelves.iter().map(|s| s.id.as_str()).collect::<Vec<_>>(),
            ["recentlyPlayedCollections", "topSongs"]
        );
        assert_eq!(
            shelves.iter().map(|s| s.kind.as_str()).collect::<Vec<_>>(),
            ["collections", "songs"]
        );
        assert!(home_shelves(&json!({})).is_empty());
        assert!(home_shelves(&json!({"shelves":"not a list"})).is_empty());
    }

    #[test]
    fn listening_shelves_prioritise_recent_songs_and_keep_full_lists() {
        let shelves: Vec<Value> = [
            "topSongs",
            "recentlyPlayedCollections",
            "rediscover",
            "recentlyPlayedSongs",
            "recentlyAddedAlbums",
        ]
        .iter()
        .map(|id| {
            let items: Vec<Value> = (0..12).map(|n| json!({"id":format!("{id}-{n}")})).collect();
            json!({"id":id,"title":id,"kind":"songs","items":items})
        })
        .collect();
        let extra = json!({"shelves": shelves});
        let shelves = listening_shelves(&extra);
        assert_eq!(
            shelves.iter().map(|s| s.id.as_str()).collect::<Vec<_>>(),
            ["recentlyPlayedSongs", "rediscover", "topSongs"]
        );
        assert_eq!(shelves[0].title, "Recently played");
        assert_eq!(shelves[0].items.len(), 12);
    }

    #[test]
    fn home_pins_liked_and_one_label_without_repeating_it() {
        let albums: Vec<Value> = (1..=12)
            .map(|n| json!({"kind":"albums","id":n.to_string()}))
            .collect();
        let labels = vec![
            json!({"id":"1","name":"Mix"}),
            json!({"id":"2","name":"Favorites"}),
        ];
        let shortcuts = quick_play_items(&albums, &labels);
        assert_eq!(shortcuts.len(), 6);
        assert_eq!(
            shortcuts
                .iter()
                .take(3)
                .map(|item| item["kind"].as_str().unwrap())
                .collect::<Vec<_>>(),
            ["liked", "playlists", "albums"]
        );
        let repeats = quick_play_items(
            &[json!({"kind":"playlists","id":"2","name":"Old name"})],
            &labels,
        );
        assert_eq!(
            repeats
                .iter()
                .map(|item| item["name"].as_str().unwrap())
                .collect::<Vec<_>>(),
            ["Liked Songs", "Favorites", "Mix"]
        );
    }

    #[test]
    fn home_uses_fresh_label_metadata_and_drops_removed_labels() {
        let labels = vec![json!({"id":"2","name":"Favorites","songCount":4})];
        let recent = vec![
            json!({"kind":"playlists","id":"2","name":"Old name","songCount":1}),
            json!({"kind":"playlists","id":"gone","name":"Deleted label"}),
        ];
        let shortcuts = quick_play_items(&recent, &labels);
        let labels_shown: Vec<&Value> = shortcuts
            .iter()
            .filter(|item| item["kind"] == "playlists")
            .collect();
        assert_eq!(labels_shown.len(), 1);
        assert_eq!(labels_shown[0]["name"], "Favorites");
        assert_eq!(labels_shown[0]["songCount"], 4);
    }

    #[test]
    fn home_keeps_recent_labels_when_sync_has_none_and_skips_liked_duplicates() {
        let shortcuts = quick_play_items(
            &[
                json!({"kind":"liked","id":"liked","name":"Liked Songs"}),
                json!({"kind":"playlists","id":"p1","name":"Mix"}),
            ],
            &[],
        );
        assert_eq!(shortcuts.len(), 2);
        assert_eq!(shortcuts[1]["name"], "Mix");
        assert_eq!(shortcuts[1]["kind"], "playlists");
    }

    #[test]
    fn subtitles_only_show_real_facts() {
        assert_eq!(
            row_subtitle(&json!({"artist":"Artist","songCount":3}), "albums"),
            "Album · Artist"
        );
        assert_eq!(
            row_subtitle(&json!({"name":"Mix","songCount":2}), "playlists"),
            "Label · 2 songs"
        );
        assert_eq!(row_subtitle(&json!({}), "liked"), "Favorites");
        assert_eq!(row_subtitle(&json!({}), "artists"), "Artist");
    }
}
