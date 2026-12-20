//! Desktop presentation of the native catalog. Each page can redraw its
//! contents without replacing a focused search field or a moving transport.
use super::{adw, gio, glib, gtk, json, songs, title, ui, App, Art, Msg, Value};
use adw::prelude::*;
use std::collections::HashSet;

// Append on demand so a large library doesn't create thousands of GTK menus
// or enqueue their artwork before the first visible row is usable.
const PAGE_ROWS: usize = 60;
const ORDER: &[(&str, &str)] = &[
    ("", "Original order"),
    ("added", "Recently added"),
    ("title", "Title"),
    ("artist", "Artist"),
    ("album", "Album"),
];

/// Concise source badge plus the full source wording for its tooltip.
fn search_source(item: &Value) -> (&'static str, &'static str) {
    if ui::is_library_song(item) {
        return ("Library", "Library song");
    }
    match item["candidate"]["source"].as_str() {
        Some("youtube") => ("YouTube", "YouTube video"),
        Some("ytmusic") => ("YouTube Music", "YouTube Music song"),
        _ => ("Song", "Song"),
    }
}

impl App {
    pub(super) fn render(&mut self, keep_scroll: bool) {
        self.hero_play.set(None);
        self.shortcuts.borrow_mut().clear();
        self.scroll.remove_css_class("art-tint");
        let adjustment = self.scroll.vadjustment();
        let offset = if keep_scroll { adjustment.value() } else { 0. };
        ui::clear(&self.body);
        for (class, on) in [
            ("home-view", self.page == "Home"),
            (
                "collection-view",
                matches!(self.page.as_str(), "Collection" | "Mix" | "Now Playing"),
            ),
            ("liked-view", self.page == "Liked Songs"),
            ("later-view", self.page == "Listen Later"),
        ] {
            if on {
                self.scroll.add_css_class(class);
            } else {
                self.scroll.remove_css_class(class);
            }
        }
        self.revealed = self.revealed.max(PAGE_ROWS);
        self.page_controls();
        if self.loading {
            let loading = gtk::Box::new(gtk::Orientation::Vertical, 10);
            loading.set_halign(gtk::Align::Center);
            loading.set_valign(gtk::Align::Center);
            loading.set_vexpand(true);
            let spinner = gtk::Spinner::new();
            spinner.start();
            spinner.set_size_request(36, 36);
            spinner.set_halign(gtk::Align::Center);
            loading.append(&spinner);
            let hint = match self.page.as_str() {
                "Search" => "Searching…",
                "Collection" if self.context["kind"] == "artists" => "Loading artist…",
                "Collection" => "Loading collection…",
                "Downloads" => "Checking downloads…",
                _ => "Loading your library…",
            };
            let caption = ui::label(hint, &["dim"]);
            caption.set_halign(gtk::Align::Center);
            loading.append(&caption);
            self.body.append(&loading);
        } else if self.page == "Home"
            && self.library.offline
            && self.library.snapshot.is_none()
            && self.rows.is_empty()
        {
            self.status_page(
                "network-offline-symbolic",
                "Your first sync needs a connection",
                "Connect to Tailscale to load your music. Saved songs will be available offline after they download.",
                Some(("Try again", Msg::Sync)),
            );
        } else if !self.status.is_empty() {
            self.status_page(
                "network-offline-symbolic",
                "Music is unavailable",
                &self.status,
                Some(("Try again", Msg::Sync)),
            );
        } else {
            match self.page.as_str() {
                "Home" => self.home(),
                "Browse" => self.browse(),
                "Now Playing" => self.player_page(),
                "Search" if !self.resolved() => self.search_results(),
                "Collection" if self.kind == "artist" => self.artist_page(),
                _ => self.collection(),
            }
        }
        if !self.loading {
            // A short cached page may not have the requested scroll range yet.
            let target =
                if self.extra["pending"] == true || self.extra["artistReleasesPending"] == true {
                    self.restore_scroll.unwrap_or(offset)
                } else {
                    self.restore_scroll.take().unwrap_or(offset)
                };
            if target > 0. {
                ui::restore_scroll(&adjustment, target);
            } else {
                adjustment.set_value(0.);
            }
        }
    }
    /// Compact, centered state used beneath a collection hero and on empty pages.
    fn empty_block(&self, icon: Option<&str>, heading: &str, detail: &str) -> gtk::Box {
        let block = gtk::Box::new(gtk::Orientation::Vertical, 10);
        block.set_halign(gtk::Align::Center);
        block.set_valign(gtk::Align::Center);
        block.set_hexpand(true);
        block.set_vexpand(true);
        if let Some(icon) = icon {
            let glyph = gtk::Image::from_icon_name(icon);
            glyph.set_pixel_size(36);
            glyph.set_halign(gtk::Align::Center);
            glyph.add_css_class("dim");
            block.append(&glyph);
        }
        let title = ui::heading(heading);
        title.set_halign(gtk::Align::Center);
        title.set_xalign(0.5);
        title.set_justify(gtk::Justification::Center);
        title.set_wrap(true);
        title.set_max_width_chars(36);
        block.append(&title);
        if !detail.is_empty() {
            let desc = ui::label(detail, &["dim"]);
            desc.set_halign(gtk::Align::Center);
            desc.set_xalign(0.5);
            desc.set_justify(gtk::Justification::Center);
            desc.set_wrap(true);
            desc.set_lines(3);
            desc.set_max_width_chars(48);
            block.append(&desc);
        }
        block
    }
    fn add_status_action(&self, block: &gtk::Box, text: &str, msg: Msg) {
        let input = self.input.clone();
        let button = ui::text_button(text, move || input.emit(msg.clone()));
        button.add_css_class("suggested-action");
        button.set_halign(gtk::Align::Center);
        block.append(&button);
    }
    fn status_page(&self, icon: &str, heading: &str, detail: &str, action: Option<(&str, Msg)>) {
        let block = self.empty_block(Some(icon), heading, detail);
        if let Some((text, msg)) = action {
            self.add_status_action(&block, text, msg);
        }
        self.body.append(&block);
    }

    fn page_controls(&mut self) {
        let search = self.page == "Search" && !self.query.is_empty() && !self.resolved();
        // An empty source list has nothing to narrow, so its Find/sort bar stays hidden.
        // A filter that merely matched nothing keeps the bar so it can be cleared.
        let can_find = !self.editing_order
            && !self.source_rows.is_empty()
            && (matches!(
                self.page.as_str(),
                "Liked Songs"
                    | "Mix"
                    | "Listen Later"
                    | "Downloads"
                    | "Songs"
                    | "Recent Songs"
                    | "Shelf"
            ) || self.page == "Collection" && self.context["kind"] == "playlists");
        let key = if search {
            format!("search:{}", self.search_filter)
        } else if can_find {
            format!("find:{}", self.page)
        } else {
            format!("plain:{}", self.page)
        };
        if self.page_bar_key == key {
            return;
        }
        self.page_bar_key = key;
        ui::clear(&self.page_bar);
        self.page_bar.set_visible(search || can_find);
        if search {
            let tx = self.input.clone();
            let filters = ui::chips(
                &[
                    ("all", "All"),
                    ("songs", "Songs"),
                    ("albums", "Albums"),
                    ("artists", "Artists"),
                    ("library", "In my library"),
                    ("youtube", "From YouTube"),
                ],
                &self.search_filter,
                move |id| tx.emit(Msg::SearchFilter(id)),
            );
            let strip = gtk::ScrolledWindow::builder()
                .hscrollbar_policy(gtk::PolicyType::Automatic)
                .vscrollbar_policy(gtk::PolicyType::Never)
                .propagate_natural_height(true)
                .hexpand(true)
                .child(&filters)
                .build();
            self.page_bar.append(&strip);
        } else if can_find {
            let entry = gtk::SearchEntry::new();
            entry.set_placeholder_text(Some(if self.page == "Downloads" {
                "Find a download"
            } else {
                "Find in this list"
            }));
            entry.set_tooltip_text(Some("Find in this list"));
            entry.set_search_delay(130);
            entry.set_hexpand(true);
            entry.set_text(&self.find);
            let tx = self.input.clone();
            entry.connect_search_changed(move |e| tx.emit(Msg::Find(e.text().into())));
            self.page_bar.append(&entry);
            let tx = self.input.clone();
            let sort = ui::action_menu(
                &[ORDER
                    .iter()
                    .filter(|(key, _)| !key.is_empty() || self.page != "Liked Songs")
                    .map(|(key, label)| (label.to_string(), key.to_string()))
                    .collect()],
                "tracksort",
                move |order| tx.emit(Msg::Sort(order)),
            );
            sort.remove_css_class("circular");
            sort.set_label(
                ORDER
                    .iter()
                    .find(|(key, _)| *key == self.sort)
                    .map(|r| r.1)
                    .unwrap_or("Sort"),
            );
            sort.set_always_show_arrow(true);
            sort.set_tooltip_text(Some("Sort this list"));
            self.page_bar.append(&sort);
        }
    }
    fn browse(&self) {
        self.body
            .append(&ui::label("Browse music", &["page-title"]));
        let list = gtk::ListBox::new();
        list.set_selection_mode(gtk::SelectionMode::None);
        list.add_css_class("boxed-list");
        for (page, label, icon) in [
            ("Songs", "All songs", "audio-x-generic-symbolic"),
            ("All Albums", "All albums", "media-optical-symbolic"),
            ("All Artists", "All artists", "avatar-default-symbolic"),
            ("Genres", "Genres", "view-grid-symbolic"),
            (
                "Recently Added",
                "Recently added albums",
                "document-new-symbolic",
            ),
            (
                "Recently Played",
                "Recently played albums",
                "document-open-recent-symbolic",
            ),
            (
                "Recent Collections",
                "Recent collections",
                "folder-recent-symbolic",
            ),
        ] {
            let row = adw::ActionRow::builder()
                .title(label)
                .activatable(true)
                .build();
            row.add_prefix(&gtk::Image::from_icon_name(icon));
            row.add_suffix(&gtk::Image::from_icon_name("go-next-symbolic"));
            let tx = self.input.clone();
            row.connect_activated(move |_| tx.emit(Msg::Page(page.into())));
            list.append(&row);
        }
        self.body.append(&list);
    }
    fn search_results(&self) {
        if self.query.trim().is_empty() {
            if self.recent_searches.is_empty() {
                self.status_page(
                    "system-search-symbolic",
                    "What do you want to hear?",
                    "Search for a song, album or artist, or paste a YouTube link.",
                    Some(("Browse music", Msg::Page("Browse".into()))),
                );
                return;
            }
            let header = gtk::Box::new(gtk::Orientation::Horizontal, 8);
            let title = ui::label("Recent searches", &["page-title"]);
            title.set_hexpand(true);
            header.append(&title);
            let tx = self.input.clone();
            let clear = ui::text_button("Clear all", move || {
                tx.emit(Msg::Recent(String::new(), true))
            });
            clear.add_css_class("flat");
            header.append(&clear);
            self.body.append(&header);
            for term in &self.recent_searches {
                let line = gtk::Box::new(gtk::Orientation::Horizontal, 8);
                let button = gtk::Button::new();
                button.add_css_class("flat");
                button.set_hexpand(true);
                button.set_child(Some(&ui::label(term, &["heading"])));
                let tx = self.input.clone();
                let text = term.clone();
                button.connect_clicked(move |_| tx.emit(Msg::Recent(text.clone(), false)));
                let remove = ui::icon_button("window-close-symbolic", &format!("Forget {term}"));
                let tx = self.input.clone();
                let text = term.clone();
                remove.connect_clicked(move |_| tx.emit(Msg::Recent(text.clone(), true)));
                line.append(&gtk::Image::from_icon_name("document-open-recent-symbolic"));
                line.append(&button);
                line.append(&remove);
                self.body.append(&line);
            }
            return;
        }
        let pending = self.extra["pending"] == true;
        if self.rows.is_empty() {
            if pending {
                let spinner = gtk::Spinner::new();
                spinner.set_size_request(28, 28);
                spinner.start();
                spinner.set_halign(gtk::Align::Center);
                self.body.append(&spinner);
                return;
            }
            let msg = if self.offline {
                "Only saved results are available offline."
            } else {
                "Try another spelling or change the filter."
            };
            let block = self.empty_block(Some("system-search-symbolic"), "No results", msg);
            if let Some(correction) = self.correction_button(true) {
                block.append(&correction);
            }
            if self.source_rows.is_empty() {
                if let Some(chips) = self.suggestion_chips() {
                    block.append(&chips);
                }
            }
            self.body.append(&block);
            return;
        }
        self.search_extras();
        self.body.append(&ui::heading("Top result"));
        self.body.append(&self.track_list(0, 1));
        let mut pos = 1;
        if let Some(title) = match self.search_filter.as_str() {
            "songs" => Some("More songs"),
            "albums" => Some("More albums"),
            "artists" => Some("More artists"),
            _ => None,
        }
        .filter(|_| self.rows.len() > 1)
        {
            self.body.append(&ui::heading(title));
            pos = self.rows.len().min(self.revealed);
            self.body.append(&self.track_list(1, pos - 1));
        }
        for section in songs(&self.extra["sections"]) {
            let start = section["start"].as_u64().unwrap_or_default() as usize;
            let end = start
                .saturating_add(section["count"].as_u64().unwrap_or_default() as usize)
                .min(self.rows.len())
                .min(self.revealed);
            if end <= pos {
                continue;
            }
            let heading = section["title"]
                .as_str()
                .filter(|s| !s.is_empty())
                .unwrap_or("More results");
            self.body.append(&ui::heading(heading));
            self.body.append(&self.track_list(pos, end - pos));
            pos = end;
        }
        if pos < self.rows.len().min(self.revealed) {
            self.body.append(&ui::heading("More results"));
            self.body.append(&self.track_list(pos, self.revealed - pos));
        }
        self.more();
        if pending {
            let spinner = gtk::Spinner::new();
            spinner.set_size_request(28, 28);
            spinner.start();
            spinner.set_halign(gtk::Align::Center);
            self.body.append(&spinner);
        }
    }
    fn correction_button(&self, centered: bool) -> Option<gtk::Button> {
        let correction = match &self.extra["correction"] {
            Value::String(text) => text.trim().to_owned(),
            Value::Object(pair) => [pair.get("artist"), pair.get("title")]
                .into_iter()
                .flatten()
                .filter_map(Value::as_str)
                .filter(|s| !s.is_empty())
                .collect::<Vec<_>>()
                .join(" "),
            _ => String::new(),
        };
        if correction.is_empty() || correction.to_lowercase() == self.query.trim().to_lowercase() {
            return None;
        }
        let label = gtk::Label::new(None);
        label.set_markup(&format!(
            "<span foreground=\"#b3b3b3\">Did you mean </span><span foreground=\"#1ed760\" weight=\"bold\">{}</span><span foreground=\"#b3b3b3\">?</span>",
            glib::markup_escape_text(&correction)
        ));
        label.set_wrap(true);
        label.set_max_width_chars(48);
        label.set_xalign(if centered { 0.5 } else { 0.0 });
        label.set_justify(if centered {
            gtk::Justification::Center
        } else {
            gtk::Justification::Left
        });
        let fix = gtk::Button::new();
        fix.set_child(Some(&label));
        fix.add_css_class("flat");
        fix.set_halign(if centered {
            gtk::Align::Center
        } else {
            gtk::Align::Start
        });
        let tx = self.input.clone();
        fix.connect_clicked(move |_| {
            tx.emit(Msg::Action(
                json!({"query":correction}),
                "suggestion".into(),
            ))
        });
        Some(fix)
    }
    fn suggestion_chips(&self) -> Option<gtk::FlowBox> {
        let mut seen = HashSet::new();
        let suggestions: Vec<String> = songs(&self.extra["suggestions"])
            .into_iter()
            .filter_map(|s| s.as_str().filter(|s| !s.is_empty()).map(str::to_owned))
            .filter(|s| seen.insert(s.clone()))
            .collect();
        if suggestions.is_empty() {
            return None;
        }
        let chips = gtk::FlowBox::new();
        chips.set_selection_mode(gtk::SelectionMode::None);
        chips.set_halign(gtk::Align::Center);
        chips.set_valign(gtk::Align::Center);
        chips.set_homogeneous(false);
        chips.set_max_children_per_line(4);
        chips.set_column_spacing(8);
        chips.set_row_spacing(8);
        for suggestion in suggestions {
            let b = gtk::Button::with_label(&suggestion);
            b.add_css_class("pill");
            b.set_valign(gtk::Align::Center);
            let tx = self.input.clone();
            b.connect_clicked(move |_| {
                tx.emit(Msg::Action(
                    json!({"query":suggestion}),
                    "suggestion".into(),
                ))
            });
            chips.insert(&b, -1);
        }
        Some(chips)
    }
    fn search_extras(&self) {
        if let Some(correction) = self.correction_button(false) {
            self.body.append(&correction);
        }
    }
    fn collection(&self) {
        if self.page == "Downloads" {
            self.download_header();
        } else if matches!(
            self.page.as_str(),
            "Collection" | "Liked Songs" | "Listen Later" | "Mix"
        ) || self.resolved()
        {
            self.hero();
        } else {
            self.body.append(&ui::label(&self.header, &["page-title"]));
        }
        if self.page == "Mix" {
            let tx = self.input.clone();
            let ids = self.context["ids"].clone();
            let buttons = ui::chips(
                &[("all", "Match all"), ("any", "Match any")],
                if self.context["all"] == true {
                    "all"
                } else {
                    "any"
                },
                move |key| {
                    tx.emit(Msg::Mix(
                        serde_json::from_value(ids.clone()).unwrap_or_default(),
                        key == "all",
                    ));
                },
            );
            self.body.append(&buttons);
        }
        if self.rows.is_empty() {
            let label = self.context["kind"] == "playlists";
            let (name, message) = if !self.find.is_empty() {
                ("No matches", "Try a different song, album or artist.")
            } else if label {
                (
                    "This label is empty",
                    "Find a song and choose Edit labels on it to add it here.",
                )
            } else {
                match self.page.as_str() {
                    "Liked Songs" => (
                        "No liked songs yet",
                        "Use the heart to keep your favorites here.",
                    ),
                    "Listen Later" => (
                        "Nothing waiting",
                        "Choose Listen Later from a song’s menu to hear it here.",
                    ),
                    "Mix" => (
                        "No songs in common",
                        "Switch to Match any to hear music from every selected label.",
                    ),
                    "Downloads" if self.progress.total > 0 && self.progress.paused => (
                        "Downloads paused",
                        "Choose Resume to continue saving songs to this desktop.",
                    ),
                    "Downloads" if self.progress.total > 0 => (
                        "Preparing offline music",
                        "Songs will appear here as they finish downloading.",
                    ),
                    "Downloads" => (
                        "No offline music yet",
                        "Songs you save to labels or albums download automatically.",
                    ),
                    "Recent Songs" => (
                        "No listening history yet",
                        "Songs you play will appear here.",
                    ),
                    _ => ("No music here yet", "Search for something to play."),
                }
            };
            if label {
                self.body.append(&self.collection_actions());
            }
            let action = (self.find.is_empty()
                && self.page != "Mix"
                && !(self.page == "Downloads" && self.progress.total > 0))
                .then_some(("Find music", Msg::Page("Search".into())));
            let block = self.empty_block(None, name, message);
            if let Some((text, msg)) = action {
                self.add_status_action(&block, text, msg);
            }
            self.body.append(&block);
            return;
        }
        if self.rows.iter().any(|r| self.row_kind(r) == "songs") {
            self.body.append(&self.collection_actions());
        }
        self.body.append(&self.track_list(0, self.revealed));
        self.more();
    }
    fn download_header(&self) {
        let line = gtk::Box::new(gtk::Orientation::Horizontal, 12);
        let heading = ui::label("Downloads", &["page-title"]);
        heading.set_hexpand(true);
        line.append(&heading);
        let paused = self.progress.paused;
        let total = self.progress.total;
        if total > 0 || paused {
            let tx = self.input.clone();
            let toggle = ui::text_button(if paused { "Resume" } else { "Pause" }, move || {
                tx.emit(Msg::PauseDownloads(!paused))
            });
            line.append(&toggle);
        }
        self.body.append(&line);
        let bytes = self.extra["readyBytes"].as_u64().unwrap_or(0);
        let folder = gio::File::for_path(glib::user_data_dir());
        let free = folder
            .query_filesystem_info("filesystem::free", gio::Cancellable::NONE)
            .ok()
            .map(|i| i.attribute_uint64("filesystem::free"));
        let ready = self.progress.ready;
        let status = if paused {
            "Downloads paused".to_owned()
        } else if self.progress.status == "Syncing your library" {
            "Downloading offline music".to_owned()
        } else {
            self.progress.status.clone()
        };
        let mut detail = vec![status];
        if total > 0 {
            detail.push(format!("{ready} of {total} songs"));
        }
        detail.push(format!("{} used", glib::format_size(bytes)));
        if let Some(space) = free {
            detail.push(format!("{} free", glib::format_size(space)));
        }
        detail.retain(|s| !s.is_empty());
        self.body.append(&ui::label(&detail.join(" · "), &["dim"]));
        if total > ready && total > 0 {
            let bar = gtk::ProgressBar::new();
            bar.set_fraction(ready as f64 / total as f64);
            self.body.append(&bar);
        }
    }
    fn hero(&self) {
        let kind = self.context["kind"].as_str().unwrap_or_default();
        let (art, category) = match self.page.as_str() {
            "Liked Songs" => (Art::Liked, "Your Library"),
            "Listen Later" => (Art::Later, "Your Library"),
            "Mix" => (Art::Playlist, "Label mix"),
            _ if self.resolved() => (
                Art::Playlist,
                if self.extra["kind"] == "album" {
                    "YouTube album"
                } else {
                    "YouTube playlist"
                },
            ),
            _ => (
                Art::for_kind(kind),
                match kind {
                    "playlists" => "Label",
                    "genres" => "Genre",
                    _ => "Album",
                },
            ),
        };
        let hero = gtk::Box::new(gtk::Orientation::Horizontal, 24);
        let fallback = if self.resolved() {
            self.rows.first().unwrap_or(&self.context)
        } else {
            &self.context
        };
        hero.append(&self.art.tile(fallback, art, 176, true));
        let text = gtk::Box::new(gtk::Orientation::Vertical, 8);
        text.set_valign(gtk::Align::Center);
        text.set_hexpand(true);
        let name = if self.resolved() {
            self.extra["title"].as_str().unwrap_or(category)
        } else {
            &self.header
        };
        if category != name {
            text.append(&ui::label(category, &["hero-kind"]));
        }
        let heading = ui::label(name, &["hero-title"]);
        heading.set_tooltip_text(Some(name));
        heading.set_wrap(true);
        heading.set_lines(2);
        text.append(&heading);
        let mut facts = vec![];
        if self.page == "Mix" {
            let ids = songs(&self.context["ids"]);
            let names: Vec<_> = self
                .playlists
                .iter()
                .filter(|r| ids.contains(&r["id"]))
                .map(title)
                .collect();
            facts.push(names.join(" + "));
            facts.push(
                if self.context["all"] == true {
                    "Match all: songs in every selected label"
                } else {
                    "Match any: songs in any selected label"
                }
                .to_owned(),
            );
        }
        if let Some(artist) = self.context["artist"].as_str().filter(|s| !s.is_empty()) {
            facts.push(artist.to_owned());
        }
        if let Some(year) = self.context["year"].as_i64().filter(|n| *n > 0) {
            facts.push(year.to_string());
        }
        facts.push(ui::count(self.source_rows.len(), "song"));
        let duration = self
            .source_rows
            .iter()
            .filter_map(|r| r["duration"].as_f64())
            .sum::<f64>();
        if duration >= 60. {
            facts.push(ui::total_duration(duration));
        }
        if self.page == "Listen Later" {
            facts.push("Streams only; add a label to save offline".to_owned());
        }
        let detail = facts.join(" · ");
        let meta = ui::label(&detail, &["hero-meta"]);
        meta.set_tooltip_text(Some(&detail));
        text.append(&meta);
        hero.append(&text);
        self.body.append(&hero);
    }
    fn playing_here(&self) -> bool {
        let context = self.play_context();
        !self.current_id.is_empty()
            && context.is_object()
            && self.play_source["kind"] == context["kind"]
            && if context["id"].is_string() {
                self.play_source["id"] == context["id"]
            } else {
                self.play_source["name"] == context["name"]
            }
    }
    pub(super) fn toggle_collection(&mut self) -> bool {
        if !self.playing_here() {
            return false;
        }
        if self.playing {
            self.set_playing(false);
        } else if self.play_source["artistMode"].is_string()
            || self
                .rows
                .iter()
                .chain(self.extra["artistSongs"].as_array().into_iter().flatten())
                .any(|r| r["id"] == self.current_id)
        {
            self.set_playing(true);
        } else {
            return false;
        }
        true
    }
    pub(super) fn sync_hero_play(&self) {
        let Some(play) = self.hero_play.upgrade() else {
            return;
        };
        let here = self.playing_here();
        let (icon, verb) = if here && self.playing {
            ("media-playback-pause-symbolic", "Pause")
        } else if !here && (self.context["kind"] == "playlists" || self.page == "Liked Songs") {
            ("media-playlist-shuffle-symbolic", "Shuffle")
        } else {
            ("media-playback-start-symbolic", "Play")
        };
        let label = format!("{verb} {}", self.header);
        if play.tooltip_text().as_deref() != Some(&label) {
            play.set_icon_name(icon);
            play.set_tooltip_text(Some(&label));
            play.update_property(&[gtk::accessible::Property::Label(&label)]);
        }
        play.set_sensitive(
            !self.rows.is_empty()
                || self.extra["artistSongs"]
                    .as_array()
                    .is_some_and(|s| !s.is_empty())
                || (here && (self.playing || self.play_source["artistMode"].is_string())),
        );
    }
    pub(super) fn collection_button(&self, message: Msg) -> gtk::Button {
        let play = gtk::Button::new();
        play.add_css_class("play-hero");
        play.add_css_class("circular");
        play.set_valign(gtk::Align::Center);
        self.hero_play.set(Some(&play));
        self.sync_hero_play();
        let tx = self.input.clone();
        play.connect_clicked(move |_| tx.emit(message.clone()));
        play
    }
    fn collection_actions(&self) -> gtk::Box {
        let bar = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        if self.editing_order {
            let hint = ui::label(
                "Drag a song or use the arrows to change the order.",
                &["dim"],
            );
            hint.set_hexpand(true);
            hint.set_wrap(true);
            bar.append(&hint);
            let tx = self.input.clone();
            let done = ui::text_button("Done", move || tx.emit(Msg::EditOrder(false)));
            done.add_css_class("suggested-action");
            bar.append(&done);
            return bar;
        }
        if self.selecting {
            let tx = self.input.clone();
            let label = if self
                .rows
                .iter()
                .filter(|r| ui::is_song(r))
                .all(|r| self.selected.contains(r["id"].as_str().unwrap_or("")))
            {
                "Select none"
            } else {
                "Select all"
            };
            bar.append(&ui::text_button(label, move || tx.emit(Msg::SelectAll)));
            let tx = self.input.clone();
            let chosen: Vec<_> = self
                .rows
                .iter()
                .filter(|r| self.selected.contains(r["id"].as_str().unwrap_or("")))
                .cloned()
                .collect();
            let add = ui::text_button(
                &format!("Label {}", ui::count(chosen.len(), "song")),
                move || tx.emit(Msg::Pick(chosen.clone(), false)),
            );
            add.add_css_class("suggested-action");
            add.set_sensitive(!self.selected.is_empty());
            bar.append(&add);
            let tx = self.input.clone();
            bar.append(&ui::text_button("Done", move || {
                tx.emit(Msg::Select(false))
            }));
            return bar;
        }
        let kind = self.context["kind"].as_str().unwrap_or_default();
        let shuffled = kind == "playlists" || self.page == "Liked Songs";
        let mut menu = vec![];
        if !self.rows.is_empty() {
            bar.append(&self.collection_button(Msg::PlayCollection));
            if !shuffled {
                let shuffle = ui::icon_button("media-playlist-shuffle-symbolic", "Shuffle play");
                let tx = self.input.clone();
                shuffle.connect_clicked(move |_| tx.emit(Msg::ShuffleList("off".into())));
                bar.append(&shuffle);
            }
            if matches!(kind, "albums" | "newAlbums") {
                let saved = self.is_saved_album(&self.context);
                let button = if saved {
                    let button = gtk::Button::new();
                    button.set_child(Some(
                        &adw::ButtonContent::builder()
                            .icon_name("object-select-symbolic")
                            .label("Saved")
                            .build(),
                    ));
                    button.add_css_class("pill");
                    button.add_css_class("liked");
                    button.set_tooltip_text(Some("Remove saved album"));
                    button
                        .update_property(&[gtk::accessible::Property::Label("Remove saved album")]);
                    button
                } else {
                    ui::icon_button("folder-music-symbolic", "Save album")
                };
                button.set_valign(gtk::Align::Center);
                let tx = self.input.clone();
                let item = self.context.clone();
                button.connect_clicked(move |_| {
                    tx.emit(Msg::Action(
                        item.clone(),
                        if saved { "unsaveAlbum" } else { "saveAlbum" }.into(),
                    ))
                });
                bar.append(&button);
            }
            let tx = self.input.clone();
            let labels = ui::icon_button("list-add-symbolic", "Add all songs to labels");
            labels.connect_clicked(move |_| tx.emit(Msg::Action(Value::Null, "allLabels".into())));
            bar.append(&labels);
            menu.push(vec![
                ("Play next".into(), "nextAll".into()),
                ("Add to queue".into(), "queueAll".into()),
            ]);
            let mut edit = vec![("Select songs".into(), "select".into())];
            if kind == "playlists" && self.context["readonly"] != true && self.source_rows.len() > 1
            {
                edit.push(("Edit order".into(), "editOrder".into()));
            }
            menu.push(edit);
            menu.push(vec![
                ("A few new songs".into(), "fresh".into()),
                ("Lots of new songs".into(), "dense".into()),
            ]);
        }
        if kind == "playlists" && self.context["readonly"] != true {
            menu.push(vec![
                ("Rename label".into(), "rename".into()),
                ("Delete label".into(), "deleteLabel".into()),
            ]);
        }
        if !menu.is_empty() {
            let more = self.item_menu(&self.context, &menu);
            more.set_tooltip_text(Some("Collection options"));
            bar.append(&more);
        }
        bar
    }
    pub(super) fn select_all(&mut self) {
        let ids: HashSet<_> = self
            .rows
            .iter()
            .filter(|r| ui::is_song(r))
            .filter_map(|r| r["id"].as_str().map(str::to_owned))
            .collect();
        self.selected = if self.selected == ids {
            HashSet::new()
        } else {
            ids
        };
        self.render(true);
    }
    fn more(&self) {
        if self.revealed < self.rows.len() {
            let tx = self.input.clone();
            let more = ui::text_button("Show more", move || tx.emit(Msg::More));
            more.set_halign(gtk::Align::Center);
            self.body.append(&more);
        }
    }
    pub(super) fn reveal_more(&mut self) {
        self.revealed += PAGE_ROWS;
        self.render(true);
    }

    fn row_kind<'a>(&'a self, row: &'a Value) -> &'a str {
        row["browseKind"]
            .as_str()
            .or(row["kind"].as_str().filter(|k| {
                matches!(
                    *k,
                    "albums" | "artists" | "playlists" | "newAlbums" | "liked"
                )
            }))
            .unwrap_or_else(|| match self.kind.as_str() {
                "albums" | "artists" | "playlists" | "genres" | "newAlbums" => &self.kind,
                _ => "songs",
            })
    }
    // A download finishing should never replace the row under the pointer,
    // steal keyboard focus or close a menu on the current page.
    pub(super) fn refresh_download_icons(&self) {
        fn update(root: &gtk::Widget, ready: &HashSet<String>) {
            let mut child = root.first_child();
            while let Some(widget) = child {
                if let Some(id) = widget.widget_name().strip_prefix("offline:") {
                    widget.set_visible(ready.contains(id));
                } else {
                    update(&widget, ready);
                }
                child = widget.next_sibling();
            }
        }
        update(self.body.upcast_ref(), &self.downloaded);
    }
    pub(super) fn track_list(&self, start: usize, count: usize) -> gtk::ListBox {
        let list = gtk::ListBox::new();
        list.set_selection_mode(gtk::SelectionMode::None);
        list.add_css_class("track-list");
        let end = start.saturating_add(count).min(self.rows.len());
        let slice = &self.rows[start.min(end)..end];
        for (offset, item) in slice.iter().enumerate() {
            let index = start + offset;
            let kind = self.row_kind(item);
            let top = self.page == "Search" && !self.resolved() && index == 0;
            let row = gtk::ListBoxRow::new();
            let line = gtk::Box::new(gtk::Orientation::Horizontal, 12);
            let name = title(item);
            let id = item["id"].as_str().unwrap_or("");
            let album = matches!(self.context["kind"].as_str(), Some("albums" | "newAlbums"));
            let song = kind == "songs";
            let tx = self.input.clone();
            row.update_property(&[gtk::accessible::Property::Label(name)]);
            if top {
                row.add_css_class("top-result");
            }
            if song {
                if self.editing_order {
                    row.set_activatable(false);
                    line.append(&self.label_handle(&row, item, index));
                } else if self.page == "Search" && !self.resolved() {
                    // Preserve the selected recording even if another search batch
                    // changes the row order before the event is dispatched.
                    let song = item.clone();
                    ui::activate(&row, move || tx.emit(Msg::SearchSong(song.clone())));
                } else {
                    ui::activate(&row, move || tx.emit(Msg::PlayAt(index)));
                }
                if self.selecting {
                    let check = gtk::CheckButton::new();
                    check.set_can_target(false);
                    check.set_focusable(false);
                    check.set_active(self.selected.contains(id));
                    line.append(&check);
                } else if album {
                    let n = item["track"]
                        .as_u64()
                        .filter(|n| *n > 0)
                        .unwrap_or((index + 1) as u64);
                    let number = ui::label(&n.to_string(), &["dim", "numeric"]);
                    number.set_xalign(1.);
                    number.set_width_chars(3);
                    line.append(&number);
                }
            } else {
                let mut target = item.clone();
                target["kind"] = json!(kind);
                let dest = kind.to_owned();
                ui::activate(&row, move || {
                    tx.emit(Msg::Open(dest.clone(), target.clone()))
                });
            }
            if !album || !song {
                let art = if kind == "liked" {
                    Art::Liked
                } else {
                    Art::for_kind(kind)
                };
                line.append(&self.art.tile(
                    item,
                    art,
                    if top {
                        96
                    } else if song {
                        44
                    } else {
                        52
                    },
                    true,
                ));
            }
            let text = gtk::Box::new(gtk::Orientation::Vertical, 3);
            text.set_valign(gtk::Align::Center);
            text.set_hexpand(true);
            let heading = ui::label(name, &["track-title"]);
            if song {
                heading.set_widget_name(&format!("track:{id}"));
                if id == self.current_id {
                    heading.add_css_class("now-playing");
                }
            }
            if song && self.page == "Search" && !self.resolved() {
                let title_line = gtk::Box::new(gtk::Orientation::Horizontal, 8);
                title_line.set_hexpand(true);
                title_line.append(&heading);
                let (badge, description) = search_source(item);
                let source = ui::label(badge, &["badge"]);
                source.set_ellipsize(gtk::pango::EllipsizeMode::None);
                source.set_valign(gtk::Align::Center);
                source.set_xalign(0.5);
                source.set_tooltip_text(Some(description));
                title_line.append(&source);
                text.append(&title_line);
            } else {
                text.append(&heading);
            }
            let mut facts = vec![];
            match kind {
                "albums" | "newAlbums" => facts.push("Album".to_string()),
                "artists" => facts.push("Artist".to_string()),
                "playlists" => facts.push("Label".to_string()),
                "genres" => facts.push("Genre".to_string()),
                _ => {}
            }
            if let Some(artist) = item["artist"].as_str().filter(|s| !s.is_empty()) {
                facts.push(artist.to_string());
            }
            if song && !album {
                if let Some(name) = item["album"].as_str().filter(|s| !s.is_empty()) {
                    facts.push(name.into());
                }
            }
            if !song {
                if let Some(y) = item["year"].as_u64().filter(|n| *n > 0) {
                    facts.push(y.to_string());
                }
                if let Some(n) = item["songCount"].as_u64() {
                    facts.push(ui::count(n as usize, "song"));
                }
            }
            if !facts.is_empty() {
                text.append(&ui::label(&facts.join(" · "), &["dim", "caption"]));
            }
            line.append(&text);
            if song {
                if item["candidate"]["explicit"] == true || item["explicitStatus"] == "explicit" {
                    let explicit = ui::label("E", &["badge"]);
                    explicit.set_tooltip_text(Some("Explicit"));
                    line.append(&explicit);
                }
                if self.page != "Downloads" && !id.starts_with("yt:") {
                    let icon = gtk::Image::from_icon_name("folder-download-symbolic");
                    icon.set_widget_name(&format!("offline:{id}"));
                    icon.set_visible(self.downloaded.contains(id));
                    icon.add_css_class("downloaded");
                    icon.set_tooltip_text(Some("Available offline"));
                    line.append(&icon);
                }
                let duration = item["duration"].as_f64().unwrap_or(0.);
                let time = ui::label(
                    &if duration > 0. {
                        ui::clock(duration)
                    } else {
                        String::new()
                    },
                    &["dim", "caption", "numeric"],
                );
                time.set_width_chars(5);
                time.set_xalign(1.);
                line.append(&time);
                if self.editing_order {
                    for (label, icon, op, enabled) in [
                        ("Move up", "go-up-symbolic", "moveUp", index > 0),
                        (
                            "Move down",
                            "go-down-symbolic",
                            "moveDown",
                            index + 1 < self.rows.len(),
                        ),
                    ] {
                        let button = ui::icon_button(icon, &format!("{label} in label: {name}"));
                        button.set_sensitive(enabled);
                        let tx = self.input.clone();
                        let target = item.clone();
                        button.connect_clicked(move |_| {
                            tx.emit(Msg::Action(target.clone(), op.into()))
                        });
                        line.append(&button);
                    }
                } else if !self.selecting {
                    let labels =
                        ui::icon_button("list-add-symbolic", &format!("Edit labels for {name}"));
                    let tx = self.input.clone();
                    let saved = item.clone();
                    labels.connect_clicked(move |_| tx.emit(Msg::Pick(vec![saved.clone()], false)));
                    line.append(&labels);
                }
            }
            if !self.selecting && !self.editing_order {
                let menu = if song {
                    self.song_menu(item)
                } else {
                    self.collection_menu(item, kind)
                };
                if !menu.is_empty() {
                    let mut target = item.clone();
                    if !song {
                        target["kind"] = json!(kind);
                    }
                    let button = self.item_menu(&target, &menu);
                    ui::context_menu(&row, &button);
                    line.append(&button);
                }
            }
            row.set_child(Some(&line));
            list.append(&row);
        }
        list
    }
    pub(super) fn now_playing(&mut self) {
        if self.current_id.is_empty() {
            return;
        }
        if self.page == "Now Playing" {
            self.history(false);
        } else {
            self.navigate("Now Playing".into(), Value::Null, true);
        }
    }
    fn player_page(&self) {
        if self.current_id.is_empty() {
            self.status_page(
                "audio-x-generic-symbolic",
                "Nothing playing",
                "Choose a song to start listening.",
                Some(("Home", Msg::Page("Home".into()))),
            );
            return;
        }
        let center = gtk::Box::new(gtk::Orientation::Vertical, 17);
        center.set_halign(gtk::Align::Center);
        center.set_valign(gtk::Align::Center);
        center.set_vexpand(true);
        let source = self.play_source["name"].as_str().unwrap_or("Search");
        let title = match self.play_source["kind"].as_str() {
            Some("songRadio") => format!("Radio from {source}"),
            _ if self.play_source["artistMode"] == "radio" => format!("{source} Radio"),
            _ => format!("Playing from {source}"),
        };
        let origin = ui::label(&title, &["player-source"]);
        origin.set_halign(gtk::Align::Center);
        center.append(&origin);
        let cover = self.art.tile(&self.current, Art::Song, 360, true);
        cover.set_halign(gtk::Align::Center);
        center.append(&cover);
        let names = gtk::Box::new(gtk::Orientation::Vertical, 3);
        let name = ui::label(&self.title, &["player-track"]);
        name.set_max_width_chars(28);
        name.set_wrap(true);
        name.set_lines(2);
        name.set_xalign(0.5);
        name.set_tooltip_text(Some(&self.title));
        names.append(&name);
        for (value, op, link) in [
            (&self.artist[..], "artist", ui::artist_link(&self.current)),
            (
                self.current["album"].as_str().unwrap_or(""),
                "album",
                ui::album_link(&self.current),
            ),
        ] {
            if value.is_empty() {
                continue;
            }
            let label = ui::label(
                value,
                &[if op == "artist" {
                    "player-artist"
                } else {
                    "dim"
                }],
            );
            label.set_xalign(0.5);
            label.set_max_width_chars(45);
            if link.is_some() {
                let tx = self.input.clone();
                let button = gtk::Button::new();
                button.set_child(Some(&label));
                button.set_halign(gtk::Align::Center);
                button.add_css_class("flat");
                button.set_tooltip_text(Some(if op == "artist" {
                    "Go to artist"
                } else {
                    "Go to album"
                }));
                button.connect_clicked(move |_| tx.emit(Msg::Action(Value::Null, op.into())));
                names.append(&button);
            } else {
                names.append(&label);
            }
        }
        center.append(&names);
        let actions = gtk::Box::new(gtk::Orientation::Horizontal, 6);
        actions.set_halign(gtk::Align::Center);
        let tx = self.input.clone();
        let radio = ui::text_button("Start Radio", move || {
            tx.emit(Msg::Action(Value::Null, "songRadio".into()))
        });
        actions.append(&radio);
        let tx = self.input.clone();
        let labels = ui::text_button("Edit labels", move || {
            tx.emit(Msg::Action(Value::Null, "labels".into()))
        });
        actions.append(&labels);
        actions.append(&self.item_menu(&self.current, &self.song_menu(&self.current)));
        center.append(&actions);
        self.body.append(&center);
    }
}
