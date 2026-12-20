//! Presentation helpers: artwork, rows and styling around stock GTK/libadwaita widgets.
use relm4::gtk::{self, gdk, gio, glib, prelude::*};
use serde_json::Value;
use std::collections::HashMap;
use std::sync::{
    atomic::{AtomicU64, Ordering},
    mpsc, Arc, Mutex,
};
use zay_core::NativeCore;

pub const CSS: &str = include_str!("style.css");

// Desktop themes may recolor the round button without recoloring its glyph.
// Keep those two colors together, scoped to the two playback controls.
pub fn install_play_colors() {
    let Some(display) = gdk::Display::default() else {
        return;
    };
    let provider = gtk::CssProvider::new();
    provider.load_from_string(
        "window.main-window button.play-hero { background: #1ed760; }
         window.main-window button.play-hero:hover { background: #49e87e; }
         window.main-window button.play-main { background: #fafafa; }
         window.main-window button.play-main:hover { background: #dedede; }
         window.main-window button.play-main image, window.main-window button.play-hero image {
             color: #070807; -gtk-icon-size: 24px;
         }
         window.main-window button.play-hero image { -gtk-icon-size: 28px; }",
    );
    gtk::style_context_add_provider_for_display(
        &display,
        &provider,
        gtk::STYLE_PROVIDER_PRIORITY_USER,
    );
}

/// What an artwork tile depicts; selects the placeholder glyph and shape.
#[derive(Clone, Copy, PartialEq)]
pub enum Art {
    Song,
    Album,
    Artist,
    Playlist,
    Genre,
    Liked,
    Later,
    Other,
}
impl Art {
    pub fn for_kind(kind: &str) -> Self {
        match kind {
            "songs" => Art::Song,
            "albums" | "newAlbums" => Art::Album,
            "artists" => Art::Artist,
            "playlists" => Art::Playlist,
            "genres" => Art::Genre,
            _ => Art::Other,
        }
    }
    fn icon(self) -> &'static str {
        match self {
            Art::Song => "audio-x-generic-symbolic",
            Art::Album => "media-optical-symbolic",
            Art::Artist => "avatar-default-symbolic",
            Art::Playlist => "view-list-bullet-symbolic",
            Art::Genre => "starred-symbolic",
            Art::Later => "document-open-recent-symbolic",
            Art::Liked => heart_icon(),
            Art::Other => "folder-music-symbolic",
        }
    }
}

#[derive(Clone, PartialEq, Eq, Hash)]
struct Job {
    item: String,
    px: u32,
    generation: Option<u64>,
    backdrop: bool,
}

type Targets = Vec<glib::SendWeakRef<gtk::Picture>>;

// Only art-related fields distinguish requests. Album siblings often
// occupy an entire screen and share the same image at the same size.
fn art_item(item: &Value) -> String {
    serde_json::json!({
        "artworkUrl":item["artworkUrl"], "coverArt":item["coverArt"], "albumId":item["albumId"],
        "kind":item["kind"], "browseKind":item["browseKind"], "remote":item["remote"]
    })
    .to_string()
}

// A small sample of the actual album or artist art tints the header. Avoid
// letting black bars, transparent pixels or a white border dominate the color.
fn artwork_color(texture: &gdk::Texture) -> Option<[u8; 3]> {
    let (w, h) = (texture.width() as usize, texture.height() as usize);
    if w.saturating_mul(h) > 4_000_000 {
        return None;
    }
    let mut reader = gdk::TextureDownloader::new(texture);
    reader.set_format(gdk::MemoryFormat::R8g8b8a8);
    let (pixels, stride) = reader.download_bytes();
    let samples = (0..h).step_by((h / 28).max(1)).flat_map(|y| {
        let pixels = &pixels;
        (0..w).step_by((w / 28).max(1)).map(move |x| {
            let i = y * stride + 4 * x;
            [pixels[i], pixels[i + 1], pixels[i + 2], pixels[i + 3]]
        })
    });
    header_color(samples)
}

fn header_color(samples: impl Iterator<Item = [u8; 4]>) -> Option<[u8; 3]> {
    let mut sum = [0_u64; 3];
    let mut total = 0;
    for [r, g, b, a] in samples {
        if a < 128 || r.max(g).max(b) < 24 {
            continue;
        }
        let weight = 6 + u64::from(r.max(g).max(b) - r.min(g).min(b));
        for (i, channel) in [r, g, b].into_iter().enumerate() {
            sum[i] += u64::from(channel) * weight;
        }
        total += weight;
    }
    // Cap even an all-white cover at #5e5e5e for legible white text.
    (total > 0).then(|| sum.map(|v| (16 + v * 78 / (255 * total)) as u8))
}

fn paint_header(picture: &gtk::Picture, [r, g, b]: [u8; 3]) {
    let Some(view) = picture.ancestor(gtk::ScrolledWindow::static_type()) else {
        return;
    };
    if !view.has_css_class("collection-view") {
        return;
    }
    thread_local! {
        static PROVIDER: gtk::CssProvider = {
            let css = gtk::CssProvider::new();
            if let Some(display) = gdk::Display::default() {
                gtk::style_context_add_provider_for_display(&display, &css, gtk::STYLE_PROVIDER_PRIORITY_APPLICATION + 1);
            }
            css
        };
    }
    PROVIDER.with(|css| css.load_from_string(&format!(
        ".collection-view.art-tint {{ background-image: linear-gradient(180deg, rgb({r},{g},{b}) 0px, #121313 440px); }}"
    )));
    view.add_css_class("art-tint");
}

/// A small dedicated worker pool so artwork never occupies GIO's shared task threads.
/// Page-scoped requests are dropped once the user navigates elsewhere.
#[derive(Clone)]
pub struct ArtLoader {
    jobs: mpsc::Sender<Job>,
    generation: Arc<AtomicU64>,
    pending: Arc<Mutex<HashMap<Job, Targets>>>,
}
impl ArtLoader {
    pub fn new(core: Arc<NativeCore>) -> Self {
        let (jobs, receiver) = mpsc::channel::<Job>();
        let receiver = Arc::new(Mutex::new(receiver));
        let generation = Arc::new(AtomicU64::new(0));
        let pending = Arc::new(Mutex::new(HashMap::<Job, Targets>::new()));
        for _ in 0..4 {
            let receiver = receiver.clone();
            let core = core.clone();
            let generation = generation.clone();
            let pending = pending.clone();
            std::thread::spawn(move || loop {
                let Ok(job) = receiver.lock().unwrap().recv() else {
                    return;
                };
                if job
                    .generation
                    .is_some_and(|g| g != generation.load(Ordering::SeqCst))
                {
                    pending.lock().unwrap().remove(&job);
                    continue;
                }
                let texture = core
                    .artwork(job.item.clone(), job.px)
                    .ok()
                    .and_then(|bytes| {
                        gdk::Texture::from_bytes(&glib::Bytes::from_owned(bytes)).ok()
                    })
                    .or_else(|| {
                        // Offline, the sidebar and large player can share
                        // whatever size of the same cover was already cached.
                        let uri = core.artwork_cache_url(job.item.clone(), job.px).ok()?;
                        gdk::Texture::from_file(&gio::File::for_uri(&uri)).ok()
                    });
                let targets = pending.lock().unwrap().remove(&job).unwrap_or_default();
                let Some(texture) = texture else {
                    continue;
                };
                let color = job.backdrop.then(|| artwork_color(&texture)).flatten();
                glib::idle_add_once(move || {
                    for picture in targets.into_iter().filter_map(|t| t.upgrade()) {
                        picture.set_paintable(Some(&texture));
                        if let Some(color) = color {
                            paint_header(&picture, color);
                        }
                    }
                });
            });
        }
        Self {
            jobs,
            generation,
            pending,
        }
    }

    pub(super) fn pending_count(&self) -> usize {
        self.pending.lock().unwrap().len()
    }

    /// Invalidate queued page artwork after navigation.
    pub fn next_page(&self) {
        self.generation.fetch_add(1, Ordering::SeqCst);
    }

    pub fn hero(
        &self,
        item: &Value,
        art: Art,
        window: &relm4::adw::ApplicationWindow,
    ) -> gtk::Widget {
        let large = if art == Art::Artist { 192 } else { 176 };
        let tile = self.tile(item, art, large, true);
        // Keep the first song within reach on a short window without
        // rebuilding the list or refetching artwork during a resize.
        for axis in ["width-request", "height-request"] {
            window
                .bind_property("default-height", &tile, axis)
                .transform_to(move |_, height: i32| {
                    Some(match height {
                        1..=480 => 72,
                        481..=640 => 100,
                        _ => large,
                    })
                })
                .sync_create()
                .build();
        }
        tile
    }
    /// A square (or round, for artists) tile. A deterministic gradient with a symbolic
    /// glyph shows immediately; real cover art replaces it when the gateway provides one.
    pub fn tile(&self, item: &Value, art: Art, size: i32, page_scoped: bool) -> gtk::Widget {
        let frame = gtk::Overlay::new();
        frame.set_size_request(size, size);
        frame.set_halign(gtk::Align::Start);
        frame.set_valign(gtk::Align::Center);
        frame.set_overflow(gtk::Overflow::Hidden);
        frame.add_css_class("art");
        if size >= 120 {
            frame.add_css_class("large");
        }
        if art == Art::Artist {
            frame.add_css_class("round");
        }
        let name = item["title"]
            .as_str()
            .or(item["name"].as_str())
            .or(item["value"].as_str())
            .unwrap_or("");
        if art == Art::Later {
            frame.add_css_class("art-later");
        } else if art == Art::Liked {
            frame.add_css_class("art-liked");
        } else {
            let hue = name
                .bytes()
                .fold(7u32, |h, b| h.wrapping_mul(31).wrapping_add(b as u32))
                % 8;
            frame.add_css_class(&format!("art-hue-{hue}"));
        }
        let glyph = gtk::Image::from_icon_name(art.icon());
        if size >= 120 {
            // A fixed placeholder would also set the minimum height of the
            // overlay, even after the downloaded picture covers it.
            frame
                .bind_property("width-request", &glyph, "pixel-size")
                .transform_to(|_, width: i32| Some((width * 2 / 5).max(12)))
                .sync_create()
                .build();
        } else {
            glyph.set_pixel_size((size * 2 / 5).max(12));
        }
        glyph.add_css_class("art-glyph");
        frame.set_child(Some(&glyph));
        frame.update_property(&[gtk::accessible::Property::Label(name)]);
        frame.set_accessible_role(gtk::AccessibleRole::Img);
        let has_source = ["artworkUrl", "coverArt", "albumId"]
            .iter()
            .any(|k| item[*k].as_str().is_some_and(|s| !s.is_empty()));
        if has_source && art != Art::Liked {
            let picture = gtk::Picture::new();
            picture.set_content_fit(gtk::ContentFit::Cover);
            picture.set_can_shrink(true);
            frame.add_overlay(&picture);
            // Size buckets keep the cache small while staying sharp at 2x scale.
            let px = match size {
                0..=48 => 96,
                49..=120 => 240,
                _ => 600,
            };
            // A ListView may bind hundreds of off-screen items in advance.
            // Fetch only once GTK actually maps each picture into a window.
            let job = std::cell::Cell::new(Some(Job {
                item: art_item(item),
                px,
                backdrop: page_scoped && size >= 176,
                generation: page_scoped.then(|| self.generation.load(Ordering::SeqCst)),
            }));
            let loader = self.clone();
            picture.connect_map(move |picture| {
                if let Some(job) = job.take() {
                    let mut pending = loader.pending.lock().unwrap();
                    let targets = pending.entry(job.clone()).or_default();
                    targets.push(glib::SendWeakRef::from(picture.downgrade()));
                    if targets.len() == 1 && loader.jobs.send(job.clone()).is_err() {
                        pending.remove(&job);
                    }
                }
            });
        }
        frame.upcast()
    }
}

pub fn label(text: &str, classes: &[&str]) -> gtk::Label {
    let label = gtk::Label::new(Some(text));
    label.set_xalign(0.);
    label.set_ellipsize(gtk::pango::EllipsizeMode::End);
    for class in classes {
        label.add_css_class(class);
    }
    label
}

pub fn hero_kind(window: &relm4::adw::ApplicationWindow, kind: &str) -> gtk::Label {
    let label = label(kind, &["hero-kind"]);
    window
        .bind_property("default-height", &label, "visible")
        .transform_to(|_, h: i32| Some(!(1..=480).contains(&h)))
        .sync_create()
        .build();
    label
}

/// Keep a useful amount of the track list visible on short windows.
pub fn hero_title(window: &relm4::adw::ApplicationWindow, title: &str) -> gtk::Label {
    let heading = label(title, &["hero-title"]);
    heading.set_tooltip_text(Some(title));
    heading.set_wrap(true);
    heading.set_wrap_mode(gtk::pango::WrapMode::WordChar);
    heading.set_lines(2);
    window
        .bind_property("default-height", &heading, "css-classes")
        .transform_to(|_, h: i32| {
            Some(match h {
                1..=480 => glib::StrV::from(["hero-title", "compact"]),
                481..=640 => glib::StrV::from(["hero-title", "short"]),
                _ => glib::StrV::from(["hero-title"]),
            })
        })
        .sync_create()
        .build();
    heading
}

pub fn clock(seconds: f64) -> String {
    let total = seconds.max(0.) as u64;
    if total >= 3600 {
        format!("{}:{:02}:{:02}", total / 3600, total / 60 % 60, total % 60)
    } else {
        format!("{}:{:02}", total / 60, total % 60)
    }
}

/// "1 hr 5 min" style totals for collection headers.
pub fn total_duration(seconds: f64) -> String {
    let minutes = (seconds / 60.).round() as u64;
    if minutes >= 60 {
        format!("{} hr {} min", minutes / 60, minutes % 60)
    } else {
        format!("{minutes} min")
    }
}

pub fn count(n: usize, singular: &str) -> String {
    format!("{n} {singular}{}", if n == 1 { "" } else { "s" })
}

/// The same control shows album and artist membership, with a check as
/// well as a color change for the saved state.
pub fn library_action(label: &str, saved: bool) -> gtk::Button {
    let button = gtk::Button::new();
    button.add_css_class("pill");
    button.add_css_class("library-action");
    button.set_valign(gtk::Align::Center);
    if saved {
        button.add_css_class("saved");
        button.set_child(Some(
            &relm4::adw::ButtonContent::builder()
                .icon_name("object-select-symbolic")
                .label(label)
                .build(),
        ));
    } else {
        button.set_label(label);
    }
    button
}

pub fn icon_button(icon: &str, tooltip: &str) -> gtk::Button {
    let button = gtk::Button::from_icon_name(icon);
    button.set_tooltip_text(Some(tooltip));
    button.update_property(&[gtk::accessible::Property::Label(tooltip)]);
    button.add_css_class("flat");
    button.add_css_class("circular");
    button.set_valign(gtk::Align::Center);
    button.add_css_class("icon-action");
    button
}

// Some desktop themes supply a heart under a different symbolic name.
pub fn heart_icon() -> &'static str {
    if let Some(display) = gdk::Display::default() {
        let theme = gtk::IconTheme::for_display(&display);
        for name in [
            "emote-love-symbolic",
            "heart-filled-symbolic",
            "love-symbolic",
        ] {
            if theme.has_icon(name) {
                return name;
            }
        }
    }
    "emblem-favorite-symbolic"
}

/// Use shape as well as color to distinguish an existing like.
pub fn set_liked(button: &gtk::Button, liked: bool) {
    if liked {
        button.set_icon_name(heart_icon());
        button.add_css_class("liked");
    } else {
        const OUTLINE: &[u8] = br##"<svg xmlns="http://www.w3.org/2000/svg" width="18" height="18" viewBox="0 0 24 24"><path d="M12 21 3.8 12.8C-2 6.4 6.4-1.4 12 5.2c5.6-6.6 14 1.2 8.2 7.6Z" fill="none" stroke="#eee" stroke-width="2.2" stroke-linejoin="round"/></svg>"##;
        let icon = gio::BytesIcon::new(&glib::Bytes::from_static(OUTLINE));
        let image = gtk::Image::from_gicon(&icon);
        image.set_pixel_size(18);
        button.set_child(Some(&image));
        button.remove_css_class("liked");
    }
}

/// A native popover menu whose items emit `group.act(<op>)` string actions.
pub fn action_menu(
    sections: &[Vec<(String, String)>],
    group: &str,
    on_action: impl Fn(String) + 'static,
) -> gtk::MenuButton {
    let menu = gio::Menu::new();
    for section in sections.iter().filter(|s| !s.is_empty()) {
        let part = gio::Menu::new();
        for (text, op) in section {
            let item = gio::MenuItem::new(Some(text), None);
            item.set_action_and_target_value(Some(&format!("{group}.act")), Some(&op.to_variant()));
            part.append_item(&item);
        }
        if section
            .first()
            .is_some_and(|(_, op)| matches!(op.as_str(), "fresh" | "fewCollection"))
        {
            menu.append_submenu(Some("Shuffle with new songs"), &part);
        } else {
            menu.append_section(None, &part);
        }
    }
    let actions = gio::SimpleActionGroup::new();
    let act = gio::SimpleAction::new("act", Some(glib::VariantTy::STRING));
    act.connect_activate(move |_, value| {
        if let Some(op) = value.and_then(|v| v.get::<String>()) {
            on_action(op);
        }
    });
    actions.add_action(&act);
    let button = gtk::MenuButton::new();
    button.set_icon_name("view-more-symbolic");
    button.set_tooltip_text(Some("More options"));
    // A recycled track only needs its popover if the user opens the menu.
    button.set_create_popup_func(move |button| button.set_menu_model(Some(&menu)));
    button.insert_action_group(group, Some(&actions));
    button.add_css_class("flat");
    button.add_css_class("circular");
    button.set_valign(gtk::Align::Center);
    button.add_css_class("icon-action");
    button
}

/// JSON null and empty strings both mean "absent".
pub fn present(value: &Value) -> bool {
    !(value.is_null() || value.as_str().is_some_and(str::is_empty))
}

/// Mixed rows carry a non-song `browseKind`; only song rows enter the queue.
pub fn is_song(row: &Value) -> bool {
    row["browseKind"]
        .as_str()
        .is_none_or(|kind| kind == "songs")
}

/// Server-library songs; YouTube previews must be added before saving, downloading or deleting.
pub fn is_library_song(row: &Value) -> bool {
    is_song(row)
        && row["id"]
            .as_str()
            .is_some_and(|id| !id.is_empty() && !id.starts_with("yt:"))
}

/// The album or artist a library song belongs to, as a row the collection opener accepts.
pub fn album_link(song: &Value) -> Option<Value> {
    let id = song["albumId"]
        .as_str()
        .filter(|s| !s.is_empty() && is_library_song(song))?;
    let mut row = serde_json::json!({"id":id,"name":song["album"].as_str().unwrap_or("Album")});
    for key in ["coverArt", "artist"] {
        if present(&song[key]) {
            row[key] = song[key].clone();
        }
    }
    Some(row)
}
pub fn artist_link(song: &Value) -> Option<Value> {
    let id = song["artistId"]
        .as_str()
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .or_else(|| {
            song["candidate"]["artistBrowseId"]
                .as_str()
                .filter(|s| !s.is_empty())
                .map(|key| format!("ytartist:{key}"))
        })?;
    Some(serde_json::json!({"id":id,"name":song["artist"].as_str().unwrap_or("Artist")}))
}

/// Search filters narrow the core's ranked mixed sections, keeping order and section titles.
pub fn filter_search(rows: &[Value], sections: &Value, filter: &str) -> (Vec<Value>, Value) {
    let keep = |row: &Value| {
        let kind = row["browseKind"].as_str().unwrap_or("songs");
        let preview = row["id"].as_str().is_some_and(|id| id.starts_with("yt:"));
        match filter {
            "songs" => kind == "songs",
            "albums" => kind == "albums" || kind == "newAlbums",
            "artists" => kind == "artists",
            "library" => kind != "newAlbums" && !preview,
            _ => true,
        }
    };
    let mut ranges: Vec<(String, usize, usize)> = sections
        .as_array()
        .map(|list| {
            list.iter()
                .filter_map(|s| {
                    let start = s["start"].as_u64()? as usize;
                    let count = s["count"].as_u64()? as usize;
                    (start + count <= rows.len()).then(|| {
                        (
                            s["title"].as_str().unwrap_or("").to_owned(),
                            start,
                            start + count,
                        )
                    })
                })
                .collect()
        })
        .unwrap_or_default();
    if ranges.is_empty() {
        ranges.push((String::new(), 0, rows.len()));
    }
    let mut kept = vec![];
    let mut kept_sections = vec![];
    for (title, start, end) in ranges {
        let matches: Vec<Value> = rows[start..end]
            .iter()
            .filter(|r| keep(r))
            .cloned()
            .collect();
        if matches.is_empty() {
            continue;
        }
        {
            kept_sections
                .push(serde_json::json!({"title":title,"start":kept.len(),"count":matches.len()}));
        }
        kept.extend(matches);
    }
    (kept, Value::Array(kept_sections))
}

/// What the player says when an item cannot play. Never includes URLs or raw errors.
pub fn playback_failure(offline: bool, preview: bool, local: bool) -> &'static str {
    match (local, offline, preview) {
        (true, _, _) => "This offline copy couldn’t play. Connect to your server and try again.",
        (_, true, true) => "Previews need a connection to your server.",
        (_, true, false) => {
            "This song couldn’t play offline. Reconnect to your server and try again."
        }
        (_, false, true) => {
            "This preview couldn't be played. Try again, or add the song to your library."
        }
        _ => "This song couldn't be played. Check the connection and try again.",
    }
}

/// Keep the reader's place when a page is rebuilt with fresh data.
pub fn restore_scroll(adjustment: &gtk::Adjustment, value: f64) {
    adjustment.set_value(value);
    let handler: std::rc::Rc<std::cell::Cell<Option<glib::SignalHandlerId>>> = Default::default();
    let slot = handler.clone();
    let id = adjustment.connect_changed(move |adj| {
        if adj.upper() - adj.page_size() >= value {
            adj.set_value(value);
            if let Some(id) = slot.take() {
                adj.disconnect(id);
            }
        }
    });
    handler.set(Some(id));
    let adjustment = adjustment.downgrade();
    glib::timeout_add_local_once(std::time::Duration::from_millis(600), move || {
        if let (Some(adj), Some(id)) = (adjustment.upgrade(), handler.take()) {
            adj.disconnect(id);
        }
    });
}

/// Use the ListBox's native row activation for mouse, touch and keyboard.
pub fn activate(row: &gtk::ListBoxRow, callback: impl Fn() + 'static) {
    let actions = gio::SimpleActionGroup::new();
    let action = gio::SimpleAction::new("open", None);
    action.connect_activate(move |_, _| callback());
    actions.add_action(&action);
    row.insert_action_group("item", Some(&actions));
    row.set_action_name(Some("item.open"));
}

/// Make every row reachable through the native scrollbar and keyboard, while
/// only constructing GTK controls for items bound by the view. Unbinding also
/// detaches any popover or gesture that belonged to the old recording.
pub fn recycling_list<T: 'static>(
    items: impl IntoIterator<Item = T>,
    bind: impl Fn(&gtk::ListItem, &T) + 'static,
    activate: impl Fn(usize, &T) + 'static,
) -> gtk::ListView {
    let store = gio::ListStore::new::<glib::BoxedAnyObject>();
    for item in items {
        store.append(&glib::BoxedAnyObject::new(item));
    }
    let factory = gtk::SignalListItemFactory::new();
    factory.connect_bind(move |_, object| {
        let slot = object.downcast_ref::<gtk::ListItem>().unwrap();
        let item = slot.item().and_downcast::<glib::BoxedAnyObject>().unwrap();
        bind(slot, &item.borrow::<T>());
    });
    factory.connect_unbind(|_, object| {
        object
            .downcast_ref::<gtk::ListItem>()
            .unwrap()
            .set_child(gtk::Widget::NONE);
    });
    let model = gtk::NoSelection::new(Some(store));
    let list = gtk::ListView::new(Some(model), Some(factory));
    list.set_single_click_activate(true);
    // Keyboard navigation focuses GTK's list-item wrapper. The actual
    // content and its menu belong to the recording currently bound to it.
    let keys = gtk::EventControllerKey::new();
    keys.connect_key_pressed(move |controller, key, _, mods| {
        if menu_key(key, mods) {
            if let Some(menu) = controller
                .widget()
                .and_then(|list| list.focus_child())
                .and_then(|row| row.first_child())
                .and_then(|line| line.last_child())
                .and_downcast::<gtk::MenuButton>()
            {
                menu.popup();
                return glib::Propagation::Stop;
            }
        }
        glib::Propagation::Proceed
    });
    list.add_controller(keys);
    list.connect_activate(move |view, position| {
        if let Some(obj) = view
            .model()
            .and_then(|m| m.item(position))
            .and_downcast::<glib::BoxedAnyObject>()
        {
            activate(position as usize, &obj.borrow::<T>());
        }
    });
    list
}

fn menu_key(key: gdk::Key, mods: gdk::ModifierType) -> bool {
    key == gdk::Key::Menu || (key == gdk::Key::F10 && mods.contains(gdk::ModifierType::SHIFT_MASK))
}

pub fn context_menu(widget: &impl IsA<gtk::Widget>, button: &gtk::MenuButton) {
    let gesture = gtk::GestureClick::new();
    gesture.set_button(gdk::BUTTON_SECONDARY);
    let menu = button.downgrade();
    gesture.connect_pressed(move |g, _, _, _| {
        if let Some(menu) = menu.upgrade() {
            g.set_state(gtk::EventSequenceState::Claimed);
            menu.popup();
        }
    });
    widget.add_controller(gesture);
    let key = gtk::EventControllerKey::new();
    let menu = button.downgrade();
    key.connect_key_pressed(move |_, k, _, mods| {
        if menu_key(k, mods) {
            if let Some(menu) = menu.upgrade() {
                menu.popup();
                return glib::Propagation::Stop;
            }
        }
        glib::Propagation::Proceed
    });
    widget.add_controller(key);
}

pub fn chips(
    options: &[(&str, &str)],
    selected: &str,
    on_select: impl Fn(String) + Clone + 'static,
) -> gtk::Box {
    let group = gtk::Box::new(gtk::Orientation::Horizontal, 6);
    let mut first = None;
    for &(id, title) in options {
        let button = gtk::ToggleButton::with_label(title);
        button.add_css_class("chip");
        button.set_group(first.as_ref());
        if first.is_none() {
            first = Some(button.clone());
        }
        button.set_active(selected == id);
        let id = id.to_string();
        let on_select = on_select.clone();
        button.connect_toggled(move |b| {
            if b.is_active() {
                on_select(id.clone());
            }
        });
        group.append(&button);
    }
    group
}

pub fn matches(row: &Value, needle: &str) -> bool {
    let needle = crate::search::normalize_text(needle);
    needle.is_empty()
        || ["title", "name", "artist", "album", "value"]
            .iter()
            .any(|k| {
                row[*k]
                    .as_str()
                    .is_some_and(|text| crate::search::normalize_text(text).contains(&needle))
            })
}

pub fn clear(container: &gtk::Box) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
}

pub fn heading(text: &str) -> gtk::Label {
    let label = label(text, &["section-title"]);
    label.set_accessible_role(gtk::AccessibleRole::Heading);
    label
}

pub fn text_button(text: &str, action: impl Fn() + 'static) -> gtk::Button {
    let button = gtk::Button::with_label(text);
    button.add_css_class("pill");
    button.set_valign(gtk::Align::Center);
    button.connect_clicked(move |_| action());
    button
}

#[cfg(test)]
mod art_tests {
    use super::*;
    #[test]
    fn distinct_songs_can_share_an_art_request_without_losing_the_portrait_source() {
        let a = serde_json::json!({"id":"a", "coverArt":"front", "track":1});
        let b = serde_json::json!({"id":"b", "coverArt":"front", "track":2});
        assert_eq!(art_item(&a), art_item(&b));
        let mut other = b;
        other["artworkUrl"] = serde_json::json!("/preview");
        assert_ne!(art_item(&a), art_item(&other));
        let mut artist = other.clone();
        artist["browseKind"] = serde_json::json!("artists");
        assert_ne!(art_item(&other), art_item(&artist));
    }
    #[test]
    fn tint_prioritizes_vivid_art_and_preserves_text_contrast() {
        assert_eq!(
            header_color([[250, 0, 0, 0], [0, 0, 0, 255]].into_iter()),
            None
        );
        let [r, g, b] = header_color([[0, 250, 50, 255], [255; 4]].into_iter()).unwrap();
        assert!(g > r + 60 && g > b + 40);
        assert_eq!(header_color([[255; 4]].into_iter()), Some([94; 3]));
    }
}
