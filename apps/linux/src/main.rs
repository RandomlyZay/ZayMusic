//! ZayMusic's desktop shell. The library is always within reach, and changing
//! pages never owns the lifetime of playback, downloads or pending label edits.
mod actions;
mod artist;
mod audio_source;
mod audio_tail;
mod catalog;
mod controls;
mod download_summary;
mod home;
mod labels;
mod library;
mod mpris;
mod navigation;
mod offline;
mod picker;
mod playback;
mod qa;
mod queue_view;
mod report;
mod search;
mod sidebar;
mod tags;
mod tail;
mod tail_ranges;
mod ui;

use gstreamer::{self as gst, prelude::*};
use relm4::{
    adw::{self, prelude::*},
    gtk::{self, gio, glib},
    ComponentParts, ComponentSender, RelmApp, SimpleComponent,
};
use serde_json::{json, Value};
use std::{
    collections::{HashSet, VecDeque},
    path::PathBuf,
    sync::{atomic::AtomicBool, Arc, Mutex},
};
use ui::{Art, ArtLoader};
use zay_core::NativeCore;

const SERVER: &str = "https://fedora-server.tailfc5dc.ts.net:8445";
const PLAYBACK: &str = r#"{"view":"playback"}"#;
const APP_ID: &str = "io.zaymusic.Native";
// A rotated 1080p display at 200% scale is only 540 logical pixels wide.
// Leave space for client-side decorations when tiling on that display.
const MIN_SIZE: (i32, i32) = (480, 400);

struct App {
    core: Arc<NativeCore>,
    server: String,
    input: relm4::Sender<Msg>,
    art: ArtLoader,
    window: adw::ApplicationWindow,
    split: adw::OverlaySplitView,
    sidebar: sidebar::Sidebar,
    body: gtk::Box,
    scroll: gtk::ScrolledWindow,
    page_bar: gtk::Box,
    hero_play: glib::WeakRef<gtk::Button>,
    shortcuts: std::cell::RefCell<Vec<home::Shortcut>>,
    page_bar_key: String,
    search: gtk::SearchEntry,
    toasts: adw::ToastOverlay,
    notice: std::cell::RefCell<Option<adw::Toast>>,
    errors: VecDeque<String>,

    page: String,
    header: String,
    query: String,
    context: Value,
    rows: Vec<Value>,
    source_rows: Vec<Value>,
    kind: String,
    extra: Value,
    source_extra: Value,
    search_filter: String,
    search_dirty: bool,
    recent_searches: Vec<String>,
    find: String,
    sort: String,
    editing_order: bool,
    status: String,
    selecting: bool,
    selected: HashSet<String>,
    trail: Vec<navigation::Visit>,
    forward: Vec<navigation::Visit>,
    restore_scroll: Option<catalog::ScrollPosition>,
    offline: bool,
    loading: bool,
    request: u64,

    library: library::Library,
    playlists: Vec<Value>,
    edits: labels::Edits,
    writes: HashSet<String>,
    downloads: offline::Offline,
    progress: offline::Progress,
    download_summary: Option<download_summary::Summary>,
    playing_id: std::rc::Rc<std::cell::RefCell<String>>,

    player: gst::Element,
    tail: tail::Tail,
    bar: controls::PlayerBar,
    _bus_watch: gst::bus::BusWatchGuard,
    queue_dialog: Option<adw::Dialog>,
    queue_page: Option<queue_view::Page>,
    title: String,
    artist: String,
    current_id: String,
    current: Value,
    starred: bool,
    preview: bool,
    playing: bool,
    wants_playback: bool,
    failed: bool,
    pending_seek: Option<f64>,
    radio_inflight: bool,
    stream_epoch: Arc<std::sync::atomic::AtomicU64>,
    resume_after_radio: bool,
    tick: u64,
    last_radio_error: String,
    pending: Arc<Mutex<VecDeque<playback::Preload>>>,
    stream_started: Arc<AtomicBool>,
    autoplay_enabled: bool,
    volume: f64,
    position: f64,
    duration: f64,
    shuffle: bool,
    repeat: String,
    play_request: u64,
    play_source: Value,
    retry: playback::Retry,
}

#[derive(Debug, Clone)]
enum Bus {
    Error { offline: bool },
    Eos,
    Ready,
    Stream,
    Rebuild,
}

#[derive(Debug, Clone)]
enum Msg {
    Page(String),
    Open(String, Value),
    Shelf(String, Vec<Value>),
    Back,
    Forward,
    Reload,
    ToggleSidebar,
    Search(String, bool),
    SearchFilter(String),
    Recent(String, bool),
    Find(String),
    Sort(String),
    Loaded(u64, String, Value),
    LoadError(u64, String),
    Error(String),
    Report,
    ReportReady,
    Shortcuts,
    LibraryView(String, String),
    Sync,
    CachedLibrary(library::Snapshot),
    Synced(u64, Result<Option<library::Snapshot>, String>),
    SyncProgress(offline::Progress),
    ToggleDownloads,
    ShowDownloads,
    DownloadsClosed,
    LibraryCommand(Value),
    LibraryDone(Value, Value),
    WriteFinished(String),
    Action(Value, String),
    UseCollection(Value, String, Vec<Value>, u64),
    EditOrder(bool),
    Select(bool),
    ToggleSelected(String),
    SelectAll,
    Pick(Vec<Value>),
    NewLabel(Vec<Value>, bool),
    LabelEdit(Value),
    UndoLabel(Vec<Value>),
    LabelDone(u64, Result<Value, String>),
    Mix(Vec<String>, bool),
    NowPlaying,
    QueueToggle,
    QueueClosed,
    QueueCommand(Value),
    Autoplay(bool),
    PlayAt(usize),
    SearchSong(Value),
    PlayCollection,
    PlayRows(Vec<Value>, usize, Value),
    ArtistPlay(String),
    ShuffleList(String),
    PlayContext(Value),
    PlayReady(u64, Result<Value, String>),
    Toggle,
    Play(bool),
    Stop,
    Next,
    Previous,
    Shuffle,
    Repeat,
    Seek(f64),
    SeekBy(i64),
    SetPosition(String, i64),
    SetLoop(String),
    SetShuffle(bool),
    Volume(f64),
    Tick,
    Bus(u64, Bus),
    MeasuredEnd(tail::Key, f64, f64),
    CheckEnd(tail::Key),
    Retry(u64),
    RadioDone(u64, bool),
    Raise,
    Quit,
}

fn parse(s: &str) -> Value {
    serde_json::from_str(s).unwrap_or(Value::Null)
}
fn songs(v: &Value) -> Vec<Value> {
    v.as_array().cloned().unwrap_or_default()
}
fn title(row: &Value) -> &str {
    ["title", "name", "value"]
        .iter()
        .find_map(|key| row[*key].as_str().filter(|s| !s.is_empty()))
        .unwrap_or("Unknown title")
}
fn liked_context() -> Value {
    json!({"kind":"liked","id":"liked","name":"Liked Songs"})
}
fn greeting() -> String {
    let hour = glib::DateTime::now_local().map(|t| t.hour()).unwrap_or(12);
    match hour {
        5..=11 => "Good morning",
        12..=17 => "Good afternoon",
        _ => "Good evening",
    }
    .into()
}

#[relm4::component]
impl SimpleComponent for App {
    type Init = (String, PathBuf);
    type Input = Msg;
    type Output = ();
    view! {
        adw::ApplicationWindow {
            set_title: Some("ZayMusic"),
            set_icon_name:Some(APP_ID),
            set_default_width:1260, set_default_height:820,
            set_size_request:(MIN_SIZE.0, MIN_SIZE.1),
            add_css_class:"main-window",
            gtk::Box {
                set_orientation:gtk::Orientation::Vertical,
                #[local_ref] split -> adw::OverlaySplitView {
                    set_vexpand:true, set_min_sidebar_width:280., set_max_sidebar_width:340., set_sidebar_width_fraction:0.24,
                    // AdwOverlaySplitView already owns .sidebar-pane and .content-pane.
                    // Applying them twice lets a theme's sidebar shadow cover the page.
                    #[wrap(Some)] set_sidebar = &adw::ToolbarView {
                        add_css_class:"zay-library",
                        add_top_bar = &adw::HeaderBar {
                            #[wrap(Some)] set_title_widget = &gtk::Box {
                                set_spacing:9,
                                gtk::Image { set_paintable: Some(&logo), set_pixel_size:30 },
                                gtk::Label { set_label:"ZayMusic", add_css_class:"app-title" },
                            }
                        },
                        #[wrap(Some)] set_content = &gtk::Box {
                            set_orientation:gtk::Orientation::Vertical,
                            #[local_ref] library_box -> adw::BreakpointBin {}
                        },
                    },
                    #[wrap(Some)] set_content = &adw::ToolbarView {
                        add_css_class:"zay-content",
                        add_top_bar = &adw::HeaderBar {
                            pack_start = &gtk::Button {
                                set_icon_name:"sidebar-show-symbolic", set_tooltip_text:Some("Toggle library (Ctrl+L)"),
                                connect_clicked=>Msg::ToggleSidebar
                            },
                            pack_start = &gtk::Button {
                                set_icon_name:"go-previous-symbolic", set_tooltip_text:Some("Back (Alt+Left)"),
                                #[watch] set_sensitive:!model.trail.is_empty(), connect_clicked=>Msg::Back
                            },
                            pack_start = &gtk::Button {
                                set_icon_name:"go-next-symbolic", set_tooltip_text:Some("Forward (Alt+Right)"),
                                #[watch] set_sensitive:!model.forward.is_empty(), connect_clicked=>Msg::Forward
                            },
                            #[wrap(Some)] set_title_widget = &adw::Clamp {
                                set_maximum_size:500, set_hexpand:true,
                                #[local_ref] search -> gtk::SearchEntry {
                                    set_width_chars:8,
                                    set_hexpand:true, set_placeholder_text:Some("Search or paste a YouTube link"),
                                    set_tooltip_text:Some("Search (Ctrl+K)"), set_search_delay:240,
                                    connect_search_changed[sender] => move |entry| sender.input(Msg::Search(entry.text().to_string(), false)),
                                    connect_activate[sender] => move |entry| sender.input(Msg::Search(entry.text().to_string(), true)),
                                },
                            },
                            pack_end = &gtk::MenuButton {
                                set_icon_name:"open-menu-symbolic", set_tooltip_text:Some("Main menu"),
                                set_menu_model:Some(&primary_menu), set_primary:true
                            },
                            // A full search entry can otherwise consume every draggable
                            // pixel between the navigation and window buttons.
                            pack_end = &gtk::WindowHandle {
                                set_widget_name:"window-drag",
                                set_width_request:32,
                            },
                        },
                        #[wrap(Some)] set_content = &gtk::Box {
                            set_orientation:gtk::Orientation::Vertical,
                            #[local_ref] toasts -> adw::ToastOverlay {
                                set_hexpand:true, set_vexpand:true,
                                #[wrap(Some)] set_child = &gtk::Box {
                                    set_orientation:gtk::Orientation::Vertical,
                                    #[local_ref] page_bar -> gtk::Box { set_spacing:8, add_css_class:"page-bar", set_visible:false },
                                    #[local_ref] scroll -> gtk::ScrolledWindow {
                                        set_vexpand:true, set_hscrollbar_policy:gtk::PolicyType::Never,
                                        #[local_ref] body -> gtk::Box {
                                            set_orientation:gtk::Orientation::Vertical, set_spacing:16,
                                            set_margin_start:28, set_margin_end:28, set_margin_top:18, set_margin_bottom:28
                                        },
                                    },
                                },
                            },
                        },
                    },
                },
                #[local_ref] player_bar -> gtk::Box {}
            }
        }
    }
    fn init(
        (server, directory): Self::Init,
        root: Self::Root,
        sender: ComponentSender<Self>,
    ) -> ComponentParts<Self> {
        // GApplication runs startup only on the primary instance. Opening a
        // second launcher must never recover files the first is still writing.
        let core =
            NativeCore::with_labels(server.clone(), directory.to_string_lossy().into_owned())
                .expect("Initialize ZayMusic catalog");
        adw::StyleManager::default().set_color_scheme(adw::ColorScheme::ForceDark);
        ui::install_play_colors();
        let input = sender.input_sender().clone();
        let audio = playback::engine(&core, &input);
        let logo = gtk::gdk::Texture::from_bytes(&glib::Bytes::from_static(include_bytes!(
            "../../ios/ZayMusic/AppIcon/AppIcon60x60@2x.png"
        )))
        .expect("App icon");
        let primary_menu = controls::main_menu(&root, &input);
        let autoplay_enabled = core
            .queue_command(PLAYBACK.into())
            .ok()
            .and_then(|s| parse(&s)["autoplay"].as_bool())
            .unwrap_or(true);
        let model = App {
            art: ArtLoader::new(core.clone()),
            tail: tail::Tail::new(input.clone(), &server),
            window: root.clone(),
            server,
            split: adw::OverlaySplitView::new(),
            body: gtk::Box::default(),
            scroll: gtk::ScrolledWindow::new(),
            page_bar: gtk::Box::default(),
            page_bar_key: String::new(),
            hero_play: glib::WeakRef::new(),
            shortcuts: Default::default(),
            sidebar: sidebar::Sidebar::new(&input),
            search: gtk::SearchEntry::new(),
            toasts: adw::ToastOverlay::new(),
            notice: Default::default(),
            errors: VecDeque::new(),
            page: "Home".into(),
            header: "Home".into(),
            query: String::new(),
            context: Value::Null,
            rows: vec![],
            source_rows: vec![],
            kind: "songs".into(),
            extra: Value::Null,
            source_extra: Value::Null,
            search_filter: "all".into(),
            search_dirty: false,
            recent_searches: core
                .setting("recentSearches".into(), None)
                .ok()
                .and_then(|s| serde_json::from_str(&s).ok())
                .unwrap_or_default(),
            find: String::new(),
            sort: String::new(),
            editing_order: false,
            status: String::new(),
            selecting: false,
            selected: HashSet::new(),
            trail: vec![],
            forward: vec![],
            restore_scroll: None,
            offline: false,
            loading: true,
            request: 0,
            library: library::Library::default(),
            playlists: vec![],
            edits: labels::Edits::load(&core),
            writes: HashSet::new(),
            downloads: offline::Offline::new(core.clone(), directory, input.clone()),
            progress: offline::Progress::default(),
            download_summary: None,
            playing_id: Default::default(),
            stream_epoch: audio.epoch,
            player: audio.player,
            _bus_watch: audio.watch,
            bar: controls::PlayerBar::new(&input),
            queue_dialog: None,
            queue_page: None,
            title: String::new(),
            artist: String::new(),
            current_id: String::new(),
            current: Value::Null,
            starred: false,
            preview: false,
            playing: false,
            wants_playback: false,
            failed: false,
            pending_seek: None,
            radio_inflight: false,
            resume_after_radio: false,
            tick: 0,
            last_radio_error: String::new(),
            pending: audio.pending,
            stream_started: audio.started,
            autoplay_enabled,
            volume: core.volume(),
            position: 0.,
            duration: 0.,
            shuffle: false,
            repeat: "off".into(),
            play_request: 0,
            play_source: Value::Null,
            retry: Default::default(),
            core,
            input,
        };
        mpris::register(
            model.core.clone(),
            model.player.clone(),
            model.input.clone(),
        );
        let toasts = &model.toasts;
        let library_box = &model.sidebar.root;
        let player_bar = &model.bar.root;
        let search = &model.search;
        let body = &model.body;
        let scroll = &model.scroll;
        let page_bar = &model.page_bar;
        let split = &model.split;
        let widgets = view_output!();
        model.bar.breakpoints(&root, split);
        for property in ["margin-start", "margin-end"] {
            root.bind_property("default-width", &model.body, property)
                .transform_to(|_, width: i32| {
                    Some(if (1..=580).contains(&width) {
                        ((width - 524) / 2).max(12)
                    } else {
                        28
                    })
                })
                .sync_create()
                .build();
        }
        root.bind_property("default-width", &model.search, "placeholder-text")
            .transform_to(|_, width: i32| {
                Some(match width {
                    1..=550 => "Search",
                    551..=620 => "Search or paste a link",
                    _ => "Search or paste a YouTube link",
                })
            })
            .sync_create()
            .build();
        for (property, normal, short) in [
            ("spacing", 16, 10),
            ("margin-top", 18, 12),
            ("margin-bottom", 28, 28),
        ] {
            root.bind_property("default-height", &model.body, property)
                .transform_to(move |_, height: i32| {
                    Some(match height {
                        1..=480 => 6,
                        481..=640 => short,
                        _ => normal,
                    })
                })
                .sync_create()
                .build();
        }
        controls::shortcuts(&root, search, page_bar, &model.input);
        if let Ok(text) = model.core.setting("desktop.window".into(), None) {
            let state = parse(&text);
            if let (Some(w), Some(h)) = (state["width"].as_i64(), state["height"].as_i64()) {
                if let (Ok(width), Ok(height)) = (i32::try_from(w), i32::try_from(h)) {
                    if width >= MIN_SIZE.0 && height >= MIN_SIZE.1 {
                        root.set_default_size(width, height);
                    }
                }
            }
            if state["maximized"] == true {
                root.maximize();
            }
        }
        let tx = model.input.clone();
        glib::timeout_add_seconds_local(1, move || {
            tx.emit(Msg::Tick);
            glib::ControlFlow::Continue
        });
        let close_core = model.core.clone();
        let close_player = model.player.clone();
        root.connect_close_request(move |window| {
            let (width, height) = window.default_size();
            let size = json!({"width":width,"height":height,"maximized":window.is_maximized()});
            let _ = close_core.setting("desktop.window".into(), Some(size.to_string()));
            if let Some(position) = close_player
                .query_position::<gst::ClockTime>()
                .map(|t| t.seconds_f64())
                .filter(|p| *p > 0.)
            {
                if let Ok(text) = close_core.queue_command(PLAYBACK.into()) {
                    let v = parse(&text);
                    let _ = close_core.save_playback_position(
                        v["playbackEpoch"].as_u64().unwrap_or(0),
                        v["current"]["id"].as_str().unwrap_or("").into(),
                        position,
                    );
                }
            }
            let _ = close_player.set_state(gst::State::Null);
            glib::Propagation::Proceed
        });
        let mut model = model;
        model.refresh_now(true);
        if !model.current.is_null() {
            model.start(false);
        }
        model.restore_library();
        model.drain_edits();
        model.refresh_library();
        model.navigate("Home".into(), Value::Null, false);
        ComponentParts { model, widgets }
    }
    fn update(&mut self, msg: Msg, _sender: ComponentSender<Self>) {
        match msg {
            Msg::Page(page) => self.navigate(page, Value::Null, true),
            Msg::Open(kind, item) => self.open(kind, item),
            Msg::Shelf(name, items) => {
                self.navigate("Shelf".into(), json!({"name":name,"items":items}), true)
            }
            Msg::Back => self.history(false),
            Msg::Forward => self.history(true),
            Msg::Reload => self.reload(),
            Msg::ToggleSidebar => self.split.set_show_sidebar(!self.split.shows_sidebar()),
            Msg::Search(text, immediate) => self.search_for(text, immediate),
            Msg::SearchFilter(filter) => self.filter_search(filter),
            Msg::Recent(term, remove) => self.recent(term, remove),
            Msg::Find(text) => self.find_tracks(text),
            Msg::Sort(sort) => self.sort_tracks(sort),
            Msg::Loaded(request, page, data) => self.loaded(request, &page, data),
            Msg::LoadError(request, error) => self.load_error(request, error),
            Msg::Error(message) => self.error(&message),
            Msg::Report => {
                // Closing a menu invalidates its parent's allocation. Wait for
                // that frame to paint before snapshotting the application.
                let input = self.input.clone();
                self.window.add_tick_callback(move |_, _| {
                    let input = input.clone();
                    glib::idle_add_local_once(move || input.emit(Msg::ReportReady));
                    glib::ControlFlow::Break
                });
            }
            Msg::ReportReady => self.report_problem(),
            Msg::Shortcuts => controls::show_shortcuts(&self.window),
            Msg::LibraryView(key, value) => self.change_sidebar(&key, value),
            Msg::Sync => {
                self.downloads.retry();
                self.refresh_library();
                self.reload();
            }
            Msg::CachedLibrary(snapshot) => self.cached_library(snapshot),
            Msg::Synced(id, result) => self.synced(id, result),
            Msg::SyncProgress(progress) => self.sync_progress(progress),
            Msg::ToggleDownloads => self.downloads.pause(!self.progress.paused),
            Msg::ShowDownloads => self.show_downloads(),
            Msg::DownloadsClosed => {
                self.download_summary = None;
                self.downloads.show_storage(false);
            }
            Msg::LibraryCommand(command) => self.library_command(command),
            Msg::LibraryDone(command, result) => self.library_done(command, result),
            Msg::WriteFinished(key) => {
                self.writes.remove(&key);
            }
            Msg::Action(item, op) => self.action(item, &op),
            Msg::UseCollection(item, op, rows, request) => {
                self.use_collection(item, &op, rows, request)
            }
            Msg::EditOrder(enabled) => self.edit_order(enabled),
            Msg::Select(on) => {
                self.selecting = on;
                self.selected.clear();
                self.render(true);
            }
            Msg::ToggleSelected(id) => {
                if !self.selected.remove(&id) {
                    self.selected.insert(id);
                }
                self.render(true);
            }
            Msg::SelectAll => self.select_all(),
            Msg::Pick(items) => self.pick_labels(items, picker::Selection::Song),
            Msg::NewLabel(items, like) => self.name_label(None, items, like),
            Msg::LabelEdit(edit) => self.enqueue_edit(edit),
            Msg::UndoLabel(edits) => {
                if let Some(dialog) = self
                    .window
                    .visible_dialog()
                    .filter(|d| d.widget_name() == "edit-labels")
                {
                    dialog.close();
                }
                for edit in edits {
                    self.enqueue_edit(edit);
                }
            }
            Msg::LabelDone(id, result) => self.finish_edit(id, result),
            Msg::Mix(ids, all) => self.show_mix(ids, all),
            Msg::NowPlaying => self.now_playing(),
            Msg::QueueToggle => {
                self.show_queue();
                self.bar.queue.set_active(self.queue_dialog.is_some());
            }
            Msg::QueueClosed => {
                self.queue_page = None;
                self.queue_dialog = None;
                self.bar.queue.set_active(false);
            }
            Msg::QueueCommand(command) => self.queue_command(command),
            Msg::Autoplay(enabled) => self.autoplay(enabled),
            Msg::PlayAt(index) => self.play_at(index),
            Msg::SearchSong(song) => self.play_search(song),
            Msg::PlayCollection => self.play_collection(),
            Msg::PlayRows(rows, index, context) => self.play_rows(rows, index, context),
            Msg::ArtistPlay(op) => self.artist_play(&op),
            Msg::ShuffleList(density) => self.shuffle_list(density),
            Msg::PlayContext(context) => {
                if self.play_source["kind"] == context["kind"]
                    && self.play_source["id"] == context["id"]
                    && !self.current_id.is_empty()
                {
                    self.set_playing(!self.wants_playback);
                } else {
                    self.play_shortcut(context);
                }
            }
            Msg::PlayReady(id, result) => self.play_ready(id, result),
            Msg::Toggle => self.set_playing(!self.wants_playback),
            Msg::Play(play) => self.set_playing(play),
            Msg::Stop => self.stop(),
            Msg::Next => self.step(true),
            Msg::Previous => self.step(false),
            Msg::Shuffle => self.mode("shuffle"),
            Msg::Repeat => self.mode("repeat"),
            Msg::Seek(seconds) => self.seek_to(seconds),
            Msg::SeekBy(offset) => self.seek_by(offset),
            Msg::SetPosition(track, position) => self.set_position(&track, position),
            Msg::SetLoop(mode) => self.loop_mode(&mode),
            Msg::SetShuffle(on) => {
                if on != self.shuffle {
                    self.mode("shuffle");
                }
            }
            Msg::Volume(volume) => self.volume(volume),
            Msg::Tick => {
                self.tick = self.tick.wrapping_add(1);
                self.playback_tick();
                self.library_tick();
            }
            Msg::Bus(epoch, bus) => self.bus_event(epoch, bus),
            Msg::MeasuredEnd(key, length, end) => self.measured_end(key, length, end),
            Msg::CheckEnd(key) => self.check_end(key),
            Msg::Retry(ticket) => self.retry_playback(ticket),
            Msg::RadioDone(intent, extended) => self.radio_done(intent, extended),
            Msg::Raise => self.window.present(),
            Msg::Quit => self.window.close(),
        }
        self.record_ui_state();
    }
}
impl App {
    fn present_toast(&self, toast: adw::Toast) {
        let overlay = self
            .window
            .visible_dialog()
            .and_then(|d| d.child())
            .and_then(|w| w.downcast::<adw::ToastOverlay>().ok());
        overlay.as_ref().unwrap_or(&self.toasts).add_toast(toast);
    }
    fn clear_notice(&self) {
        // Only passive notices expire on navigation. Undo actions keep
        // their full lifetime, including when a removal changed the page.
        if let Some(toast) = self.notice.take() {
            toast.dismiss();
        }
    }
    fn toast(&self, message: &str) {
        self.clear_notice();
        let toast = adw::Toast::new(message);
        toast.set_timeout(3);
        self.notice.replace(Some(toast.clone()));
        self.present_toast(toast);
    }
    fn error(&mut self, message: &str) {
        self.errors.push_back(message.to_owned());
        if self.errors.len() > 30 {
            self.errors.pop_front();
        }
        self.toast(message);
    }
}

fn data_directory(server: &str) -> PathBuf {
    use std::hash::{Hash, Hasher};
    let root = glib::user_data_dir().join("zaymusic");
    if server.trim_end_matches('/') == SERVER {
        return root;
    }
    // Never send pending edits to another origin or let fixture removals
    // retire real downloads. Preserve the existing production catalog path.
    let mut hash = std::collections::hash_map::DefaultHasher::new();
    server.trim_end_matches('/').hash(&mut hash);
    root.join("servers").join(format!("{:016x}", hash.finish()))
}

fn main() {
    let server = std::env::var("ZAY_SERVER").unwrap_or_else(|_| SERVER.into());
    let directory = data_directory(&server);
    glib::set_application_name("ZayMusic");
    let app = RelmApp::new(APP_ID);
    relm4::set_global_css(&format!("{}\n{}\n{}", ui::CSS, home::CSS, artist::CSS));
    app.run::<App>((server, directory));
}
