//! The transport and shortcuts are available from every page. All actions
//! take the same route as the GNOME media controls.
use super::{adw, gio, glib, gst, gtk, ui, App, Art, Msg};
use adw::prelude::*;
use gstreamer::prelude::*;
use gtk::gdk;
use relm4::Sender;
use std::{cell::Cell, rc::Rc};

pub(super) fn main_menu(window: &adw::ApplicationWindow, tx: &Sender<Msg>) -> gio::Menu {
    let group = gio::SimpleActionGroup::new();
    let menu = gio::Menu::new();
    let sections = [
        &[("Browse music", "browse"), ("Recently played", "history")][..],
        &[
            ("Keyboard shortcuts", "shortcuts"),
            ("Report a problem", "report"),
        ][..],
    ];
    for section in sections {
        let part = gio::Menu::new();
        for &(title, key) in section {
            let action = gio::SimpleAction::new(key, None);
            let tx = tx.clone();
            action.connect_activate(move |_, _| {
                tx.emit(match key {
                    "shortcuts" => Msg::Shortcuts,
                    "report" => Msg::Report,
                    "browse" => Msg::Page("Browse".into()),
                    _ => Msg::Page("Recent Songs".into()),
                })
            });
            group.add_action(&action);
            part.append(Some(title), Some(&format!("music.{key}")));
        }
        menu.append_section(None, &part);
    }
    window.insert_action_group("music", Some(&group));
    menu
}

pub(super) fn shortcuts(
    window: &adw::ApplicationWindow,
    search: &gtk::SearchEntry,
    page_bar: &gtk::Box,
    tx: &Sender<Msg>,
) {
    let key = gtk::EventControllerKey::new();
    key.set_propagation_phase(gtk::PropagationPhase::Capture);
    let window_ref = window.downgrade();
    let input = tx.clone();
    let search = search.downgrade();
    let local_search = page_bar.downgrade();
    key.connect_key_pressed(move |_, k, _, mods| {
        let Some(root) = window_ref.upgrade() else {
            return glib::Propagation::Proceed;
        };
        let control = mods.contains(gdk::ModifierType::CONTROL_MASK);
        let alt = mods.contains(gdk::ModifierType::ALT_MASK);
        let focused = gtk::prelude::GtkWindowExt::focus(&root);
        if let Some(dialog) = root.visible_dialog() {
            // A reorder replaces the focused row. Keep the queue dismissible
            // between layouts while still giving open menus first use of Esc.
            if dialog.widget_name() == "play-queue"
                && (k == gdk::Key::Escape || (control && k == gdk::Key::j))
                && !focused
                    .as_ref()
                    .is_some_and(|w| w.ancestor(gtk::Popover::static_type()).is_some())
            {
                dialog.close();
                return glib::Propagation::Stop;
            }
            return glib::Propagation::Proceed;
        }
        let editing = focused.as_ref().is_some_and(|w| {
            w.is::<gtk::Text>() || w.is::<gtk::TextView>() || w.is::<gtk::Entry>()
        });
        if control && k == gdk::Key::f {
            if let Some(entry) = local_search
                .upgrade()
                .and_then(|bar| bar.first_child())
                .and_then(|child| child.downcast::<gtk::SearchEntry>().ok())
                .filter(|entry| entry.is_mapped())
            {
                entry.grab_focus();
                entry.select_region(0, -1);
                return glib::Propagation::Stop;
            }
        }
        if (control && (k == gdk::Key::k || k == gdk::Key::f))
            || (!control && !alt && k == gdk::Key::slash && !editing)
        {
            if let Some(search) = search.upgrade() {
                search.grab_focus();
                search.select_region(0, -1);
                input.emit(Msg::Search(search.text().to_string(), true));
            }
            return glib::Propagation::Stop;
        }
        let command = match (control, alt, k) {
            (true, false, gdk::Key::l) => Msg::ToggleSidebar,
            (true, false, gdk::Key::r) => Msg::Sync,
            (true, false, gdk::Key::q) => Msg::Quit,
            (true, false, gdk::Key::j) => Msg::QueueToggle,
            (true, false, gdk::Key::p) => Msg::NowPlaying,
            (true, false, gdk::Key::h) => Msg::Page("Home".into()),
            (false, true, gdk::Key::Left) => Msg::Back,
            (false, true, gdk::Key::Right) => Msg::Forward,
            _ if editing => return glib::Propagation::Proceed,
            (false, false, gdk::Key::space)
                if !focused.is_some_and(|w| {
                    w.has_visible_focus() && (w.is::<gtk::Button>() || w.is::<gtk::ToggleButton>())
                }) =>
            {
                Msg::Toggle
            }
            (true, false, gdk::Key::Right) => Msg::Next,
            (true, false, gdk::Key::Left) => Msg::Previous,
            (true, false, gdk::Key::s) => Msg::Shuffle,
            (false, false, gdk::Key::Escape) => Msg::Back,
            _ => return glib::Propagation::Proceed,
        };
        input.emit(command);
        glib::Propagation::Stop
    });
    window.add_controller(key);
    let mouse = gtk::GestureClick::new();
    mouse.set_button(0);
    mouse.set_propagation_phase(gtk::PropagationPhase::Capture);
    let root = window.downgrade();
    mouse.connect_pressed(move |_, _, _, _| {
        if let Some(root) = root.upgrade() {
            root.set_focus_visible(false);
        }
    });
    let input = tx.clone();
    mouse.connect_pressed(move |g, _, _, _| match g.current_button() {
        8 => input.emit(Msg::Back),
        9 => input.emit(Msg::Forward),
        _ => {}
    });
    window.add_controller(mouse);
}
pub(super) fn show_shortcuts(window: &adw::ApplicationWindow) {
    let dialog = adw::Dialog::builder()
        .title("Keyboard shortcuts")
        .content_width(430)
        .content_height(520)
        .build();
    let bar = adw::ToolbarView::new();
    bar.add_top_bar(&adw::HeaderBar::new());
    let page = adw::PreferencesPage::new();
    for (label, items) in [
        (
            "Navigation",
            &[
                ("Search", "<Control>k"),
                ("Find in this list", "<Control>f"),
                ("Home", "<Control>h"),
                ("Toggle library", "<Control>l"),
                ("Back", "<Alt>Left"),
                ("Forward", "<Alt>Right"),
                ("Refresh", "<Control>r"),
            ][..],
        ),
        (
            "Playback",
            &[
                ("Play or pause", "space"),
                ("Previous", "<Control>Left"),
                ("Next", "<Control>Right"),
                ("Shuffle", "<Control>s"),
                ("Now playing", "<Control>p"),
                ("Queue", "<Control>j"),
            ][..],
        ),
    ] {
        let group = adw::PreferencesGroup::builder().title(label).build();
        for &(name, key) in items {
            let row = adw::ActionRow::builder().title(name).build();
            let shortcut = gtk::ShortcutLabel::new(key);
            row.add_suffix(&shortcut);
            group.add(&row);
        }
        page.add(&group);
    }
    bar.set_content(Some(&page));
    dialog.set_child(Some(&bar));
    dialog.present(Some(window));
}

pub(super) struct PlayerBar {
    pub root: gtk::Box,
    pub queue: gtk::ToggleButton,
    pub volume: gtk::Scale,
    info: gtk::Button,
    title: gtk::Label,
    artist: gtk::Label,
    art: gtk::Button,
    menu: gtk::Box,
    labels: gtk::Button,
    like: gtk::Button,
    shuffle: gtk::ToggleButton,
    repeat: gtk::ToggleButton,
    play: gtk::Button,
    elapsed: gtk::Label,
    total: gtk::Label,
    seek: gtk::Scale,
    mute: gtk::Button,
    busy: gtk::Spinner,
}
fn describe(button: &impl IsA<gtk::Button>, text: &str) {
    let button: &gtk::Button = button.as_ref();
    if button.tooltip_text().as_deref() != Some(text) {
        button.set_tooltip_text(Some(text));
        button.update_property(&[gtk::accessible::Property::Label(text)]);
    }
}

fn action(icon: &str, tip: &str, tx: &Sender<Msg>, msg: fn() -> Msg) -> gtk::Button {
    let b = ui::icon_button(icon, tip);
    let tx = tx.clone();
    b.connect_clicked(move |_| tx.emit(msg()));
    b
}
fn toggle(icon: &str, tip: &str, tx: &Sender<Msg>, msg: fn() -> Msg) -> gtk::ToggleButton {
    let b = gtk::ToggleButton::new();
    b.set_icon_name(icon);
    b.set_tooltip_text(Some(tip));
    b.set_valign(gtk::Align::Center);
    b.update_property(&[gtk::accessible::Property::Label(tip)]);
    for class in ["flat", "circular", "icon-action"] {
        b.add_css_class(class);
    }
    let tx = tx.clone();
    b.connect_clicked(move |_| tx.emit(msg()));
    b
}
fn scale(name: &str, tx: &Sender<Msg>, msg: fn(f64) -> Msg) -> gtk::Scale {
    let scale = gtk::Scale::with_range(gtk::Orientation::Horizontal, 0., 1., 0.01);
    scale.set_draw_value(false);
    scale.set_tooltip_text(Some(name));
    scale.update_property(&[gtk::accessible::Property::Label(name)]);
    let tx = tx.clone();
    scale.connect_change_value(move |_, _, value| {
        tx.emit(msg(value));
        glib::Propagation::Proceed
    });
    scale
}
impl PlayerBar {
    pub(super) fn new(tx: &Sender<Msg>) -> Self {
        let root = gtk::Box::new(gtk::Orientation::Horizontal, 6);
        root.add_css_class("player-bar");
        let left = gtk::Box::new(gtk::Orientation::Horizontal, 9);
        left.set_hexpand(true);
        let art = gtk::Button::new();
        art.add_css_class("flat");
        art.add_css_class("track-info");
        art.set_tooltip_text(Some("Now playing (Ctrl+P)"));
        art.set_valign(gtk::Align::Center);
        let input = tx.clone();
        art.connect_clicked(move |_| input.emit(Msg::NowPlaying));
        left.append(&art);
        let info = gtk::Button::new();
        info.add_css_class("flat");
        info.add_css_class("track-info");
        let names = gtk::Box::new(gtk::Orientation::Vertical, 3);
        names.set_valign(gtk::Align::Center);
        let title = ui::label("", &["player-title"]);
        title.set_max_width_chars(25);
        let artist = ui::label("", &["dim", "caption"]);
        artist.set_max_width_chars(25);
        names.append(&title);
        names.append(&artist);
        info.set_child(Some(&names));
        let input = tx.clone();
        info.connect_clicked(move |_| input.emit(Msg::NowPlaying));
        left.append(&info);
        let like = action("emote-love-symbolic", "Like", tx, || {
            Msg::Action(serde_json::Value::Null, "like".into())
        });
        let labels = action("list-add-symbolic", "Edit labels", tx, || {
            Msg::Action(serde_json::Value::Null, "labels".into())
        });
        left.append(&like);
        left.append(&labels);
        root.append(&left);
        let center = gtk::Box::new(gtk::Orientation::Vertical, 1);
        center.set_valign(gtk::Align::Center);
        center.set_hexpand(true);
        let buttons = gtk::Box::new(gtk::Orientation::Horizontal, 7);
        buttons.set_halign(gtk::Align::Center);
        let shuffle = toggle(
            "media-playlist-shuffle-symbolic",
            "Shuffle (Ctrl+S)",
            tx,
            || Msg::Shuffle,
        );
        let repeat = toggle("media-playlist-repeat-symbolic", "Repeat", tx, || {
            Msg::Repeat
        });
        let play = action("media-playback-start-symbolic", "Play", tx, || Msg::Toggle);
        play.add_css_class("play-main");
        let busy = gtk::Spinner::new();
        let overlay = gtk::Overlay::new();
        overlay.set_child(Some(&play));
        busy.set_can_target(false);
        busy.set_halign(gtk::Align::Center);
        busy.set_valign(gtk::Align::Center);
        busy.add_css_class("transport-wait");
        overlay.add_overlay(&busy);
        buttons.append(&shuffle);
        buttons.append(&action(
            "media-skip-backward-symbolic",
            "Previous (Ctrl+Left)",
            tx,
            || Msg::Previous,
        ));
        buttons.append(&overlay);
        buttons.append(&action(
            "media-skip-forward-symbolic",
            "Next (Ctrl+Right)",
            tx,
            || Msg::Next,
        ));
        buttons.append(&repeat);
        center.append(&buttons);
        let timeline = gtk::Box::new(gtk::Orientation::Horizontal, 4);
        let elapsed = ui::label("0:00", &["caption", "dim", "numeric"]);
        let total = ui::label("0:00", &["caption", "dim", "numeric"]);
        elapsed.set_xalign(1.);
        elapsed.set_width_chars(5);
        total.set_width_chars(5);
        let seek = scale("Seek", tx, Msg::Seek);
        seek.set_hexpand(true);
        timeline.append(&elapsed);
        timeline.append(&seek);
        timeline.append(&total);
        center.append(&timeline);
        let clamp = adw::Clamp::builder()
            .child(&center)
            .maximum_size(650)
            .tightening_threshold(360)
            .hexpand(true)
            .build();
        root.append(&clamp);
        let right = gtk::Box::new(gtk::Orientation::Horizontal, 2);
        right.set_hexpand(true);
        right.set_halign(gtk::Align::End);
        let menu = gtk::Box::new(gtk::Orientation::Horizontal, 0);
        right.append(&menu);
        let queue = toggle("view-list-ordered-symbolic", "Queue (Ctrl+J)", tx, || {
            Msg::QueueToggle
        });
        right.append(&queue);
        let mute = ui::icon_button("audio-volume-high-symbolic", "Mute");
        let volume = scale("Volume", tx, Msg::Volume);
        volume.set_width_request(100);
        let before = Rc::new(Cell::new(1.));
        let volume_ref = volume.downgrade();
        let input = tx.clone();
        mute.connect_clicked(move |_| {
            if let Some(slider) = volume_ref.upgrade() {
                let value = slider.value();
                input.emit(Msg::Volume(if value > 0. {
                    before.set(value);
                    0.
                } else {
                    before.get()
                }));
            }
        });
        right.append(&mute);
        right.append(&volume);
        root.append(&right);
        Self {
            root,
            queue,
            volume,
            info,
            title,
            artist,
            art,
            like,
            labels,
            menu,
            shuffle,
            repeat,
            play,
            elapsed,
            total,
            seek,
            mute,
            busy,
        }
    }
    pub(super) fn breakpoints(
        &self,
        window: &adw::ApplicationWindow,
        split: &adw::OverlaySplitView,
    ) {
        // Adwaita applies just the last matching breakpoint. Each narrow
        // layout must include all of the wider layout's adjustments.
        for width in [970, 725] {
            let breakpoint = adw::Breakpoint::new(
                adw::BreakpointCondition::parse(&format!("max-width: {width}sp")).unwrap(),
            );
            breakpoint.add_setter(split, "collapsed", Some(&true.to_value()));
            breakpoint.add_setter(&self.volume, "visible", Some(&false.to_value()));
            if width == 725 {
                for widget in [
                    self.labels.upcast_ref::<gtk::Widget>(),
                    self.mute.upcast_ref(),
                ] {
                    breakpoint.add_setter(widget, "visible", Some(&false.to_value()));
                }
            }
            window.add_breakpoint(breakpoint);
        }
    }
    pub(super) fn sync(&self, app: &App, changed: bool) {
        self.root.set_visible(!app.current_id.is_empty());
        if app.current_id.is_empty() {
            return;
        }
        if changed {
            self.art
                .set_child(Some(&app.art.tile(&app.current, Art::Song, 56, false)));
            self.title.set_label(&app.title);
            self.artist.set_label(&app.artist);
            self.info
                .set_tooltip_text(Some(&format!("{} · {}", app.title, app.artist)));
            ui::clear(&self.menu);
            let menu = app.item_menu(&app.current, &app.song_menu(&app.current));
            menu.set_tooltip_text(Some("Current song options"));
            self.menu.append(&menu);
            describe(
                &self.like,
                if app.starred {
                    "Remove from Liked Songs"
                } else {
                    "Add to Liked Songs"
                },
            );
            ui::set_liked(&self.like, app.starred);
        }
        let waiting = app.wants_playback && app.player.current_state() != gst::State::Playing;
        self.busy.set_visible(waiting);
        self.busy.set_spinning(waiting);
        self.play.set_icon_name(if waiting {
            ""
        } else if app.wants_playback {
            "media-playback-pause-symbolic"
        } else {
            "media-playback-start-symbolic"
        });
        describe(
            &self.play,
            if app.wants_playback { "Pause" } else { "Play" },
        );
        self.repeat.set_icon_name(if app.repeat == "one" {
            "media-playlist-repeat-song-symbolic"
        } else {
            "media-playlist-repeat-symbolic"
        });
        describe(
            &self.repeat,
            match app.repeat.as_str() {
                "one" => "Repeat one",
                "all" => "Repeat all",
                _ => "Repeat off",
            },
        );
        self.repeat.set_active(app.repeat != "off");
        self.shuffle.set_active(app.shuffle);
        self.elapsed.set_label(&ui::clock(app.position));
        self.total.set_label(&ui::clock(app.duration));
        self.seek.set_sensitive(app.duration > 0.);
        self.seek.set_range(0., app.duration.max(1.));
        self.seek.set_value(app.position);
        self.volume.set_value(app.volume);
        self.mute.set_icon_name(match app.volume {
            0. => "audio-volume-muted-symbolic",
            v if v < 0.33 => "audio-volume-low-symbolic",
            v if v < 0.67 => "audio-volume-medium-symbolic",
            _ => "audio-volume-high-symbolic",
        });
        describe(&self.mute, if app.volume == 0. { "Unmute" } else { "Mute" });
    }
}
