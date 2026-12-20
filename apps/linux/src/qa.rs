//! Optional, private test hook. Exposes rendered widget geometry so the driver
//! can operate the real GTK controls with pointer and keyboard input.
use super::{adw, glib, gtk, json, App, Value};
use adw::prelude::*;
use gstreamer::prelude::*;
use std::path::PathBuf;

impl App {
    pub(super) fn record_ui_state(&self) {
        let Some(path) = std::env::var_os("ZAY_UI_READY_FILE").map(PathBuf::from) else {
            return;
        };
        thread_local! { static VERSION: std::cell::Cell<u64> = const { std::cell::Cell::new(0) }; }
        let version = VERSION.with(|v| {
            v.set(v.get() + 1);
            v.get()
        });
        let window = self.window.clone();
        let art = self.art.clone();
        let adjustment = self.scroll.vadjustment();
        let mut state = json!({"page":self.page,"query":self.query,"filter":self.search_filter,"heading":self.header,"loading":self.loading,"rows":self.rows.len(),
            "artistMode":self.play_source["artistMode"],"source":self.play_source["kind"],
            "sort":self.sort,"editingOrder":self.editing_order,"find":self.find,
            "shuffle":self.shuffle,"repeat":self.repeat,"autoplay":self.autoplay_enabled,"duration":self.duration,
            "gain":self.player.property::<f64>("volume"),"playing":self.playing,"track":self.title,"position":self.position,
            "pending":self.extra["pending"]==true,"synced":self.library.snapshot.is_some(),"paused":self.progress.paused,
            "ready":self.progress.ready,"total":self.progress.total,"offline":self.offline||self.library.offline,
            "writes":self.writes.len(),"labels":self.playlists.len(),"dialog":self.window.visible_dialog().is_some(),"queue":self.queue_dialog.is_some()});
        glib::timeout_add_local_once(std::time::Duration::from_millis(100), move || {
            if VERSION.with(|v| v.get()) != version {
                return;
            }
            let mut controls = vec![];
            let root = window.upcast_ref();
            collect(root, root, false, &mut controls);
            state["dialog"] = json!(window.visible_dialog().is_some());
            state["focus"] =
                json!(gtk::prelude::GtkWindowExt::focus(&window).map(|w| w.type_().name()));
            state["controls"] = json!(controls);
            state["width"] = json!(window.width());
            state["height"] = json!(window.height());
            state["maximized"] = json!(window.is_maximized());
            state["scroll"] = json!(adjustment.value());
            state["extent"] = json!((adjustment.upper() - adjustment.page_size()).max(0.));
            state["artPending"] = json!(art.pending_count());
            let temp = path.with_extension("writing");
            if std::fs::write(&temp, state.to_string()).is_ok() {
                let _ = std::fs::rename(&temp, path);
            }
        });
    }
}
fn collect(widget: &gtk::Widget, root: &gtk::Widget, in_menu: bool, out: &mut Vec<Value>) {
    if !widget.is_mapped() {
        return;
    }
    let menu = in_menu || widget.is::<gtk::Popover>();
    let label = if widget.is::<gtk::WindowHandle>() && widget.widget_name() == "window-drag" {
        Some(widget.widget_name())
    } else if let Some(button) = widget.downcast_ref::<gtk::Button>() {
        button.label().or_else(|| button.tooltip_text())
    } else if let Some(row) = widget.downcast_ref::<adw::EntryRow>() {
        Some(row.title())
    } else if let Some(row) = widget.downcast_ref::<adw::ActionRow>() {
        Some(row.title())
    } else if let Some(item) = widget.downcast_ref::<gtk::ListBoxRow>() {
        item.tooltip_text().or_else(|| Some(item.widget_name()))
    } else if let Some(label) = widget.downcast_ref::<gtk::Label>() {
        Some(label.text())
    } else {
        widget.tooltip_text()
    };
    if let (Some(label), Some(r)) = (label, widget.compute_bounds(root)) {
        if !label.is_empty() && r.width() > 0. && r.height() > 0. {
            out.push(json!({"label":label.as_str(),"kind":widget.type_().name(),"sensitive":widget.is_sensitive(),"menu":menu,"x":r.x()+r.width()/2.,"y":r.y()+r.height()/2.,"w":r.width(),"h":r.height()}));
        }
    }
    let mut child = widget.first_child();
    while let Some(current) = child {
        collect(&current, root, menu, out);
        child = current.next_sibling();
    }
}
