//! Persistent library navigation. Filtering here never interrupts an open
//! album, a search, or the playback context.
use super::{
    json, liked_context, offline::Progress, parse, songs, title, ui, App, Art, Msg, Value,
};
use relm4::{adw, adw::prelude::*, gtk, Sender};

pub(super) struct Sidebar {
    pub root: adw::BreakpointBin,
    home: gtk::Button,
    items: gtk::ListBox,
    mix: gtk::Button,
    sort: gtk::MenuButton,
    downloads: gtk::Button,
    filter: String,
    order: String,
    pub(super) text: String,
}
fn nav_button(icon: &str, label: &str) -> gtk::Button {
    let b = gtk::Button::new();
    let line = gtk::Box::new(gtk::Orientation::Horizontal, 12);
    let glyph = gtk::Image::from_icon_name(icon);
    glyph.set_pixel_size(19);
    line.append(&glyph);
    line.append(&ui::label(label, &["heading"]));
    b.set_child(Some(&line));
    b.set_tooltip_text(Some(label));
    b.add_css_class("flat");
    b.add_css_class("navigation-button");
    b
}
impl Sidebar {
    pub(super) fn new(tx: &Sender<Msg>) -> Self {
        let root = gtk::Box::new(gtk::Orientation::Vertical, 6);
        root.set_vexpand(true);
        root.add_css_class("library");
        let home = nav_button("go-home-symbolic", "Home");
        let input = tx.clone();
        home.connect_clicked(move |_| input.emit(Msg::Page("Home".into())));
        let navigation = gtk::Box::new(gtk::Orientation::Horizontal, 6);
        home.set_hexpand(true);
        navigation.append(&home);
        root.append(&navigation);

        let controls = gtk::Box::new(gtk::Orientation::Vertical, 6);
        let heading = gtk::Box::new(gtk::Orientation::Horizontal, 2);
        let label = ui::label("Your Library", &["section-heading"]);
        label.set_hexpand(true);
        label.set_margin_start(12);
        heading.append(&label);
        let plus = ui::icon_button("list-add-symbolic", "New label");
        let input = tx.clone();
        plus.connect_clicked(move |_| input.emit(Msg::Action(Value::Null, "newLabel".into())));
        heading.append(&plus);
        controls.append(&heading);

        let input = tx.clone();
        let filters = ui::chips(
            &[
                ("playlists", "Labels"),
                ("albums", "Albums"),
                ("artists", "Artists"),
            ],
            "playlists",
            move |key| input.emit(Msg::LibraryView("filter".into(), key)),
        );
        filters.set_margin_start(6);
        controls.append(&filters);
        let tools = gtk::Box::new(gtk::Orientation::Horizontal, 2);
        let search = gtk::SearchEntry::new();
        search.set_placeholder_text(Some("Search your library"));
        search.set_tooltip_text(Some("Search your library"));
        search.set_search_delay(100);
        search.set_margin_start(6);
        search.set_margin_end(6);
        let input = tx.clone();
        search.connect_search_changed(move |e| {
            input.emit(Msg::LibraryView("text".into(), e.text().to_string()))
        });
        let reveal = gtk::Revealer::new();
        reveal.set_child(Some(&search));
        let toggle = gtk::ToggleButton::new();
        toggle.set_icon_name("system-search-symbolic");
        toggle.set_tooltip_text(Some("Search your library"));
        toggle.add_css_class("flat");
        toggle.add_css_class("circular");
        toggle.set_margin_end(10);
        let entry = search.clone();
        let bar = reveal.clone();
        toggle.connect_toggled(move |b| {
            bar.set_reveal_child(b.is_active());
            if b.is_active() {
                entry.grab_focus();
            } else {
                entry.set_text("");
            }
        });
        let weak = toggle.downgrade();
        search.connect_stop_search(move |_| {
            if let Some(b) = weak.upgrade() {
                b.set_active(false);
            }
        });
        tools.append(&toggle);
        let input = tx.clone();
        let sort = ui::action_menu(
            &[vec![
                ("Recently played".into(), "recent".into()),
                ("Recently added".into(), "added".into()),
                ("Alphabetical".into(), "name".into()),
            ]],
            "order",
            move |v| input.emit(Msg::LibraryView("order".into(), v)),
        );
        sort.set_tooltip_text(Some("Sort your library"));
        sort.remove_css_class("circular");
        sort.set_label("Recents");
        sort.set_always_show_arrow(true);
        tools.append(&sort);
        let mix = gtk::Button::with_label("Mix");
        mix.add_css_class("chip");
        mix.set_valign(gtk::Align::Center);
        mix.set_margin_end(6);
        mix.set_tooltip_text(Some("Combine labels"));
        mix.set_halign(gtk::Align::End);
        mix.set_hexpand(true);
        let input = tx.clone();
        mix.connect_clicked(move |_| input.emit(Msg::Mix(vec![], true)));
        tools.append(&mix);
        controls.append(&tools);
        controls.append(&reveal);
        root.append(&controls);
        let items = gtk::ListBox::new();
        items.add_css_class("library-list");
        items.set_margin_bottom(8);
        items.set_selection_mode(gtk::SelectionMode::None);
        let content = gtk::Box::new(gtk::Orientation::Vertical, 6);
        content.append(&items);
        let scroll = gtk::ScrolledWindow::builder()
            .child(&content)
            .vexpand(true)
            .hscrollbar_policy(gtk::PolicyType::Never)
            .build();
        root.append(&scroll);
        let downloads = nav_button("folder-download-symbolic", "Downloads");
        downloads.set_hexpand(true);
        let input = tx.clone();
        downloads.connect_clicked(move |_| input.emit(Msg::Page("Downloads".into())));
        root.append(&downloads);

        // A folded overlay sidebar still participates in the window's
        // minimum size. Let its controls share the list's one scroll area
        // when there is too little room above the player to keep them fixed.
        let bin = adw::BreakpointBin::new();
        bin.set_size_request(264, 170);
        bin.set_vexpand(true);
        bin.set_child(Some(&root));
        let short =
            adw::Breakpoint::new(adw::BreakpointCondition::parse("max-height: 410sp").unwrap());
        short.add_setter(&heading, "visible", Some(&false.to_value()));
        let show_search = {
            let items = items.downgrade();
            move || {
                if let Some(row) = items.upgrade().and_then(|items| items.first_child()) {
                    reveal_row(&row);
                }
            }
        };
        let show = show_search.clone();
        let reopen = show_search.clone();
        search.connect_map(move |entry| {
            if !entry.text().is_empty() {
                reopen();
            }
        });
        let compact = content.downgrade();
        reveal.connect_child_revealed_notify(move |bar| {
            if bar.is_child_revealed() && compact.upgrade().is_some_and(|c| bar.is_ancestor(&c)) {
                show();
            }
        });
        let move_controls = {
            let downloads = downloads.clone();
            move |compact: bool| {
                let focus = root
                    .root()
                    .and_then(|window| window.focus())
                    .filter(|w| w.is_ancestor(&controls));
                let caret = search.position();
                let selection = search.selection_bounds().unwrap_or((caret, caret));
                if compact {
                    root.remove(&downloads);
                    navigation.append(&downloads);
                    heading.remove(&plus);
                    tools.append(&plus);
                    root.remove(&controls);
                    content.prepend(&controls);
                    if reveal.is_child_revealed() {
                        show_search();
                    }
                } else {
                    let adjustment = scroll.vadjustment();
                    let top = adjustment.value() - f64::from(controls.height() + content.spacing());
                    navigation.remove(&downloads);
                    root.append(&downloads);
                    tools.remove(&plus);
                    heading.append(&plus);
                    content.remove(&controls);
                    root.insert_child_after(&controls, Some(&navigation));
                    adjustment.set_value(top.max(0.));
                }
                if let Some(widget) = focus {
                    widget.grab_focus();
                    if widget.is_ancestor(&search) {
                        search.select_region(selection.0, selection.1);
                    }
                }
            }
        };
        let collapse = move_controls.clone();
        short.connect_apply(move |_| collapse(true));
        short.connect_unapply(move |_| move_controls(false));
        bin.add_breakpoint(short);
        Self {
            root: bin,
            home,
            items,
            sort,
            mix,
            downloads,
            filter: "playlists".into(),
            order: "recent".into(),
            text: String::new(),
        }
    }
    pub(super) fn update_downloads(&self, p: &Progress) {
        let info = if p.total > 0 {
            format!("{} · {} of {} songs", p.status, p.ready, p.total)
        } else {
            p.status.clone()
        };
        self.downloads
            .set_tooltip_text(Some(if info.is_empty() { "Downloads" } else { &info }));
    }
}

// Search results, new labels and the compact controls can all move before
// the viewport has its new height. Reveal the real row after allocation.
fn reveal_row(row: &gtk::Widget) {
    row.add_tick_callback(|row, _| {
        let weak = row.downgrade();
        gtk::glib::idle_add_local_once(move || {
            let Some(row) = weak.upgrade().filter(|w| w.is_mapped()) else {
                return;
            };
            if let Some(view) = row
                .ancestor(gtk::Viewport::static_type())
                .and_downcast::<gtk::Viewport>()
            {
                view.scroll_to(&row, None);
            }
        });
        gtk::glib::ControlFlow::Break
    });
}

impl App {
    pub(super) fn change_sidebar(&mut self, key: &str, value: String) {
        match key {
            "filter" => self.sidebar.filter = value,
            "order" => self.sidebar.order = value,
            "text" => self.sidebar.text = value,
            _ => return,
        }
        self.build_sidebar();
        if !self.sidebar.text.is_empty() {
            if let Some(row) = self.sidebar.items.first_child() {
                reveal_row(&row);
            }
        }
    }
    pub(super) fn select_sidebar(&self) {
        let set = |widget: &gtk::Widget, on: bool| {
            if on {
                widget.add_css_class("current-page");
            } else {
                widget.remove_css_class("current-page");
            }
        };
        set(self.sidebar.home.upcast_ref(), self.page == "Home");
        set(
            self.sidebar.downloads.upcast_ref(),
            self.page == "Downloads",
        );
        let name = match self.page.as_str() {
            "Liked Songs" => "liked:liked".to_owned(),
            "Listen Later" => "later:later".to_owned(),
            "Collection" => format!(
                "{}:{}",
                self.context["kind"].as_str().unwrap_or(""),
                self.context["id"].as_str().unwrap_or("")
            ),
            _ => String::new(),
        };
        let mut child = self.sidebar.items.first_child();
        while let Some(row) = child {
            let selected = row.widget_name() == name;
            let reveal = selected && !row.has_css_class("current-page");
            set(&row, selected);
            if reveal && self.sidebar.text.is_empty() {
                reveal_row(&row);
            }
            child = row.next_sibling();
        }
    }
    pub(super) fn build_sidebar(&self) {
        let side = &self.sidebar;
        while let Some(row) = side.items.first_child() {
            side.items.remove(&row);
        }
        side.sort.set_label(match side.order.as_str() {
            "added" => "Added",
            "name" => "A–Z",
            _ => "Recents",
        });
        side.mix
            .set_visible(side.filter == "playlists" && self.playlists.len() > 1);
        let needle = side.text.trim().to_lowercase();
        let matches = |v: &Value| ui::matches(v, &needle);
        let mut items = vec![];
        let snapshot = self.library.snapshot.as_ref();
        if side.filter == "playlists" {
            let mut liked = liked_context();
            if let Some(s) = snapshot {
                liked["songCount"] = json!(s.liked_count());
            }
            if matches(&liked) {
                self.sidebar_item(liked, "liked");
            }
            let mut later = json!({"kind":"later","id":"later","name":"Listen Later"});
            if snapshot.is_some() {
                later["songCount"] = json!(self.library.later().len());
            }
            if matches(&later) || self.library.later().iter().any(matches) {
                self.sidebar_item(later, "later");
            }
            items.extend(self.playlists.iter().filter(|v| matches(v)).cloned());
        } else if let Some(s) = snapshot {
            items.extend(
                s.data[&side.filter]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter(|v| matches(v))
                    .cloned(),
            );
        }
        match side.order.as_str() {
            "name" => items.sort_by_cached_key(|row| title(row).to_lowercase()),
            "added" => items.sort_by_cached_key(|row| {
                std::cmp::Reverse(
                    row["created"]
                        .as_str()
                        .or(row["starred"].as_str())
                        .unwrap_or("")
                        .to_owned(),
                )
            }),
            _ => {
                let contexts = self
                    .core
                    .recent_contexts()
                    .map(|s| songs(&parse(&s)))
                    .unwrap_or_default();
                items.sort_by_cached_key(|v| {
                    contexts
                        .iter()
                        .position(|r| r["kind"] == side.filter && r["id"] == v["id"])
                        .unwrap_or(usize::MAX)
                });
            }
        }
        // Liked Songs and Listen Later are already in the list. A match
        // there is a real result even when no user-created label matches.
        let pinned_match = !needle.is_empty() && side.items.first_child().is_some();
        if items.is_empty()
            && !pinned_match
            && !(snapshot.is_none() && self.page == "Home" && self.loading)
        {
            let message = if snapshot.is_none() && self.library.offline {
                "Connect to load your library"
            } else if snapshot.is_none() {
                "Loading your library…"
            } else if !needle.is_empty() {
                "No matches in this view"
            } else {
                match side.filter.as_str() {
                    "artists" => "Follow an artist to see them here",
                    "albums" => "Saved albums appear here",
                    _ => "Create a label to organize songs",
                }
            };
            let hint = ui::label(message, &["dim", "library-hint"]);
            hint.set_wrap(true);
            hint.set_ellipsize(gtk::pango::EllipsizeMode::None);
            let row = gtk::ListBoxRow::builder()
                .child(&hint)
                .activatable(false)
                .selectable(false)
                .build();
            side.items.append(&row);
        }
        for item in items {
            self.sidebar_item(item, &side.filter);
        }
        self.select_sidebar();
    }
    fn sidebar_item(&self, mut item: Value, kind: &str) {
        item["kind"] = json!(kind);
        let name = title(&item).to_owned();
        let row = gtk::ListBoxRow::new();
        row.set_widget_name(&format!("{}:{}", kind, item["id"].as_str().unwrap_or("")));
        let line = gtk::Box::new(gtk::Orientation::Horizontal, 11);
        let art = match kind {
            "liked" => Art::Liked,
            "later" => Art::Later,
            _ => Art::for_kind(kind),
        };
        line.append(&self.art.tile(&item, art, 44, false));
        let text = gtk::Box::new(gtk::Orientation::Vertical, 3);
        text.set_valign(gtk::Align::Center);
        text.set_hexpand(true);
        text.append(&ui::label(&name, &["track-title"]));
        let detail = match kind {
            "artists" => "Artist".to_owned(),
            "albums" => item["artist"].as_str().unwrap_or("Album").into(),
            _ => item["songCount"]
                .as_u64()
                .map(|n| ui::count(n as usize, "song"))
                .unwrap_or_else(|| {
                    if kind == "liked" {
                        "Favorites".into()
                    } else if kind == "later" {
                        "Stream later".into()
                    } else {
                        "Label".into()
                    }
                }),
        };
        text.append(&ui::label(&detail, &["dim", "caption"]));
        line.append(&text);
        let sections = self.collection_menu(&item, kind);
        if !sections.is_empty() {
            let input = self.input.clone();
            let target = item.clone();
            let menu = ui::action_menu(&sections, "libraryitem", move |op| {
                input.emit(Msg::Action(target.clone(), op))
            });
            menu.set_tooltip_text(Some(&format!("Options for {name}")));
            ui::context_menu(&row, &menu);
            line.append(&menu);
        }
        row.set_child(Some(&line));
        row.set_tooltip_text(Some(&name));
        let tx = self.input.clone();
        let kind = kind.to_owned();
        ui::activate(&row, move || tx.emit(Msg::Open(kind.clone(), item.clone())));
        self.sidebar.items.append(&row);
    }
}
