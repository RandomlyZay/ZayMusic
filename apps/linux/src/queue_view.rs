use super::{parse, songs, ui, App, Msg};
use relm4::{
    adw::{self, prelude::*},
    gtk::{self, gdk, glib},
    Sender,
};
use serde_json::{json, Value};
use std::{cell::Cell, rc::Rc};
use ui::{Art, ArtLoader};

/// Rows rendered per on-demand page. Longer queues append pages with Show more rather
/// than building a widget for every queued song up front.
const QUEUE_PAGE: usize = 50;
const QUEUE_MIN_HEIGHT: i32 = 380;
const QUEUE_MAX_HEIGHT: i32 = 680;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Lane {
    Priority,
    Main,
}

impl Lane {
    fn as_str(self) -> &'static str {
        match self {
            Lane::Priority => "priority",
            Lane::Main => "main",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum PlaybackMode {
    Standard,
    SongRadio,
    ArtistRadio,
    LibraryShuffle,
}

impl PlaybackMode {
    fn is_station(self) -> bool {
        matches!(self, PlaybackMode::SongRadio | PlaybackMode::ArtistRadio)
    }
    fn shows_autoplay(self) -> bool {
        self == PlaybackMode::Standard
    }
}

fn playback_mode(context: &Value) -> PlaybackMode {
    match (context["kind"].as_str(), context["artistMode"].as_str()) {
        (Some("artists"), Some("radio")) => PlaybackMode::ArtistRadio,
        (Some("artists"), Some("libraryShuffle")) => PlaybackMode::LibraryShuffle,
        (Some("songRadio"), _) => PlaybackMode::SongRadio,
        _ => PlaybackMode::Standard,
    }
}

/// The queue source label shared with the iPhone queue sheet.
fn queue_source_title(context: &Value) -> String {
    let Some(name) = context["name"].as_str().filter(|name| !name.is_empty()) else {
        return "Next up".into();
    };
    if context["kind"].as_str() == Some("songRadio") {
        return format!("Radio from {name}");
    }
    match (context["kind"].as_str(), context["artistMode"].as_str()) {
        (Some("artists"), Some("radio")) => format!("From {name} Radio"),
        (Some("artists"), Some("libraryShuffle")) => format!("Your songs by {name}"),
        _ => format!("From {name}"),
    }
}

/// One upcoming row from the core's Queue browse page. `row` indexes the page's rows;
/// `position` is its displayed position inside its lane, while `queue_index` is the
/// core's own row index used by jump, remove and moveItem.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Entry {
    row: usize,
    lane: Lane,
    position: usize,
    queue_index: usize,
    autoplay: bool,
}

#[derive(Debug)]
struct QueueLayout {
    priority: Vec<Entry>,
    main: Vec<Entry>,
    autoplay_start: usize,
}

impl QueueLayout {
    fn from_rows(rows: &[Value]) -> Self {
        let mut priority = vec![];
        let mut main = vec![];
        for (row, value) in rows.iter().enumerate() {
            let lane = match value["queueLane"].as_str() {
                Some("priority") => Lane::Priority,
                Some("main") => Lane::Main,
                _ => continue,
            };
            let Some(queue_index) = value["queueIndex"]
                .as_u64()
                .and_then(|n| usize::try_from(n).ok())
            else {
                continue;
            };
            let entry = Entry {
                row,
                lane,
                position: match lane {
                    Lane::Priority => priority.len(),
                    Lane::Main => main.len(),
                },
                queue_index,
                autoplay: value["autoplay"] == true,
            };
            match lane {
                Lane::Priority => priority.push(entry),
                Lane::Main => main.push(entry),
            }
        }
        let autoplay_start = main
            .iter()
            .position(|entry| entry.autoplay)
            .unwrap_or(main.len());
        Self {
            priority,
            main,
            autoplay_start,
        }
    }
}

#[derive(Clone)]
enum QueueItem {
    HeadingNextInQueue,
    HeadingSource,
    Song(Entry),
    AutoplayToggle,
    Empty,
    LoadError,
}

/// What a drag carries between the handle and drop targets. The core's moveItem
/// takes the source's physical queue index and the destination's displayed position.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct DragPayload {
    lane: Lane,
    queue_index: usize,
    position: usize,
}

fn drag_payload(entry: &Entry) -> DragPayload {
    DragPayload {
        lane: entry.lane,
        queue_index: entry.queue_index,
        position: entry.position,
    }
}

fn encode_drag(entry: &Entry) -> String {
    format!(
        "{}|{}|{}",
        entry.lane.as_str(),
        entry.queue_index,
        entry.position
    )
}

fn decode_drag(text: &str) -> Option<DragPayload> {
    let mut parts = text.split('|');
    let lane = match parts.next()? {
        "priority" => Lane::Priority,
        "main" => Lane::Main,
        _ => return None,
    };
    let queue_index = parts.next()?.parse().ok()?;
    let position = parts.next()?.parse().ok()?;
    if parts.next().is_some() {
        return None;
    }
    Some(DragPayload {
        lane,
        queue_index,
        position,
    })
}

fn move_item_command(
    source: DragPayload,
    to_lane: Lane,
    to: usize,
    destination_len: usize,
) -> Option<Value> {
    let limit = destination_len.checked_sub(usize::from(source.lane == to_lane))?;
    if to > limit || (source.lane == to_lane && to == source.position) {
        return None;
    }
    Some(json!({
        "op": "moveItem",
        "fromLane": source.lane.as_str(),
        "from": source.queue_index,
        "toLane": to_lane.as_str(),
        "to": to,
    }))
}

fn priority_start_command(source: DragPayload, priority_len: usize) -> Option<Value> {
    move_item_command(source, Lane::Priority, 0, priority_len)
}

/// Dropping on the source heading sits at the boundary: after the priority lane.
fn priority_end_command(source: DragPayload, priority_len: usize) -> Option<Value> {
    let to = priority_len.checked_sub(usize::from(source.lane == Lane::Priority))?;
    move_item_command(source, Lane::Priority, to, priority_len)
}

fn drop_on_entry_command(
    source: DragPayload,
    target: &Entry,
    after: bool,
    target_lane_len: usize,
) -> Option<Value> {
    if source.lane == target.lane && source.position == target.position {
        return None;
    }
    let mut to = target.position + usize::from(after);
    if source.lane == target.lane && source.position < to {
        to = to.saturating_sub(1);
    }
    move_item_command(source, target.lane, to, target_lane_len)
}

/// Accessible up/down movement follows on-screen order across the priority/main boundary.
fn move_step_target(
    entry: &Entry,
    priority_len: usize,
    main_len: usize,
    up: bool,
) -> Option<(Lane, usize)> {
    match (entry.lane, up) {
        (Lane::Priority, true) => entry.position.checked_sub(1).map(|to| (Lane::Priority, to)),
        (Lane::Priority, false) => {
            if entry.position + 1 < priority_len {
                Some((Lane::Priority, entry.position + 1))
            } else {
                Some((Lane::Main, 0))
            }
        }
        (Lane::Main, true) => {
            if entry.position > 0 {
                Some((Lane::Main, entry.position - 1))
            } else if priority_len > 0 {
                Some((Lane::Priority, priority_len))
            } else {
                None
            }
        }
        (Lane::Main, false) => {
            (entry.position + 1 < main_len).then_some((Lane::Main, entry.position + 1))
        }
    }
}

fn jump_command(entry: &Entry) -> Value {
    json!({
        "op": if entry.lane == Lane::Priority { "jumpSecondary" } else { "jump" },
        "index": entry.queue_index,
        "restart": true,
    })
}

fn remove_command(entry: &Entry) -> Value {
    json!({
        "op": if entry.lane == Lane::Priority { "removeSecondary" } else { "remove" },
        "index": entry.queue_index,
    })
}

fn restore_command(song: &Value, lane: Lane, to: usize) -> Value {
    json!({
        "op": "restore",
        "song": song,
        "lane": lane.as_str(),
        "to": to,
    })
}

/// Fit the dialog to the queue while leaving room for a few more rows and scrolling.
fn queue_content_height(has_current: bool, items: &[QueueItem], mode: PlaybackMode) -> i32 {
    let mut height = 112;
    if has_current {
        height += 104;
    }
    if mode != PlaybackMode::Standard {
        height += 26;
    }
    let mut songs = 0usize;
    for item in items {
        height += match item {
            QueueItem::HeadingNextInQueue => 44,
            QueueItem::HeadingSource => 42,
            QueueItem::Song(_) => {
                songs += 1;
                56
            }
            QueueItem::AutoplayToggle => 84,
            QueueItem::Empty => 184,
            QueueItem::LoadError => 44,
        };
    }
    if songs > QUEUE_PAGE {
        height += 56;
    }
    height.clamp(QUEUE_MIN_HEIGHT, QUEUE_MAX_HEIGHT)
}

/// Only the first page and any trailing controls/headings before the next song are built.
fn chunk_end(items: &[QueueItem], start: usize) -> usize {
    let mut index = start;
    let mut songs = 0usize;
    while index < items.len() {
        if matches!(items[index], QueueItem::Song(_)) && songs >= QUEUE_PAGE {
            break;
        }
        if matches!(items[index], QueueItem::Song(_)) {
            songs += 1;
        }
        index += 1;
    }
    index
}

#[derive(Clone)]
struct QueueContext {
    rows: Rc<Vec<Value>>,
    layout: Rc<QueueLayout>,
    input: Sender<Msg>,
    art: ArtLoader,
    queue_box: glib::WeakRef<gtk::Box>,
    source_title: String,
    mode: PlaybackMode,
    radio_loading: bool,
    radio_error: String,
    autoplay: bool,
}

impl QueueContext {
    fn lane_len(&self, lane: Lane) -> usize {
        match lane {
            Lane::Priority => self.layout.priority.len(),
            Lane::Main => self.layout.main.len(),
        }
    }
    fn is_empty(&self) -> bool {
        self.layout.priority.is_empty() && self.layout.main.is_empty()
    }
}

fn find_toast_overlay(mut widget: gtk::Widget) -> Option<adw::ToastOverlay> {
    loop {
        if let Ok(overlay) = widget.clone().downcast::<adw::ToastOverlay>() {
            return Some(overlay);
        }
        widget = widget.parent()?;
    }
}

fn show_undo(ctx: &QueueContext, message: &str, undo: Vec<Value>) {
    let Some(queue_box) = ctx.queue_box.upgrade() else {
        return;
    };
    let widget: gtk::Widget = queue_box.upcast();
    let Some(overlay) = find_toast_overlay(widget) else {
        return;
    };
    let toast = adw::Toast::new(message);
    toast.set_button_label(Some("Undo"));
    toast.set_timeout(6);
    let tx = ctx.input.clone();
    toast.connect_button_clicked(move |toast| {
        toast.dismiss();
        for command in &undo {
            tx.emit(Msg::QueueCommand(command.clone()));
        }
    });
    overlay.add_toast(toast);
}

fn small_spinner() -> gtk::Spinner {
    let spinner = gtk::Spinner::new();
    spinner.set_size_request(16, 16);
    spinner.set_valign(gtk::Align::Center);
    spinner.start();
    spinner
}

fn warning_icon() -> gtk::Image {
    let icon = gtk::Image::from_icon_name("dialog-warning-symbolic");
    icon.set_pixel_size(16);
    icon.set_valign(gtk::Align::Center);
    icon.add_css_class("warning-text");
    icon
}

fn status_row() -> gtk::Box {
    let row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    row.set_margin_top(2);
    row.set_margin_bottom(2);
    row.set_margin_start(4);
    row.set_margin_end(4);
    row
}

fn wrap_dim_label(text: &str, classes: &[&str]) -> gtk::Label {
    let label = ui::label(text, classes);
    label.set_wrap(true);
    label.set_wrap_mode(gtk::pango::WrapMode::WordChar);
    label.set_ellipsize(gtk::pango::EllipsizeMode::None);
    label.set_hexpand(true);
    label
}

pub(super) struct Page {
    rows: gtk::Box,
    context: QueueContext,
    items: Vec<QueueItem>,
    cursor: Cell<usize>,
    more: gtk::Button,
    content_height: i32,
}

impl App {
    pub(super) fn queue_more(&self) {
        let Some(page) = &self.queue_page else { return };
        if !append_chunk(self, &page.rows, &page.context, &page.items, &page.cursor) {
            page.more.set_visible(false);
        }
    }
    pub(super) fn render_queue(&mut self) {
        let previous_limit = self.queue_page.take().map_or(0, |p| p.cursor.get());
        let scroll = self
            .queue_box
            .ancestor(gtk::ScrolledWindow::static_type())
            .and_then(|parent| parent.downcast::<gtk::ScrolledWindow>().ok());
        let saved_scroll = scroll.map(|scroll| {
            let adjustment = scroll.vadjustment();
            (adjustment.value(), adjustment)
        });
        while let Some(child) = self.queue_box.first_child() {
            self.queue_box.remove(&child);
        }
        self.queue_box.set_spacing(6);
        self.queue_box.set_margin_start(16);
        self.queue_box.set_margin_end(16);
        self.queue_box.set_margin_top(8);
        self.queue_box.set_margin_bottom(20);

        let snapshot = self
            .core
            .queue_command(super::PLAYBACK.into())
            .ok()
            .map(|text| parse(&text))
            .filter(|value| value.is_object());
        match snapshot {
            Some(snapshot) => {
                let (rows, browse_error) = match self.core.browse("Queue".into(), String::new()) {
                    Ok(text) => (songs(&parse(&text)["rows"]), false),
                    Err(_) => (vec![], true),
                };
                let has_current = append_now_playing(&self.queue_box, self, &snapshot);

                let layout = Rc::new(QueueLayout::from_rows(&rows));
                let rows = Rc::new(rows);
                let context = snapshot["context"].clone();
                let mode = playback_mode(&context);
                let radio_loading = snapshot["radioLoading"] == true;
                let radio_error = snapshot["radioError"].as_str().unwrap_or("").to_owned();
                let source_title = queue_source_title(&context);

                let mut items = vec![];
                if !layout.priority.is_empty() {
                    items.push(QueueItem::HeadingNextInQueue);
                    items.extend(layout.priority.iter().copied().map(QueueItem::Song));
                }
                let show_source_heading = has_current
                    || mode != PlaybackMode::Standard
                    || !layout.priority.is_empty()
                    || !layout.main.is_empty()
                    || browse_error;
                if show_source_heading {
                    items.push(QueueItem::HeadingSource);
                }
                if browse_error {
                    items.push(QueueItem::LoadError);
                }
                if !browse_error && layout.priority.is_empty() && layout.main.is_empty() {
                    items.push(QueueItem::Empty);
                }
                items.extend(
                    layout.main[..layout.autoplay_start]
                        .iter()
                        .copied()
                        .map(QueueItem::Song),
                );
                if mode.shows_autoplay() {
                    items.push(QueueItem::AutoplayToggle);
                }
                items.extend(
                    layout.main[layout.autoplay_start..]
                        .iter()
                        .copied()
                        .map(QueueItem::Song),
                );

                let content_height = queue_content_height(has_current, &items, mode);
                if let Some(dialog) = &self.queue_dialog {
                    if dialog.content_height() != content_height {
                        dialog.set_content_height(content_height);
                    }
                }
                let ctx = QueueContext {
                    rows,
                    layout,
                    input: self.input.clone(),
                    art: self.art.clone(),
                    queue_box: self.queue_box.downgrade(),
                    source_title,
                    mode,
                    radio_loading,
                    radio_error,
                    autoplay: self.autoplay_enabled,
                };
                let cursor = Cell::new(0usize);
                let rows = gtk::Box::new(gtk::Orientation::Vertical, 4);
                rows.set_hexpand(true);
                let mut more_available = append_chunk(self, &rows, &ctx, &items, &cursor);
                while more_available && cursor.get() < previous_limit {
                    more_available = append_chunk(self, &rows, &ctx, &items, &cursor);
                }
                self.queue_box.append(&rows);
                let more = show_more_button();
                let tx = self.input.clone();
                more.set_visible(more_available);
                more.connect_clicked(move |_| tx.emit(Msg::QueueMore));
                self.queue_box.append(&more);
                self.queue_page = Some(Page {
                    rows,
                    context: ctx,
                    items,
                    cursor,
                    more,
                    content_height,
                });
            }
            None => {
                if let Some(dialog) = &self.queue_dialog {
                    if dialog.content_height() != QUEUE_MIN_HEIGHT {
                        dialog.set_content_height(QUEUE_MIN_HEIGHT);
                    }
                }
                let row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
                row.set_margin_top(8);
                row.append(&warning_icon());
                row.append(&wrap_dim_label(
                    "Couldn’t load the queue. Close it and try again.",
                    &["warning-text"],
                ));
                self.queue_box.append(&row);
            }
        }
        if let Some((value, adjustment)) = saved_scroll {
            ui::restore_scroll(&adjustment, value);
        }
    }

    pub(super) fn show_queue(&mut self) {
        if let Some(dialog) = self.queue_dialog.take() {
            dialog.close();
            return;
        }
        self.clear_notice();
        self.render_queue();
        let content_height = self
            .queue_page
            .as_ref()
            .map_or(QUEUE_MIN_HEIGHT, |page| page.content_height);
        let dialog = adw::Dialog::builder()
            .title("Play queue")
            .content_width(656)
            .content_height(content_height)
            .build();
        dialog.set_widget_name("play-queue");
        let toolbar = adw::ToolbarView::new();
        toolbar.add_top_bar(&adw::HeaderBar::new());
        let scroll = gtk::ScrolledWindow::builder()
            .child(&self.queue_box)
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .vexpand(true)
            .hexpand(true)
            .build();
        toolbar.set_content(Some(&scroll));
        let toasts = adw::ToastOverlay::new();
        toasts.set_child(Some(&toolbar));
        dialog.set_child(Some(&toasts));
        let tx = self.input.clone();
        dialog.connect_closed(move |_| tx.emit(Msg::QueueClosed));
        dialog.present(Some(&self.window));
        self.queue_dialog = Some(dialog);
    }
}

/// Returns whether a current song was available and the Now playing block was added.
fn append_now_playing(container: &gtk::Box, app: &App, snapshot: &Value) -> bool {
    let current = if snapshot.get("current").is_some() {
        &snapshot["current"]
    } else {
        &app.current
    };
    let Some(title) = current["title"].as_str().filter(|title| !title.is_empty()) else {
        return false;
    };
    let heading = ui::label("Now playing", &["heading"]);
    heading.set_accessible_role(gtk::AccessibleRole::Heading);
    heading.set_margin_top(4);
    heading.set_margin_bottom(2);
    container.append(&heading);

    let row = gtk::Box::new(gtk::Orientation::Horizontal, 12);
    row.set_margin_top(4);
    row.set_margin_bottom(8);
    row.set_margin_start(4);
    row.set_margin_end(4);
    let artist = current["artist"]
        .as_str()
        .filter(|artist| !artist.is_empty())
        .unwrap_or(&app.artist);
    row.append(&app.art.tile(current, Art::Song, 56, false));
    let text = gtk::Box::new(gtk::Orientation::Vertical, 2);
    text.set_valign(gtk::Align::Center);
    text.set_hexpand(true);
    let title_label = ui::label(title, &["track-title", "now-playing"]);
    title_label.set_tooltip_text(Some(title));
    text.append(&title_label);
    if !artist.is_empty() {
        text.append(&ui::label(artist, &["dim", "caption"]));
    }
    row.append(&text);
    if let Some(duration) = current["duration"]
        .as_f64()
        .filter(|duration| *duration > 0.)
    {
        let clock = ui::label(&ui::clock(duration), &["dim", "caption", "numeric"]);
        clock.set_width_chars(5);
        clock.set_xalign(1.);
        clock.set_valign(gtk::Align::Center);
        row.append(&clock);
    }
    append_song_actions(&row, app, current);
    let label = if artist.is_empty() {
        format!("Now playing: {title}")
    } else {
        format!("Now playing: {title} by {artist}")
    };
    row.update_property(&[gtk::accessible::Property::Label(&label)]);
    container.append(&row);
    true
}

fn action_song(item: &Value) -> Value {
    let mut song = item.clone();
    if let Some(fields) = song.as_object_mut() {
        for key in ["queueLane", "queueIndex", "playlistId", "playlistIndex"] {
            fields.remove(key);
        }
    }
    song
}

fn append_song_actions(row: &gtk::Box, app: &App, item: &Value) {
    let song = action_song(item);
    let liked = app.is_liked(&song);
    let title = song["title"].as_str().unwrap_or("Untitled");
    let like = ui::icon_button(
        "emote-love-symbolic",
        &format!("{} {title}", if liked { "Unlike" } else { "Like" }),
    );
    ui::set_liked(&like, liked);
    let tx = app.input.clone();
    let target = song.clone();
    like.connect_clicked(move |_| tx.emit(Msg::Action(target.clone(), "like".into())));
    row.append(&like);
    append_queue_menu(row, app, &song);
}

fn append_queue_menu(row: &gtk::Box, app: &App, song: &Value) {
    let title = song["title"].as_str().unwrap_or("Untitled");
    let menu = app.item_menu(song, &app.song_menu(song));
    menu.set_tooltip_text(Some(&format!("Queue options for {title}")));
    ui::context_menu(row, &menu);
    row.append(&menu);
}

fn show_more_button() -> gtk::Button {
    let button = gtk::Button::new();
    button.add_css_class("pill");
    button.set_halign(gtk::Align::Center);
    button.set_margin_top(8);
    button.set_margin_bottom(12);
    button.set_child(Some(
        &adw::ButtonContent::builder()
            .icon_name("pan-down-symbolic")
            .label("Show more")
            .build(),
    ));
    button.set_tooltip_text(Some("Show more queued songs"));
    button.update_property(&[gtk::accessible::Property::Label("Show more queued songs")]);
    button
}

fn append_chunk(
    app: &App,
    rows_box: &gtk::Box,
    ctx: &QueueContext,
    items: &[QueueItem],
    cursor: &Cell<usize>,
) -> bool {
    let start = cursor.get();
    let end = chunk_end(items, start);
    if end == start {
        return false;
    }
    let chunk = gtk::Box::new(gtk::Orientation::Vertical, 4);
    chunk.set_hexpand(true);
    let mut list: Option<gtk::ListBox> = None;
    for item in &items[start..end] {
        if let QueueItem::Song(entry) = item {
            let current = list.get_or_insert_with(|| {
                let list = gtk::ListBox::new();
                list.add_css_class("track-list");
                list.set_selection_mode(gtk::SelectionMode::None);
                list.set_activate_on_single_click(false);
                chunk.append(&list);
                list
            });
            current.append(&queue_song_row(app, ctx, *entry));
        } else {
            list = None;
            append_control_item(&chunk, ctx, item);
        }
    }
    cursor.set(end);
    rows_box.append(&chunk);
    end < items.len()
}

fn append_control_item(container: &gtk::Box, ctx: &QueueContext, item: &QueueItem) {
    match item {
        QueueItem::HeadingNextInQueue => append_priority_heading(container, ctx),
        QueueItem::HeadingSource => append_source_heading(container, ctx),
        QueueItem::AutoplayToggle => append_autoplay_toggle(container, ctx),
        QueueItem::Empty => append_empty(container, ctx),
        QueueItem::LoadError => append_load_error(container),
        QueueItem::Song(_) => {}
    }
}

fn heading_label(text: &str) -> gtk::Label {
    let label = ui::label(text, &["heading"]);
    label.set_accessible_role(gtk::AccessibleRole::Heading);
    label.set_valign(gtk::Align::Center);
    label.set_hexpand(true);
    label
}

fn append_priority_heading(container: &gtk::Box, ctx: &QueueContext) {
    let row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    row.set_margin_top(14);
    row.set_margin_bottom(2);
    row.append(&heading_label("Next in queue"));
    if !ctx.layout.priority.is_empty() {
        let clear = gtk::Button::with_label("Clear");
        clear.add_css_class("flat");
        clear.set_valign(gtk::Align::Center);
        clear.set_size_request(-1, 44);
        clear.set_tooltip_text(Some("Clear Next in queue"));
        clear.update_property(&[gtk::accessible::Property::Label("Clear Next in queue")]);
        let clear_ctx = ctx.clone();
        clear.connect_clicked(move |_| {
            let undo: Vec<Value> = clear_ctx
                .layout
                .priority
                .iter()
                .enumerate()
                .map(|(to, entry)| restore_command(&clear_ctx.rows[entry.row], Lane::Priority, to))
                .collect();
            clear_ctx
                .input
                .emit(Msg::QueueCommand(json!({"op": "clearSecondary"})));
            show_undo(&clear_ctx, "Next in queue cleared", undo);
        });
        row.append(&clear);
    }
    attach_heading_drop(&row, ctx, false);
    container.append(&row);
}

fn append_source_heading(container: &gtk::Box, ctx: &QueueContext) {
    let row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    row.set_margin_top(16);
    row.set_margin_bottom(2);
    let heading = heading_label(&ctx.source_title);
    heading.set_tooltip_text(Some(&ctx.source_title));
    row.append(&heading);
    attach_heading_drop(&row, ctx, true);
    container.append(&row);
    append_mode_status(container, ctx);
}

fn append_mode_status(container: &gtk::Box, ctx: &QueueContext) {
    match ctx.mode {
        PlaybackMode::Standard => {}
        PlaybackMode::SongRadio | PlaybackMode::ArtistRadio => {
            let row = status_row();
            row.append(&ui::label("Radio", &["badge", "ready"]));
            if ctx.is_empty() {
                row.append(&ui::label(
                    "Suggested songs fill the queue automatically",
                    &["dim", "caption"],
                ));
            } else if ctx.radio_loading {
                row.append(&small_spinner());
                row.append(&ui::label("Loading radio songs…", &["dim", "caption"]));
            } else if !ctx.radio_error.is_empty() {
                row.append(&warning_icon());
                row.append(&wrap_dim_label(
                    &ctx.radio_error,
                    &["warning-text", "caption"],
                ));
            } else {
                row.append(&ui::label(
                    "Suggested songs fill the queue automatically",
                    &["dim", "caption"],
                ));
            }
            container.append(&row);
        }
        PlaybackMode::LibraryShuffle => {
            let row = status_row();
            row.append(&ui::label("Shuffle", &["badge", "ready"]));
            row.append(&ui::label(
                "Shuffle My Library · only your saved songs",
                &["dim", "caption"],
            ));
            container.append(&row);
        }
    }
}

fn append_autoplay_toggle(container: &gtk::Box, ctx: &QueueContext) {
    let list = gtk::ListBox::new();
    list.add_css_class("boxed-list");
    list.set_selection_mode(gtk::SelectionMode::None);
    list.set_margin_top(8);
    list.set_margin_bottom(4);
    let row = adw::SwitchRow::builder()
        .title("Autoplay")
        .subtitle("Play similar songs when the queue ends")
        .active(ctx.autoplay)
        .build();
    let tx = ctx.input.clone();
    row.connect_active_notify(move |row| tx.emit(Msg::Autoplay(row.is_active())));
    list.append(&row);
    container.append(&list);
}

fn append_empty(container: &gtk::Box, ctx: &QueueContext) {
    let panel = gtk::Box::new(gtk::Orientation::Vertical, 8);
    panel.set_halign(gtk::Align::Center);
    panel.set_hexpand(true);
    panel.set_margin_top(12);
    panel.set_margin_bottom(8);

    if ctx.mode.is_station() && ctx.radio_loading {
        let row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        row.set_halign(gtk::Align::Center);
        row.append(&small_spinner());
        row.append(&ui::label("Loading radio…", &["dim"]));
        panel.append(&row);
        container.append(&panel);
        return;
    }

    let icon = empty_icon();
    icon.set_pixel_size(32);
    icon.set_halign(gtk::Align::Center);
    panel.append(&icon);
    let title = ui::label("Nothing queued", &["section-heading"]);
    title.set_halign(gtk::Align::Center);
    title.set_xalign(0.5);
    panel.append(&title);
    if ctx.mode.is_station() && !ctx.radio_error.is_empty() {
        let row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        row.set_halign(gtk::Align::Center);
        row.append(&warning_icon());
        let error = ui::label(&ctx.radio_error, &["warning-text", "caption"]);
        error.set_wrap(true);
        error.set_max_width_chars(44);
        row.append(&error);
        panel.append(&row);
    } else {
        let description = ui::label(
            "Search for a song, album or artist to start listening.",
            &["dim", "caption"],
        );
        description.set_wrap(true);
        description.set_justify(gtk::Justification::Center);
        description.set_xalign(0.5);
        description.set_halign(gtk::Align::Center);
        description.set_max_width_chars(48);
        panel.append(&description);
    }
    let search = ui::text_button("Search music", {
        let ctx = ctx.clone();
        move || {
            let dialog = ctx
                .queue_box
                .upgrade()
                .and_then(|w| w.ancestor(adw::Dialog::static_type()))
                .and_then(|w| w.downcast::<adw::Dialog>().ok());
            if let Some(dialog) = dialog {
                let tx = ctx.input.clone();
                dialog.connect_closed(move |_| tx.emit(Msg::Page("Search".into())));
                dialog.close();
            }
        }
    });
    search.add_css_class("suggested-action");
    search.set_halign(gtk::Align::Center);
    search.set_tooltip_text(Some("Search for music to play"));
    search.update_property(&[gtk::accessible::Property::Label("Search music")]);
    panel.append(&search);
    container.append(&panel);
}

fn empty_icon() -> gtk::Image {
    let icon = gtk::Image::from_icon_name("view-list-ordered-symbolic");
    icon.set_pixel_size(20);
    icon.set_valign(gtk::Align::Center);
    icon.add_css_class("dim");
    icon
}

fn append_load_error(container: &gtk::Box) {
    let row = status_row();
    row.append(&warning_icon());
    row.append(&wrap_dim_label(
        "Couldn’t load queued songs. Close the queue and try again.",
        &["warning-text", "caption"],
    ));
    container.append(&row);
}

fn attach_heading_drop(widget: &gtk::Box, ctx: &QueueContext, to_end: bool) {
    let target = gtk::DropTarget::new(glib::Type::STRING, gdk::DragAction::MOVE);
    let ctx = ctx.clone();
    target.connect_drop(move |_, value, _, _| {
        let Some(source) = value
            .get::<String>()
            .ok()
            .and_then(|text| decode_drag(&text))
        else {
            return false;
        };
        let priority_len = ctx.layout.priority.len();
        let command = if to_end {
            priority_end_command(source, priority_len)
        } else {
            priority_start_command(source, priority_len)
        };
        if let Some(command) = command {
            ctx.input.emit(Msg::QueueCommand(command));
        }
        true
    });
    widget.add_controller(target);
}

/// Keep reorder buttons in the tab order and layout, but reveal them only when the
/// row is hovered or holds keyboard focus.
fn reveal_on_hover_or_focus(container: &impl IsA<gtk::Widget>, target: &impl IsA<gtk::Widget>) {
    let target_widget = target.upcast_ref::<gtk::Widget>();
    target_widget.set_opacity(0.);
    let target = target_widget.downgrade();
    let hovered = Rc::new(Cell::new(false));
    let focused = Rc::new(Cell::new(false));
    let refresh = {
        let hovered = hovered.clone();
        let focused = focused.clone();
        let target = target.clone();
        move || {
            if let Some(target) = target.upgrade() {
                target.set_opacity(if hovered.get() || focused.get() {
                    1.
                } else {
                    0.
                });
            }
        }
    };
    let motion = gtk::EventControllerMotion::new();
    let on_enter = {
        let hovered = hovered.clone();
        let refresh = refresh.clone();
        move |_: &gtk::EventControllerMotion, _: f64, _: f64| {
            hovered.set(true);
            refresh();
        }
    };
    motion.connect_enter(on_enter);
    let on_leave = {
        let hovered = hovered.clone();
        let refresh = refresh.clone();
        move |_: &gtk::EventControllerMotion| {
            hovered.set(false);
            refresh();
        }
    };
    motion.connect_leave(on_leave);
    container.add_controller(motion);
    let focus = gtk::EventControllerFocus::new();
    let on_focus = {
        let focused = focused.clone();
        let refresh = refresh.clone();
        move |controller: &gtk::EventControllerFocus| {
            focused.set(controller.contains_focus());
            refresh();
        }
    };
    focus.connect_contains_focus_notify(on_focus);
    container.add_controller(focus);
}

fn queue_song_row(app: &App, ctx: &QueueContext, entry: Entry) -> gtk::ListBoxRow {
    let song = ctx.rows[entry.row].clone();
    let action_song = action_song(&song);
    let title = song["title"].as_str().unwrap_or("Untitled").to_owned();
    let artist = song["artist"].as_str().unwrap_or("").to_owned();
    let line = gtk::Box::new(gtk::Orientation::Horizontal, 4);
    line.set_margin_top(4);
    line.set_margin_bottom(4);
    line.set_margin_start(4);
    line.set_margin_end(4);
    line.set_size_request(-1, 48);

    let handle = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    handle.set_valign(gtk::Align::Center);
    handle.set_halign(gtk::Align::Center);
    handle.set_size_request(28, 44);
    handle.set_cursor_from_name(Some("grab"));
    let handle_hint = format!("Drag to reorder: {title}");
    handle.set_tooltip_text(Some(&handle_hint));
    handle.update_property(&[gtk::accessible::Property::Label(&handle_hint)]);
    let grip = gtk::Image::from_icon_name("list-drag-handle-symbolic");
    grip.set_pixel_size(16);
    grip.set_valign(gtk::Align::Center);
    grip.set_halign(gtk::Align::Center);
    grip.add_css_class("dim");
    handle.append(&grip);
    let source = gtk::DragSource::new();
    source.set_actions(gdk::DragAction::MOVE);
    let payload = encode_drag(&entry);
    source.connect_prepare(move |_, _, _| {
        let value = payload.clone().to_value();
        Some(gdk::ContentProvider::for_value(&value))
    });
    handle.add_controller(source);
    line.append(&handle);

    let play = gtk::Button::new();
    play.add_css_class("flat");
    play.set_hexpand(true);
    play.set_halign(gtk::Align::Fill);
    play.set_valign(gtk::Align::Center);
    let play_hint = if artist.is_empty() {
        format!("Play {title} now")
    } else {
        format!("Play {title} by {artist} now")
    };
    play.set_tooltip_text(Some(&play_hint));
    play.update_property(&[gtk::accessible::Property::Label(&play_hint)]);
    let content = gtk::Box::new(gtk::Orientation::Horizontal, 12);
    content.set_hexpand(true);
    content.set_halign(gtk::Align::Fill);
    content.set_valign(gtk::Align::Center);
    content.append(&ctx.art.tile(&song, Art::Song, 40, false));
    let text = gtk::Box::new(gtk::Orientation::Vertical, 2);
    text.set_valign(gtk::Align::Center);
    text.set_hexpand(true);
    let heading = ui::label(&title, &["track-title"]);
    heading.set_tooltip_text(Some(&title));
    text.append(&heading);
    let byline = gtk::Box::new(gtk::Orientation::Horizontal, 6);
    let mut has_byline = false;
    let preview = song["id"].as_str().is_some_and(|id| id.starts_with("yt:"));
    let suggestion_hint = if ctx.mode.is_station() {
        "Suggested by this station"
    } else {
        "Suggested by Autoplay when the queue ended"
    };
    let preview_hint = "Streams from YouTube until added to your library";
    let badge = match (entry.autoplay, preview) {
        (true, true) => Some((
            "Suggested preview",
            format!("{suggestion_hint}; {preview_hint}"),
        )),
        (true, false) => Some(("Suggested", suggestion_hint.to_owned())),
        (false, true) => Some(("Preview", preview_hint.to_owned())),
        (false, false) => None,
    };
    if let Some((text, hint)) = badge {
        let badge = ui::label(text, &["badge"]);
        if entry.autoplay {
            badge.add_css_class("ready");
        }
        badge.set_tooltip_text(Some(&hint));
        byline.append(&badge);
        has_byline = true;
    }
    if !artist.is_empty() {
        byline.append(&ui::label(&artist, &["dim", "caption"]));
        has_byline = true;
    }
    if has_byline {
        text.append(&byline);
    }
    content.append(&text);
    play.set_child(Some(&content));
    let jump = jump_command(&entry);
    let tx = ctx.input.clone();
    play.connect_clicked(move |_| tx.emit(Msg::QueueCommand(jump.clone())));
    line.append(&play);

    if let Some(duration) = song["duration"].as_f64().filter(|duration| *duration > 0.) {
        let clock = ui::label(&ui::clock(duration), &["dim", "caption", "numeric"]);
        clock.set_width_chars(5);
        clock.set_xalign(1.);
        clock.set_valign(gtk::Align::Center);
        line.append(&clock);
    }

    let priority_len = ctx.layout.priority.len();
    let main_len = ctx.layout.main.len();
    let move_actions = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    move_actions.set_valign(gtk::Align::Center);
    for (up, icon, name) in [
        (true, "go-up-symbolic", "Move up"),
        (false, "go-down-symbolic", "Move down"),
    ] {
        let command =
            move_step_target(&entry, priority_len, main_len, up).and_then(|(lane, to)| {
                move_item_command(drag_payload(&entry), lane, to, ctx.lane_len(lane))
            });
        let hint = format!("{name}: {title}");
        let button = ui::icon_button(icon, &hint);
        button.set_sensitive(command.is_some());
        if let Some(command) = command {
            let tx = ctx.input.clone();
            button.connect_clicked(move |_| tx.emit(Msg::QueueCommand(command.clone())));
        }
        move_actions.append(&button);
    }
    line.append(&move_actions);

    let remove_hint = format!("Remove from queue: {title}");
    let remove = ui::icon_button("list-remove-symbolic", &remove_hint);
    let remove_cmd = remove_command(&entry);
    let undo = restore_command(&song, entry.lane, entry.position);
    let remove_ctx = ctx.clone();
    remove.connect_clicked(move |_| {
        remove_ctx.input.emit(Msg::QueueCommand(remove_cmd.clone()));
        show_undo(&remove_ctx, "Removed from queue", vec![undo.clone()]);
    });
    line.append(&remove);
    append_queue_menu(&line, app, &action_song);

    let target = gtk::DropTarget::new(glib::Type::STRING, gdk::DragAction::MOVE);
    let drop_ctx = ctx.clone();
    let line_weak = line.downgrade();
    target.connect_drop(move |_, value, _, y| {
        let Some(source) = value
            .get::<String>()
            .ok()
            .and_then(|text| decode_drag(&text))
        else {
            return false;
        };
        let height = line_weak.upgrade().map(|line| line.height()).unwrap_or(0) as f64;
        let after = height > 0. && y > height / 2.;
        let lane_len = drop_ctx.lane_len(entry.lane);
        if let Some(command) = drop_on_entry_command(source, &entry, after, lane_len) {
            drop_ctx.input.emit(Msg::QueueCommand(command));
        }
        true
    });
    line.add_controller(target);

    let item = gtk::ListBoxRow::new();
    item.set_child(Some(&line));
    reveal_on_hover_or_focus(&item, &move_actions);
    item
}

#[cfg(test)]
mod tests {
    use super::*;

    fn row(id: &str, lane: &str, index: usize, autoplay: bool) -> Value {
        let mut row = json!({
            "id": id,
            "title": id.to_uppercase(),
            "queueLane": lane,
            "queueIndex": index,
        });
        if autoplay {
            row["autoplay"] = json!(true);
        }
        row
    }

    fn rows() -> Vec<Value> {
        vec![
            row("p0", "priority", 0, false),
            row("p1", "priority", 1, false),
            row("p2", "priority", 2, false),
            row("m0", "main", 3, false),
            row("m1", "main", 4, false),
            row("r0", "main", 5, true),
            row("r1", "main", 6, true),
        ]
    }

    #[test]
    fn layout_keeps_lanes_positions_and_radio_tail() {
        let rows = rows();
        let layout = QueueLayout::from_rows(&rows);
        assert_eq!(layout.priority.len(), 3);
        assert_eq!(layout.main.len(), 4);
        assert_eq!(layout.autoplay_start, 2);
        assert_eq!(layout.priority[2].row, 2);
        assert_eq!(layout.priority[2].position, 2);
        assert_eq!(layout.priority[2].queue_index, 2);
        assert_eq!(layout.main[0].queue_index, 3);
        assert!(layout.main[2].autoplay);
        let invalid = QueueLayout::from_rows(&[
            json!({"id": "x"}),
            json!({"id": "y", "queueLane": "radio", "queueIndex": 9}),
        ]);
        assert!(invalid.priority.is_empty() && invalid.main.is_empty());
    }

    #[test]
    fn radio_rows_stay_inside_their_lane_bounds() {
        let layout = QueueLayout::from_rows(&rows());
        assert_eq!(layout.autoplay_start, 2);
        let source = drag_payload(&layout.main[3]);
        let target = &layout.main[0];
        let command = drop_on_entry_command(source, target, false, layout.main.len()).unwrap();
        assert_eq!(command["fromLane"], "main");
        assert_eq!(command["from"], 6);
        assert_eq!(command["toLane"], "main");
        assert_eq!(command["to"], 0);
    }

    #[test]
    fn drag_payload_round_trips_and_rejects_noise() {
        let entry = Entry {
            row: 3,
            lane: Lane::Main,
            position: 2,
            queue_index: 5,
            autoplay: false,
        };
        let encoded = encode_drag(&entry);
        assert_eq!(
            decode_drag(&encoded),
            Some(DragPayload {
                lane: Lane::Main,
                queue_index: 5,
                position: 2,
            })
        );
        assert_eq!(decode_drag("radio|1|2"), None);
        assert_eq!(decode_drag("main|1|2|3"), None);
        assert_eq!(decode_drag("main|bad|2"), None);
    }

    #[test]
    fn drops_map_to_core_move_item_commands() {
        let layout = QueueLayout::from_rows(&rows());
        // p0 dropped after p1.
        let source = drag_payload(&layout.priority[0]);
        let after_p1 = drop_on_entry_command(source, &layout.priority[1], true, 3).unwrap();
        assert_eq!(
            after_p1,
            json!({
                "op": "moveItem", "fromLane": "priority", "from": 0,
                "toLane": "priority", "to": 1,
            })
        );
        // p2 dropped before p0.
        let source = drag_payload(&layout.priority[2]);
        let before_p0 = drop_on_entry_command(source, &layout.priority[0], false, 3).unwrap();
        assert_eq!(before_p0["from"], 2);
        assert_eq!(before_p0["to"], 0);
        // m0 dropped between p1 and p2.
        let source = drag_payload(&layout.main[0]);
        let between = drop_on_entry_command(source, &layout.priority[2], false, 3).unwrap();
        assert_eq!(
            between,
            json!({
                "op": "moveItem", "fromLane": "main", "from": 3,
                "toLane": "priority", "to": 2,
            })
        );
        // Dropping on the source row itself is a no-op.
        assert_eq!(
            drop_on_entry_command(source, &layout.main[0], false, 4),
            None
        );
    }

    #[test]
    fn heading_drops_span_the_lane_boundary() {
        let layout = QueueLayout::from_rows(&rows());
        let from_main = drag_payload(&layout.main[1]);
        let to_priority_start = priority_start_command(from_main, 3).unwrap();
        assert_eq!(to_priority_start["toLane"], "priority");
        assert_eq!(to_priority_start["to"], 0);
        let to_priority_end = priority_end_command(from_main, 3).unwrap();
        assert_eq!(to_priority_end["toLane"], "priority");
        assert_eq!(to_priority_end["to"], 3);
        // The last priority song already is at the end of its lane.
        let last_priority = drag_payload(&layout.priority[2]);
        assert_eq!(priority_end_command(last_priority, 3), None);
        // The first priority song is already at the top of its lane.
        let first_priority = drag_payload(&layout.priority[0]);
        assert_eq!(priority_start_command(first_priority, 3), None);
        // A main song can move into an empty priority lane.
        assert_eq!(priority_end_command(from_main, 0).unwrap()["to"], 0);
    }

    #[test]
    fn accessible_move_actions_cross_lanes() {
        let layout = QueueLayout::from_rows(&rows());
        assert_eq!(move_step_target(&layout.priority[0], 3, 4, true), None);
        assert_eq!(
            move_step_target(&layout.priority[2], 3, 4, false),
            Some((Lane::Main, 0))
        );
        assert_eq!(
            move_step_target(&layout.main[0], 3, 4, true),
            Some((Lane::Priority, 3))
        );
        assert_eq!(move_step_target(&layout.main[3], 3, 4, false), None);
        let down = move_step_target(&layout.priority[2], 3, 4, false).unwrap();
        let command =
            move_item_command(drag_payload(&layout.priority[2]), down.0, down.1, 4).unwrap();
        assert_eq!(
            command,
            json!({
                "op": "moveItem", "fromLane": "priority", "from": 2,
                "toLane": "main", "to": 0,
            })
        );
        let up = move_step_target(&layout.main[0], 3, 4, true).unwrap();
        let command = move_item_command(drag_payload(&layout.main[0]), up.0, up.1, 3).unwrap();
        assert_eq!(command["toLane"], "priority");
        assert_eq!(command["to"], 3);
    }

    #[test]
    fn every_rendered_row_move_stays_inside_core_bounds() {
        let layout = QueueLayout::from_rows(&rows());
        for source in layout.priority.iter().chain(&layout.main) {
            let payload = drag_payload(source);
            for target in layout.priority.iter().chain(&layout.main) {
                let target_len = if target.lane == Lane::Priority {
                    layout.priority.len()
                } else {
                    layout.main.len()
                };
                for after in [false, true] {
                    let Some(command) = drop_on_entry_command(payload, target, after, target_len)
                    else {
                        continue;
                    };
                    let to_lane = if command["toLane"] == "priority" {
                        Lane::Priority
                    } else {
                        Lane::Main
                    };
                    let to = command["to"].as_u64().unwrap() as usize;
                    let limit = target_len - usize::from(payload.lane == to_lane);
                    assert!(to <= limit, "{command}");
                    assert_eq!(command["fromLane"], payload.lane.as_str());
                    assert_eq!(command["from"], payload.queue_index);
                }
            }
        }
    }

    #[test]
    fn jump_remove_and_restore_match_core_commands() {
        let layout = QueueLayout::from_rows(&rows());
        assert_eq!(
            jump_command(&layout.priority[0]),
            json!({"op": "jumpSecondary", "index": 0, "restart": true})
        );
        assert_eq!(
            jump_command(&layout.main[1]),
            json!({"op": "jump", "index": 4, "restart": true})
        );
        assert_eq!(
            remove_command(&layout.priority[1]),
            json!({"op": "removeSecondary", "index": 1})
        );
        assert_eq!(
            remove_command(&layout.main[1]),
            json!({"op": "remove", "index": 4})
        );
        let song = json!({"id": "p1", "title": "P1"});
        assert_eq!(
            restore_command(&song, Lane::Priority, 1),
            json!({"op": "restore", "song": song, "lane": "priority", "to": 1})
        );
    }

    #[test]
    fn source_title_and_playback_mode_match_ios() {
        let standard = json!({"kind": "albums", "id": "a", "name": "Album"});
        assert_eq!(queue_source_title(&standard), "From Album");
        assert_eq!(playback_mode(&standard), PlaybackMode::Standard);
        assert!(PlaybackMode::Standard.shows_autoplay());

        let song_radio = json!({"kind": "songRadio", "name": "Seed"});
        assert_eq!(queue_source_title(&song_radio), "Radio from Seed");
        let mode = playback_mode(&song_radio);
        assert_eq!(mode, PlaybackMode::SongRadio);
        assert!(mode.is_station());
        assert!(!mode.shows_autoplay());

        let artist_radio = json!({"kind": "artists", "name": "Artist", "artistMode": "radio"});
        assert_eq!(queue_source_title(&artist_radio), "From Artist Radio");
        let mode = playback_mode(&artist_radio);
        assert_eq!(mode, PlaybackMode::ArtistRadio);
        assert!(mode.is_station());

        let library = json!({"kind": "artists", "name": "Artist", "artistMode": "libraryShuffle"});
        assert_eq!(queue_source_title(&library), "Your songs by Artist");
        assert_eq!(playback_mode(&library), PlaybackMode::LibraryShuffle);
        assert!(!playback_mode(&library).shows_autoplay());
        assert_eq!(queue_source_title(&json!({})), "Next up");
        assert_eq!(playback_mode(&json!({})), PlaybackMode::Standard);
    }

    #[test]
    fn chunks_keep_headings_before_show_more_and_bound_song_rows() {
        let mut items = vec![];
        for i in 0..50 {
            items.push(QueueItem::Song(Entry {
                row: i,
                lane: Lane::Main,
                position: i,
                queue_index: i + 1,
                autoplay: false,
            }));
        }
        items.push(QueueItem::HeadingSource);
        items.push(QueueItem::Song(Entry {
            row: 50,
            lane: Lane::Main,
            position: 50,
            queue_index: 51,
            autoplay: false,
        }));
        assert_eq!(
            chunk_end(&items, 0),
            51,
            "heading before next page stays visible"
        );
        assert_eq!(chunk_end(&items, 51), items.len());

        let mut many = vec![];
        for i in 0..120 {
            many.push(QueueItem::Song(Entry {
                row: i,
                lane: Lane::Main,
                position: i,
                queue_index: i + 1,
                autoplay: false,
            }));
        }
        many.push(QueueItem::AutoplayToggle);
        assert_eq!(chunk_end(&many, 0), 50);
        assert_eq!(chunk_end(&many, 50), 100);
        assert_eq!(chunk_end(&many, 100), 121);
    }
}
