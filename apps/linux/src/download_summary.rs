//! Downloads is a status sheet. Music stays in its original albums and labels.
use super::{adw, glib, gtk, offline::Progress, ui, App, Msg};
use adw::prelude::*;

pub(super) struct Summary {
    status: gtk::Label,
    count: gtk::Label,
    progress: gtk::ProgressBar,
    pause: gtk::Button,
    storage: gtk::Label,
    capacity: gtk::ProgressBar,
}

fn capacity(used: u64, free: u64) -> f64 {
    if used == 0 {
        return 0.;
    }
    used as f64 / (used as f64 + free as f64)
}

fn detail(classes: &[&str]) -> gtk::Label {
    let label = ui::label("", classes);
    label.set_wrap(true);
    label.set_ellipsize(gtk::pango::EllipsizeMode::None);
    label
}

impl Summary {
    pub(super) fn update(&self, p: &Progress) {
        self.status.set_label(if p.status.is_empty() {
            "Checking library…"
        } else {
            &p.status
        });
        self.count.set_visible(p.total > 0);
        self.count.set_label(&format!(
            "{} of {} on this computer",
            p.ready,
            ui::count(p.total, "song")
        ));
        self.progress.set_visible(p.total > p.ready);
        self.progress
            .set_fraction(p.ready as f64 / p.total.max(1) as f64);
        self.pause
            .set_label(if p.paused { "Resume" } else { "Pause" });
        let action = if p.paused {
            "Resume downloads"
        } else {
            "Pause downloads"
        };
        self.pause.set_tooltip_text(Some(action));
        self.pause
            .update_property(&[gtk::accessible::Property::Label(action)]);
        self.capacity.set_visible(false);
        match p.storage.map(|s| (s.used, s.free)) {
            None => self.storage.set_label("Checking storage…"),
            Some((Some(used), Some(free))) => {
                self.storage.set_label(&format!(
                    "{} used · {} free on this computer",
                    glib::format_size(used),
                    glib::format_size(free)
                ));
                self.capacity.set_fraction(capacity(used, free));
                self.capacity.set_visible(used > 0);
            }
            Some((Some(used), None)) => self
                .storage
                .set_label(&format!("{} used", glib::format_size(used))),
            Some(_) => self.storage.set_label("Storage information unavailable"),
        }
    }
}

impl App {
    pub(super) fn show_downloads(&mut self) {
        if self.download_summary.is_some() {
            return;
        }
        let dialog = adw::Dialog::builder()
            .title("Downloads")
            .content_width(460)
            .content_height(216)
            .build();
        dialog.set_widget_name("download-summary");
        let toolbar = adw::ToolbarView::new();
        toolbar.add_top_bar(&adw::HeaderBar::new());
        let body = gtk::Box::new(gtk::Orientation::Vertical, 12);
        body.set_margin_start(24);
        body.set_margin_end(24);
        body.set_margin_top(18);
        body.set_margin_bottom(22);
        let row = gtk::Box::new(gtk::Orientation::Horizontal, 12);
        let info = gtk::Box::new(gtk::Orientation::Vertical, 4);
        info.set_hexpand(true);
        info.set_valign(gtk::Align::Center);
        let summary = Summary {
            status: detail(&["heading"]),
            count: detail(&["dim"]),
            progress: gtk::ProgressBar::new(),
            pause: gtk::Button::new(),
            storage: detail(&["dim"]),
            capacity: gtk::ProgressBar::new(),
        };
        summary.pause.add_css_class("pill");
        summary.pause.set_valign(gtk::Align::Center);
        summary.pause.set_height_request(44);
        let tx = self.input.clone();
        summary
            .pause
            .connect_clicked(move |_| tx.emit(Msg::ToggleDownloads));
        info.append(&summary.status);
        info.append(&summary.count);
        row.append(&info);
        row.append(&summary.pause);
        body.append(&row);
        body.append(&summary.progress);
        body.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
        body.append(&summary.storage);
        body.append(&summary.capacity);
        let scroll = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .child(&body)
            .build();
        toolbar.set_content(Some(&scroll));
        dialog.set_child(Some(&toolbar));
        let tx = self.input.clone();
        dialog.connect_closed(move |_| tx.emit(Msg::DownloadsClosed));
        summary.update(&self.progress);
        self.download_summary = Some(summary);
        self.downloads.show_storage(true);
        dialog.present(Some(&self.window));
    }
}

#[cfg(test)]
mod tests {
    use super::capacity;

    #[test]
    fn capacity_uses_only_the_space_available_to_music() {
        assert_eq!(capacity(0, 0), 0.);
        assert_eq!(capacity(0, 12), 0.);
        assert_eq!(capacity(3, 9), 0.25);
        assert_eq!(capacity(10, 0), 1.);
        assert_eq!(capacity(u64::MAX, u64::MAX), 0.5);
    }
}
