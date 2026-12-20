//! Both short sections and the recycling collection view use the same row
//! builder. The factory captures display data, never the application window.
use super::*;
use crate::actions::{self, Menu};
use relm4::Sender;

struct Track {
    item: Value,
    kind: String,
    menu: Menu,
    selected: bool,
}

enum Content {
    Header,
    Heading(String),
    Track(usize, Track),
}

/// GtkListView estimates the size of rows it has not visited. A raw pixel
/// offset can end up several songs away after the header scrolls out.
#[derive(Clone, Default)]
pub(crate) struct ScrollPosition {
    offset: f64,
    anchor: Option<(u32, String, f64)>,
}

fn track_at(model: &gtk::SelectionModel, slot: u32) -> Option<String> {
    let obj = model.item(slot).and_downcast::<glib::BoxedAnyObject>()?;
    let content = obj.borrow::<Content>();
    let Content::Track(_, track) = &*content else {
        return None;
    };
    track.item["id"].as_str().map(str::to_owned)
}

fn visible_row(list: &gtk::ListView, target: Option<u32>) -> Option<(u32, f64)> {
    let mut current = list.first_child();
    while let Some(row) = current {
        current = row.next_sibling();
        if !row.is_mapped() {
            continue;
        }
        let Some(line) = row.first_child() else {
            continue;
        };
        let Some(pos) = line
            .widget_name()
            .strip_prefix("catalog-row:")
            .and_then(|s| s.parse().ok())
        else {
            continue;
        };
        let top = f64::from(row.compute_bounds(list)?.y());
        if target.map_or(top >= 0., |t| t == pos) {
            return Some((pos, top));
        }
    }
    None
}

impl ScrollPosition {
    pub(crate) fn save(scroll: &gtk::ScrolledWindow) -> Self {
        let offset = scroll.vadjustment().value();
        let anchor = scroll
            .child()
            .and_downcast::<gtk::ListView>()
            .filter(|_| offset > 0.)
            .and_then(|list| {
                let (pos, y) = visible_row(&list, None)?;
                let id = track_at(&list.model()?, pos)?;
                Some((pos, id, y))
            });
        Self { offset, anchor }
    }

    pub(super) fn restore(self, scroll: &gtk::ScrolledWindow) {
        let adjustment = scroll.vadjustment();
        if self.offset <= 0. {
            adjustment.set_value(0.);
            return;
        }
        if let (Some((position, id, top)), Some(list)) =
            (self.anchor, scroll.child().and_downcast::<gtk::ListView>())
        {
            let position = list.model().and_then(|model| {
                let same = |&pos: &u32| track_at(&model, pos).as_deref() == Some(&id);
                Some(position)
                    .filter(same)
                    .or_else(|| (0..model.n_items()).find(same))
            });
            if let Some(pos) = position {
                list.scroll_to(pos, gtk::ListScrollFlags::empty(), None);
                list.add_tick_callback(move |list, _| {
                    let weak = list.downgrade();
                    glib::idle_add_local_once(move || {
                        let Some(list) = weak.upgrade().filter(|w| w.is_mapped()) else {
                            return;
                        };
                        if let (Some((_, y)), Some(adj)) =
                            (visible_row(&list, Some(pos)), list.vadjustment())
                        {
                            adj.set_value(adj.value() + y - top);
                        }
                    });
                    glib::ControlFlow::Break
                });
                return;
            }
        }
        ui::restore_scroll(&adjustment, self.offset);
    }
}

struct Rows {
    input: Sender<Msg>,
    art: ui::ArtLoader,
    status: Rc<RefCell<TrackStatus>>,
    len: usize,
    album: bool,
    search: bool,
    downloads: bool,
    selecting: bool,
    editing_order: bool,
}

impl App {
    // A completed download must not steal the focus or close a popover.
    pub(crate) fn refresh_download_icons(&self) {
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
        update(
            self.scroll.upcast_ref(),
            &self.track_status.borrow().downloaded,
        );
    }

    fn describe_track(&self, item: &Value) -> Track {
        let kind = self.row_kind(item);
        let menu = if self.selecting || self.editing_order {
            vec![]
        } else if kind == "songs" {
            self.song_menu(item)
        } else {
            self.collection_menu(item, kind)
        };
        Track {
            kind: kind.to_owned(),
            selected: self
                .selected
                .contains(item["id"].as_str().unwrap_or_default()),
            menu,
            item: item.clone(),
        }
    }

    pub(crate) fn track_list(&self, start: usize, count: usize) -> gtk::ListBox {
        let list = gtk::ListBox::new();
        list.set_selection_mode(gtk::SelectionMode::None);
        list.add_css_class("track-list");
        let page = Rows::new(self);
        let end = start.saturating_add(count).min(self.rows.len());
        for index in start..end {
            let data = self.describe_track(&self.rows[index]);
            let row = gtk::ListBoxRow::new();
            row.update_property(&[gtk::accessible::Property::Label(title(&data.item))]);
            if page.search && index == 0 {
                row.add_css_class("top-result");
            }
            if self.editing_order {
                row.set_activatable(false);
            } else {
                let tx = self.input.clone();
                let message = page.activation(&data, index);
                ui::activate(&row, move || tx.emit(message.clone()));
            }
            row.set_child(Some(&page.line(index, &data, Some(&row))));
            list.append(&row);
        }
        list
    }

    /// A ListView must be the direct child of a ScrolledWindow to recycle
    /// its rows. Put the collection header in slot zero so it scrolls away
    /// with the songs and leaves the find bar and player in their places.
    pub(super) fn show_tracks(&self, sections: &[(usize, String)]) {
        if self.rows.len() <= PAGE_ROWS {
            let mut start = 0;
            for (next, name) in sections {
                self.body.append(&self.track_list(start, next - start));
                self.body.append(&ui::heading(name));
                start = *next;
            }
            self.body
                .append(&self.track_list(start, self.rows.len() - start));
            return;
        }
        let header = gtk::Box::new(gtk::Orientation::Vertical, 0);
        for (source, target) in [
            ("spacing", "spacing"),
            ("margin-start", "margin-start"),
            ("margin-end", "margin-end"),
            ("margin-top", "margin-top"),
            ("spacing", "margin-bottom"),
        ] {
            self.body
                .bind_property(source, &header, target)
                .sync_create()
                .build();
        }
        while let Some(child) = self.body.first_child() {
            self.body.remove(&child);
            header.append(&child);
        }
        let mut items = Vec::with_capacity(self.rows.len() + sections.len() + 1);
        items.push(Content::Header);
        let mut groups = sections.iter().peekable();
        for (index, item) in self.rows.iter().enumerate() {
            if let Some((_, title)) = groups.next_if(|(start, _)| *start == index) {
                items.push(Content::Heading(title.clone()));
            }
            items.push(Content::Track(index, self.describe_track(item)));
        }
        let page = Rc::new(Rows::new(self));
        let renderer = page.clone();
        let list = ui::recycling_list(
            items,
            move |slot, item| {
                let follow_margins = |row: &gtk::Widget| {
                    for name in ["margin-start", "margin-end"] {
                        header.bind_property(name, row, name).sync_create().build();
                    }
                };
                slot.set_activatable(matches!(item, Content::Track(..)) && !renderer.editing_order);
                match item {
                    Content::Header => {
                        slot.set_accessible_label(if renderer.search {
                            "Search results"
                        } else {
                            "Collection"
                        });
                        slot.set_child(Some(&header));
                    }
                    Content::Heading(name) => {
                        slot.set_accessible_label(name);
                        let heading = ui::heading(name);
                        follow_margins(heading.upcast_ref());
                        heading.set_margin_bottom(header.spacing());
                        slot.set_child(Some(&heading));
                    }
                    Content::Track(index, track) => {
                        slot.set_accessible_label(title(&track.item));
                        let line = renderer.line(*index, track, None);
                        line.add_css_class("collection-track");
                        line.set_widget_name(&format!("catalog-row:{}", slot.position()));
                        if renderer.search && *index == 0 {
                            line.add_css_class("top-result");
                        }
                        follow_margins(line.upcast_ref());
                        if *index + 1 == renderer.len {
                            line.set_margin_bottom(28);
                        }
                        slot.set_child(Some(&line));
                    }
                }
            },
            move |_, item| {
                if let Content::Track(index, track) = item {
                    if !page.editing_order {
                        page.input.emit(page.activation(track, *index));
                    }
                }
            },
        );
        list.add_css_class("collection-tracks");
        self.scroll.set_child(Some(&list));
    }
}

impl Rows {
    fn new(app: &App) -> Self {
        Self {
            input: app.input.clone(),
            art: app.art.clone(),
            status: app.track_status.clone(),
            len: app.rows.len(),
            album: matches!(app.context["kind"].as_str(), Some("albums" | "newAlbums")),
            search: app.page == "Search" && !app.resolved(),
            downloads: app.page == "Downloads",
            selecting: app.selecting,
            editing_order: app.editing_order,
        }
    }

    fn activation(&self, data: &Track, index: usize) -> Msg {
        if data.kind != "songs" {
            let mut item = data.item.clone();
            item["kind"] = json!(data.kind);
            Msg::Open(data.kind.clone(), item)
        } else if self.search {
            // A late search batch may reorder rows before the event arrives.
            Msg::SearchSong(data.item.clone())
        } else {
            Msg::PlayAt(index)
        }
    }

    fn line(&self, index: usize, data: &Track, row: Option<&gtk::ListBoxRow>) -> gtk::Box {
        let item = &data.item;
        let kind = data.kind.as_str();
        let top = self.search && index == 0;
        let line = gtk::Box::new(gtk::Orientation::Horizontal, 12);
        let parent = row
            .map(|r| r.upcast_ref::<gtk::Widget>())
            .unwrap_or_else(|| line.upcast_ref());
        let name = title(item);
        let id = item["id"].as_str().unwrap_or("");
        let album = self.album;
        let song = kind == "songs";
        if song {
            if self.editing_order {
                line.append(&App::label_handle(&self.input, parent, item, index));
            }
            if self.selecting {
                let check = gtk::CheckButton::new();
                check.set_can_target(false);
                check.set_focusable(false);
                check.set_active(data.selected);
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
        if top {
            heading.set_wrap(true);
            heading.set_wrap_mode(gtk::pango::WrapMode::WordChar);
            heading.set_lines(2);
        }
        if song {
            heading.set_widget_name(&format!("track:{id}"));
            if id == self.status.borrow().playing {
                heading.add_css_class("now-playing");
            }
        }
        text.append(&heading);
        let mut facts = vec![];
        match kind {
            "albums" | "newAlbums" => facts.push("Album".to_string()),
            "artists" => facts.push("Artist".to_string()),
            "playlists" => facts.push("Label".to_string()),
            "genres" => facts.push("Genre".to_string()),
            _ => {}
        }
        if self.search && matches!(kind, "albums" | "newAlbums" | "artists") {
            let online =
                kind == "newAlbums" || item["remote"] == true || id.starts_with("ytartist:");
            facts.push(if online { "YouTube Music" } else { "Library" }.to_owned());
        }
        if let Some(artist) = item["artist"].as_str().filter(|s| !s.is_empty()) {
            facts.push(artist.to_string());
        }
        if song && !album {
            if let Some(album) = item["album"]
                .as_str()
                .filter(|s| !s.is_empty() && (!self.search || *s != name))
            {
                facts.push(album.into());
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
        if song && self.search {
            // Keep the full title line for the recording name. Put source
            // first in the byline so similar uploads remain distinguishable.
            let line = gtk::Box::new(gtk::Orientation::Horizontal, 5);
            let (badge, description) = search_source(item);
            let source = ui::label(badge, &["search-source", "caption"]);
            source.set_tooltip_text(Some(description));
            source.set_ellipsize(gtk::pango::EllipsizeMode::None);
            line.append(&source);
            if !facts.is_empty() {
                let detail = ui::label(&format!("· {}", facts.join(" · ")), &["dim", "caption"]);
                detail.set_hexpand(true);
                line.append(&detail);
            }
            text.append(&line);
        } else if !facts.is_empty() {
            text.append(&ui::label(&facts.join(" · "), &["dim", "caption"]));
        }
        line.append(&text);
        if song {
            if item["candidate"]["explicit"] == true || item["explicitStatus"] == "explicit" {
                let explicit = ui::label("E", &["badge"]);
                explicit.set_tooltip_text(Some("Explicit"));
                line.append(&explicit);
            }
            if !self.downloads && !id.starts_with("yt:") {
                let icon = gtk::Image::from_icon_name("folder-download-symbolic");
                icon.set_widget_name(&format!("offline:{id}"));
                icon.set_visible(self.status.borrow().downloaded.contains(id));
                icon.add_css_class("downloaded");
                icon.set_tooltip_text(Some("Available offline"));
                icon.update_property(&[gtk::accessible::Property::Label("Available offline")]);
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
                        index + 1 < self.len,
                    ),
                ] {
                    let button = ui::icon_button(icon, &format!("{label} in label: {name}"));
                    button.set_sensitive(enabled);
                    let tx = self.input.clone();
                    let target = item.clone();
                    button
                        .connect_clicked(move |_| tx.emit(Msg::Action(target.clone(), op.into())));
                    line.append(&button);
                }
            } else if !self.selecting {
                let labels =
                    ui::icon_button("list-add-symbolic", &format!("Edit labels for {name}"));
                let tx = self.input.clone();
                let saved = item.clone();
                labels.connect_clicked(move |_| tx.emit(Msg::Pick(vec![saved.clone()])));
                line.append(&labels);
            }
        }

        if !data.menu.is_empty() {
            let mut target = item.clone();
            if !song {
                target["kind"] = json!(kind);
            }
            let button = actions::item_menu(&self.input, &target, &data.menu);
            ui::context_menu(parent, &button);
            line.append(&button);
        }
        line
    }
}
