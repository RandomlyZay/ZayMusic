//! Label membership and mixes share the same artwork, filtering and ordering.
use super::{actions::confirm, adw, glib, gtk, json, songs, title, ui, App, Art, Msg, Value};
use adw::prelude::*;
use std::{
    cell::{Cell, RefCell},
    collections::{HashMap, HashSet},
    rc::Rc,
};

#[derive(Clone, Copy, PartialEq)]
pub(super) enum Selection {
    Song,
    FileAndLike,
    Collection,
}

pub(super) fn removal_detail(song: &Value, label: &str) -> String {
    format!(
        "Without another label or a saved album, removing “{}” from “{label}” also removes it from your library. You can undo this. The server keeps the song for seven days.",
        title(song)
    )
}

struct Picker {
    dialog: adw::Dialog,
    list: gtk::ListBox,
    controls: gtk::Box,
    done: gtk::Button,
}
impl Picker {
    fn new(heading: &str, verb: &str) -> Self {
        let dialog = adw::Dialog::builder()
            .title(heading)
            .content_width(460)
            .content_height(570)
            .build();
        let bar = adw::ToolbarView::new();
        let header = adw::HeaderBar::new();
        let done = gtk::Button::with_label(verb);
        done.add_css_class("suggested-action");
        header.pack_end(&done);
        header.set_show_end_title_buttons(false);
        if verb != "Done" {
            let cancel = gtk::Button::with_label("Cancel");
            let weak = dialog.downgrade();
            cancel.connect_clicked(move |_| {
                if let Some(dialog) = weak.upgrade() {
                    dialog.close();
                }
            });
            header.pack_start(&cancel);
        }
        bar.add_top_bar(&header);
        let controls = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        controls.set_margin_start(16);
        controls.set_margin_end(16);
        controls.set_margin_top(6);
        controls.set_margin_bottom(10);
        let search = gtk::SearchEntry::new();
        search.set_placeholder_text(Some("Find a label"));
        search.set_hexpand(true);
        controls.append(&search);
        bar.add_top_bar(&controls);
        let list = gtk::ListBox::new();
        list.set_selection_mode(gtk::SelectionMode::None);
        list.add_css_class("track-list");
        list.set_margin_start(10);
        list.set_margin_end(10);
        list.set_margin_bottom(16);
        let empty = adw::StatusPage::builder()
            .title("No matching labels")
            .icon_name("system-search-symbolic")
            .build();
        list.set_placeholder(Some(&empty));
        let weak = list.downgrade();
        search.connect_search_changed(move |e| {
            if let Some(list) = weak.upgrade() {
                let needle = super::search::normalize_text(&e.text());
                list.set_filter_func(move |r| {
                    super::search::normalize_text(&r.widget_name()).contains(&needle)
                });
            }
        });
        let scroll = gtk::ScrolledWindow::builder()
            .child(&list)
            .vexpand(true)
            .hscrollbar_policy(gtk::PolicyType::Never)
            .build();
        bar.set_content(Some(&scroll));
        let overlay = adw::ToastOverlay::new();
        overlay.set_child(Some(&bar));
        dialog.set_child(Some(&overlay));
        Self {
            dialog,
            list,
            controls,
            done,
        }
    }
    fn row(&self, app: &App, label: &Value) -> (gtk::CheckButton, gtk::Label) {
        let row = gtk::ListBoxRow::new();
        let name = title(label);
        row.set_widget_name(name);
        let line = gtk::Box::new(gtk::Orientation::Horizontal, 12);
        let tile = app.art.tile(label, Art::Playlist, 46, false);
        line.append(&tile);
        let text = gtk::Box::new(gtk::Orientation::Vertical, 2);
        text.set_hexpand(true);
        text.set_valign(gtk::Align::Center);
        text.append(&ui::label(name, &["track-title"]));
        let count = ui::label(
            &ui::count(label["songCount"].as_u64().unwrap_or(0) as usize, "song"),
            &["caption", "dim"],
        );
        text.append(&count);
        line.append(&text);
        let check = gtk::CheckButton::new();
        check.set_tooltip_text(Some(name));
        check.set_can_target(false);
        check.set_focusable(false);
        line.append(&check);
        row.set_child(Some(&line));
        row.set_tooltip_text(Some(name));
        let button = check.clone();
        ui::activate(&row, move || button.set_active(!button.is_active()));
        self.list.append(&row);
        (check, count)
    }
}

fn mix(groups: Vec<Vec<Value>>, all: bool) -> Vec<Value> {
    let mut counts = HashMap::<String, usize>::new();
    let total = groups.len();
    let mut tracks = vec![];
    for group in groups {
        let mut seen = HashSet::new();
        for mut row in group {
            let Some(id) = row["id"].as_str().map(str::to_owned) else {
                continue;
            };
            if !seen.insert(id.clone()) {
                continue;
            }
            let count = counts.entry(id).or_default();
            *count += 1;
            if *count == 1 {
                if let Some(map) = row.as_object_mut() {
                    map.remove("playlistId");
                    map.remove("playlistIndex");
                }
                tracks.push(row);
            }
        }
    }
    tracks.retain(|r| !all || counts.get(r["id"].as_str().unwrap_or("")) == Some(&total));
    tracks
}

impl App {
    pub(super) fn mix_tracks(&self, context: &Value) -> Vec<Value> {
        let groups = songs(&context["ids"])
            .iter()
            .filter_map(|id| id.as_str().map(|id| self.label_tracks(id)))
            .collect();
        mix(groups, context["all"] == true)
    }
    pub(super) fn show_mix(&mut self, ids: Vec<String>, all: bool) {
        if ids.len() >= 2 {
            let context = json!({"name":"Label mix","ids":ids,"all":all});
            if self.page == "Mix" {
                self.context = context;
                self.refresh_local_page();
            } else {
                self.navigate("Mix".into(), context, true);
            }
            return;
        }
        let picker = Picker::new("Combine labels", "Create mix");
        picker
            .dialog
            .set_content_height((144 + self.playlists.len() as i32 * 60).clamp(300, 570));
        picker.done.set_sensitive(false);
        let selection = Rc::new(RefCell::new(Vec::<String>::new()));
        for label in &self.playlists {
            let (check, _) = picker.row(self, label);
            let Some(id) = label["id"].as_str().map(str::to_owned) else {
                continue;
            };
            let selected = selection.clone();
            let done = picker.done.clone();
            check.connect_toggled(move |b| {
                let mut selected = selected.borrow_mut();
                if b.is_active() {
                    selected.push(id.clone());
                } else {
                    selected.retain(|i| i != &id);
                }
                done.set_sensitive(selected.len() >= 2);
            });
        }
        let dialog = picker.dialog.downgrade();
        let tx = self.input.clone();
        picker.done.connect_clicked(move |_| {
            if let Some(dialog) = dialog.upgrade() {
                dialog.close();
            }
            tx.emit(Msg::Mix(selection.borrow().clone(), true));
        });
        picker.dialog.present(Some(&self.window));
    }
    pub(super) fn pick_labels(&mut self, items: Vec<Value>, selection: Selection) {
        let like = selection == Selection::FileAndLike;
        // A one-song release and a collection with duplicated tracks still
        // mean "add all". They must never give the user a removal toggle.
        let bulk = selection == Selection::Collection || items.len() > 1;
        let mut seen = HashSet::new();
        let items: Vec<_> = items
            .into_iter()
            .map(|s| self.library.saved(&s).cloned().unwrap_or(s))
            .filter(|s| {
                s["id"]
                    .as_str()
                    .is_some_and(|id| seen.insert(id.to_owned()))
            })
            .collect();
        if items.is_empty() {
            return;
        }
        if self.playlists.is_empty() {
            self.name_label(None, items, like);
            return;
        }
        let heading = if like {
            "Choose a label to like this song".into()
        } else if bulk {
            format!("Label {}", ui::count(items.len(), "song"))
        } else {
            "Edit labels".into()
        };
        let picker = Picker::new(&heading, "Done");
        picker.dialog.set_widget_name("edit-labels");
        picker
            .dialog
            .set_content_height((144 + self.playlists.len() as i32 * 60).clamp(300, 570));
        let tx = self.input.clone();
        let dialog = picker.dialog.downgrade();
        picker.done.connect_clicked(move |_| {
            if let Some(d) = dialog.upgrade() {
                d.close();
            }
        });
        let new = ui::icon_button("list-add-symbolic", "New label");
        let dialog = picker.dialog.downgrade();
        let input = tx.clone();
        let to_add = items.clone();
        let add_only = bulk || like;
        let like_once = Rc::new(Cell::new(like));
        let should_like = like_once.clone();
        new.connect_clicked(move |_| {
            if let Some(dialog) = dialog.upgrade() {
                dialog.close();
            }
            input.emit(Msg::NewLabel(to_add.clone(), should_like.get()));
        });
        picker.controls.append(&new);
        let selected = Rc::new(RefCell::new(HashSet::new()));
        let snapshot = self.library.snapshot.as_ref();
        let already_saved = snapshot.is_some_and(|s| s.saved(&items[0]).is_some());
        let reliable = !self.library.offline && snapshot.is_some();
        let in_album = reliable && snapshot.is_some_and(|s| s.album_saved(&items[0]));
        let selection = Rc::new(items);
        for label in self.playlists.iter().filter(|p| p["readonly"] != true) {
            let Some(id) = label["id"].as_str().map(str::to_owned) else {
                continue;
            };
            let matches = selection
                .iter()
                .filter(|s| self.edits.contains(snapshot, &id, s))
                .count();
            let complete = matches == selection.len();
            if complete {
                selected.borrow_mut().insert(id.clone());
            }
            let (check, subtitle) = picker.row(self, label);
            let label_name = title(label).to_owned();
            check.set_active(complete);
            check.set_inconsistent(matches > 0 && !complete);
            let total = label["songCount"].as_u64().unwrap_or(0) as usize;
            let tx = tx.clone();
            let selected = selected.clone();
            let rows = selection.clone();
            let like = like_once.clone();
            let dialog = picker.dialog.downgrade();
            let guarded = Cell::new(false);
            check.connect_toggled(move |b| {
                if guarded.get() {
                    return;
                }
                if add_only && !b.is_active() {
                    guarded.set(true);
                    b.set_active(true);
                    guarded.set(false);
                    return;
                }
                let active = b.is_active();
                if active {
                    selected.borrow_mut().insert(id.clone());
                    b.set_inconsistent(false);
                    subtitle.set_label(&ui::count(total + rows.len() - matches, "song"));
                    tx.emit(Msg::LabelEdit(
                        json!({"op":"labelAdd","id":id,"songs":*rows}),
                    ));
                    if like.replace(false) {
                        tx.emit(Msg::LabelEdit(json!({"op":"like","id":id,"songs":*rows})));
                    }
                } else {
                    let remove = json!({"op":"labelRemove","id":id,"songs":*rows});
                    let last =
                        already_saved && !in_album && (!reliable || selected.borrow().len() == 1);
                    let count = total.saturating_sub(matches);
                    if last {
                        guarded.set(true);
                        b.set_active(true);
                        guarded.set(false);
                        let Some(dialog) = dialog.upgrade() else {
                            return;
                        };
                        let tx = tx.clone();
                        let selected = selected.clone();
                        let id = id.clone();
                        let dialog_ref = dialog.downgrade();
                        confirm(
                            &dialog,
                            "Remove this song from your library?",
                            &removal_detail(&rows[0], &label_name),
                            "Remove",
                            move || {
                                selected.borrow_mut().remove(&id);
                                tx.emit(Msg::LabelEdit(remove.clone()));
                                if let Some(dialog) = dialog_ref.upgrade() {
                                    dialog.close();
                                }
                            },
                        );
                    } else {
                        selected.borrow_mut().remove(&id);
                        subtitle.set_label(&ui::count(count, "song"));
                        tx.emit(Msg::LabelEdit(remove));
                    }
                }
            });
        }
        picker.dialog.present(Some(&self.window));
    }

    pub(super) fn name_label(&self, existing: Option<Value>, items: Vec<Value>, like: bool) {
        let rename = existing.is_some();
        let name = existing.as_ref().map(title).unwrap_or("");
        let dialog = adw::AlertDialog::new(
            Some(if rename { "Rename label" } else { "New label" }),
            None,
        );
        let entry = gtk::Entry::builder()
            .placeholder_text("Label name")
            .text(name)
            .activates_default(true)
            .build();
        dialog.set_extra_child(Some(&entry));
        dialog.add_responses(&[
            ("cancel", "Cancel"),
            ("save", if rename { "Rename" } else { "Create" }),
        ]);
        dialog.set_default_response(Some("save"));
        dialog.set_close_response("cancel");
        dialog.set_response_appearance("save", adw::ResponseAppearance::Suggested);
        dialog.set_response_enabled("save", false);
        let names: Vec<_> = self
            .playlists
            .iter()
            .map(|p| title(p).to_lowercase())
            .collect();
        let weak = dialog.downgrade();
        entry.connect_changed(move |entry| {
            if let Some(dialog) = weak.upgrade() {
                let name = entry.text().trim().to_lowercase();
                dialog.set_response_enabled("save", !name.is_empty() && !names.contains(&name));
            }
        });
        let tx = self.input.clone();
        let field = entry.clone();
        dialog.connect_response(None, move |_, response| {
            let name = field.text().trim().to_owned();
            if response != "save" || name.is_empty() {
                return;
            }
            if let Some(label) = &existing {
                tx.emit(Msg::LabelEdit(
                    json!({"op":"rename","id":label["id"],"name":name}),
                ));
            } else {
                let id = format!("pending:{}", glib::uuid_string_random());
                tx.emit(Msg::LabelEdit(json!({"op":"create","id":id,"name":name})));
                if !items.is_empty() {
                    tx.emit(Msg::LabelEdit(
                        json!({"op":"labelAdd","id":id,"songs":items}),
                    ));
                    if like {
                        tx.emit(Msg::LabelEdit(json!({"op":"like","id":id,"songs":items})));
                    }
                } else {
                    tx.emit(Msg::Open("playlists".into(), json!({"id":id,"name":name})));
                }
            }
        });
        dialog.present(Some(&self.window));
        entry.grab_focus();
        entry.select_region(0, -1);
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn match_all_counts_each_label_once_and_strips_single_label_targets() {
        let a = json!({"id":"a","playlistIndex":4,"playlistId":"f"});
        let b = json!({"id":"b"});
        let c = json!({"id":"c"});
        let groups = vec![vec![a.clone(), a, b.clone()], vec![c, b.clone()]];
        assert_eq!(mix(groups.clone(), true), vec![b]);
        assert_eq!(
            mix(groups, false),
            vec![json!({"id":"a"}), json!({"id":"b"}), json!({"id":"c"})]
        );
    }
}
