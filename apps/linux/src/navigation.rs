//! Keep search terms, local filters and scroll position with their destination.
//! Only the current request may replace the visible page.
use super::{artist, json, liked_context, parse, search, songs, title, ui, App, Msg, Value};
use relm4::adw::prelude::*;

pub(super) struct Visit {
    page: String,
    item: Value,
    query: String,
    filter: String,
    find: String,
    sort: String,
    scroll: f64,
    revealed: usize,
}

impl Visit {
    pub(super) fn materialize_label(&mut self, old: &Value, id: &str) {
        if self.is_label(old) {
            self.item["id"] = json!(id);
        }
    }
    pub(super) fn is_label(&self, id: &Value) -> bool {
        self.item["kind"] == "playlists" && self.item["id"] == *id
    }
}
impl App {
    fn visit(&self) -> Visit {
        Visit {
            page: self.page.clone(),
            item: self.context.clone(),
            query: self.query.clone(),
            filter: self.search_filter.clone(),
            find: self.find.clone(),
            sort: self.sort.clone(),
            scroll: self.scroll.vadjustment().value(),
            revealed: self.revealed,
        }
    }
    fn push(&mut self) {
        self.trail.push(self.visit());
        self.forward.clear();
    }
    pub(super) fn history(&mut self, forward: bool) {
        if self.editing_order && !forward {
            self.edit_order(false);
            return;
        }
        if self.split.is_collapsed() && self.split.shows_sidebar() {
            self.split.set_show_sidebar(false);
            return;
        }
        let Some(visit) = (if forward {
            self.forward.pop()
        } else {
            self.trail.pop()
        }) else {
            return;
        };
        if forward {
            self.trail.push(self.visit());
        } else {
            self.forward.push(self.visit());
        }
        self.visit_page(visit);
    }
    pub(super) fn open(&mut self, kind: String, mut item: Value) {
        if self.page == "Search" {
            self.remember_search();
        }
        match kind.as_str() {
            "liked" => self.navigate("Liked Songs".into(), liked_context(), true),
            "later" => self.navigate("Listen Later".into(), Value::Null, true),
            "songs" => self.play_rows(vec![item], 0, Value::Null),
            _ => {
                item["kind"] = json!(kind);
                if item["id"].is_null() {
                    item["id"] = item["browseId"].clone();
                }
                self.navigate("Collection".into(), item, true);
            }
        }
    }
    pub(super) fn navigate(&mut self, page: String, item: Value, push: bool) {
        if page == "Library" {
            self.split.set_show_sidebar(true);
            return;
        }
        if matches!(page.as_str(), "Search" | "New music") {
            self.search.grab_focus();
            self.search_for(String::new(), true);
            if page == "New music" {
                self.filter_search("youtube".into());
            }
            return;
        }
        if push
            && (self.page != page
                || self.context["id"] != item["id"]
                || matches!(page.as_str(), "Mix" | "Shelf"))
        {
            self.push();
        }
        let sort = sort_key(&page, &item)
            .and_then(|key| self.core.setting(key, None).ok())
            .filter(|key| matches!(key.as_str(), "added" | "title" | "album" | "artist"))
            .unwrap_or_else(|| {
                if page == "Liked Songs" {
                    "added".into()
                } else {
                    String::new()
                }
            });
        self.visit_page(Visit {
            page,
            item,
            query: String::new(),
            filter: "all".into(),
            find: String::new(),
            sort,
            scroll: 0.,
            revealed: 0,
        });
    }
    fn visit_page(&mut self, v: Visit) {
        self.clear_notice();
        self.page = v.page;
        self.context = v.item;
        self.query = v.query;
        self.search_filter = v.filter;
        self.search_dirty = false;
        self.editing_order = false;
        self.find = v.find;
        self.sort = v.sort;
        self.restore_scroll = Some(v.scroll);
        self.revealed = v.revealed;
        self.page_bar_key.clear();
        self.selecting = false;
        self.selected.clear();
        self.offline = false;
        self.status.clear();
        self.art.next_page();
        if self.split.is_collapsed() {
            self.split.set_show_sidebar(false);
        }
        if self.search.text().as_str() != self.query {
            self.search.set_text(&self.query);
        }
        self.header = if self.context["name"].is_string() {
            title(&self.context).into()
        } else {
            self.page.clone()
        };
        self.kind = "songs".into();
        self.source_rows.clear();
        self.rows.clear();
        self.source_extra = Value::Null;
        self.extra = Value::Null;
        self.select_sidebar();
        self.loading = true;
        self.reload();
        if self.loading {
            self.render(false);
        }
    }
    pub(super) fn resolved(&self) -> bool {
        self.page == "Search" && matches!(self.extra["kind"].as_str(), Some("playlist" | "album"))
    }
    pub(super) fn play_context(&self) -> Value {
        match self.page.as_str() {
            "Liked Songs" => liked_context(),
            "Collection" => self.context.clone(),
            "Listen Later" | "Shelf" | "Mix" | "Downloads" | "Recent Songs" | "Songs" => {
                json!({"kind":"list","name":self.header})
            }
            _ => Value::Null,
        }
    }
    pub(super) fn reload(&mut self) {
        self.request += 1;
        let id = self.request;
        if let Some(local) = self.local_page() {
            self.loaded(id, &self.page.clone(), local);
            return;
        }
        let page = self.page.clone();
        let item = self.context.clone();
        let tx = self.input.clone();
        let core = self.core.clone();
        let query = self.query.clone();
        let filter = self.search_filter.clone();
        std::thread::spawn(move || {
            let kind = item["kind"].as_str().unwrap_or("").to_string();
            let key = item["id"]
                .as_str()
                .or(item["value"].as_str())
                .unwrap_or("")
                .to_string();
            if page == "Search" {
                return search::load(core, tx, id, query, filter);
            }
            if page == "Collection" && kind == "artists" {
                return artist::load(core, tx, id, item);
            }
            let collection = page == "Collection";
            let cached = if collection {
                core.cached_collection(kind.clone(), key.clone())
            } else {
                core.cached_page(page.clone(), String::new())
            };
            if let Ok(text) = cached {
                let data = parse(&text);
                if data["rows"].is_array() && page != "Downloads" {
                    tx.emit(Msg::Loaded(id, page.clone(), data));
                }
            }
            let result = if collection {
                core.open_collection(kind, key)
            } else {
                core.browse(page.clone(), String::new())
            };
            match result {
                Ok(text) => tx.emit(Msg::Loaded(id, page, parse(&text))),
                Err(_) => tx.emit(Msg::LoadError(
                    id,
                    "Couldn’t load this music. Check your connection and try again.".into(),
                )),
            }
        });
    }
    fn local_page(&self) -> Option<Value> {
        let mut context = self.context.clone();
        let mut kind = "songs";
        let rows = match self.page.as_str() {
            "Liked Songs" => self.library.snapshot.as_ref()?.liked(),
            "Listen Later" => self.library.later().to_vec(),
            "Collection" if context["kind"] == "playlists" => {
                let item = self.playlists.iter().find(|p| p["id"] == context["id"])?;
                context = item.clone();
                self.label_tracks(item["id"].as_str()?)
            }
            "Mix" => self.mix_tracks(&context),
            "Shelf" => {
                let rows = songs(&context["items"]);
                if rows.first().is_some_and(|r| !ui::is_song(r)) {
                    kind = "mixed";
                }
                rows
            }
            "Now Playing" | "Browse" => vec![],
            "Search" if self.query.trim().is_empty() => vec![],
            _ => return None,
        };
        let name = context["name"].as_str().unwrap_or(&self.page);
        Some(json!({"title":name,"rows":rows,"kind":kind,"context":context}))
    }
    pub(super) fn refresh_local_page(&mut self) {
        if let Some(data) = self.local_page() {
            self.request += 1;
            self.loaded(self.request, &self.page.clone(), data);
        } else if self.page == "Search" {
            if !self.loading {
                self.filter_rows();
                self.render(true);
            }
            self.refresh_search();
        } else if self.page == "Home" && !self.loading {
            if let Ok(text) = self.core.cached_page("Home".into(), String::new()) {
                let data = parse(&text);
                if data.is_object() {
                    self.loaded(self.request, "Home", data);
                }
            }
        }
    }
    fn refresh_search(&mut self) {
        // Let an in-flight provider search finish before replacing its local
        // matches. A new query or destination invalidates both requests.
        self.search_dirty = self.loading || self.extra["pending"] == true;
        if self.search_dirty || self.query.trim().is_empty() {
            return;
        }
        self.request += 1;
        let id = self.request;
        let (core, input) = (self.core.clone(), self.input.clone());
        let (query, filter, offline) =
            (self.query.clone(), self.search_filter.clone(), self.offline);
        std::thread::spawn(move || search::refresh(core, input, id, query, filter, offline));
    }
    pub(super) fn loaded(&mut self, id: u64, page: &str, mut data: Value) {
        if id != self.request
            || !(page == self.page || page == "artists" && self.page == "Collection")
        {
            return;
        }
        if page == "Home" && data["cached"] != true && self.library.snapshot.is_some() {
            // A cold launch can import listening history while Home is still
            // fetching the server's shelves. Merge that local history last.
            if let Ok(text) = self.core.cached_page("Home".into(), String::new()) {
                let merged = parse(&text);
                if merged["rows"].is_array() {
                    data = merged;
                }
            }
        }
        let replacing = !self.loading;
        let was_loading = self.loading;
        self.loading = false;
        self.status.clear();
        self.offline = data["offline"] == true;
        if data["context"].is_object() {
            self.context = data["context"].take();
        }
        self.header = data["title"]
            .as_str()
            .filter(|s| !s.is_empty())
            .unwrap_or(&self.page)
            .to_owned();
        self.kind = data["kind"].as_str().unwrap_or("songs").into();
        self.source_rows = match data["rows"].take() {
            Value::Array(rows) => rows,
            _ => vec![],
        };
        self.source_extra = data["extra"].take();
        if self.page == "Downloads" {
            self.source_rows
                .retain(|row| row["download"]["state"] == "ready");
        }
        self.filter_rows();
        if was_loading {
            self.select_sidebar();
        }
        self.render(replacing);
        if self.page == "Search" && self.search_dirty {
            self.refresh_search();
        }
    }
    pub(super) fn load_error(&mut self, id: u64, error: String) {
        if id != self.request {
            return;
        }
        self.loading = false;
        if !self.source_rows.is_empty() {
            self.offline = true;
        } else {
            self.status = error;
            self.render(false);
        }
    }
    pub(super) fn search_for(&mut self, text: String, immediate: bool) {
        // An entry update caused by opening another page must not reopen Search.
        if self.page != "Search" && text.is_empty() && !immediate {
            return;
        }
        if self.page == "Search" && self.query == text {
            if immediate {
                self.remember_search();
                if !self.status.is_empty() {
                    self.reload();
                }
            }
            return;
        }
        let filter = if self.page == "Search" {
            self.search_filter.clone()
        } else {
            self.push();
            "all".into()
        };
        self.visit_page(Visit {
            page: "Search".into(),
            item: Value::Null,
            query: text,
            filter,
            find: String::new(),
            sort: String::new(),
            scroll: 0.,
            revealed: 0,
        });
        if immediate {
            self.remember_search();
        }
    }
    pub(super) fn remember_search(&mut self) {
        let term = self.query.trim().to_string();
        if term.is_empty()
            || term.chars().count() > 120
            || term.contains("youtu.be/")
            || term.contains("youtube.com/")
        {
            return;
        }
        self.recent_searches
            .retain(|t| !t.eq_ignore_ascii_case(&term));
        self.recent_searches.insert(0, term);
        self.recent_searches.truncate(10);
        let _ = self.core.setting(
            "recentSearches".into(),
            Some(json!(self.recent_searches).to_string()),
        );
    }
    pub(super) fn recent(&mut self, term: String, remove: bool) {
        if remove {
            self.recent_searches
                .retain(|t| !term.is_empty() && t != &term);
            let _ = self.core.setting(
                "recentSearches".into(),
                Some(json!(self.recent_searches).to_string()),
            );
            self.render(false);
        } else {
            self.search_for(term, true);
        }
    }
    pub(super) fn filter_search(&mut self, filter: String) {
        if self.search_filter == filter || self.page != "Search" {
            return;
        }
        let special = |s: &str| matches!(s, "youtube" | "library");
        let reload = special(&filter) || special(&self.search_filter);
        self.search_filter = filter;
        self.revealed = 0;
        if reload && !self.query.is_empty() {
            self.loading = true;
            self.status.clear();
            self.reload();
        } else {
            self.filter_rows();
        }
        self.render(false);
    }
    pub(super) fn find_tracks(&mut self, text: String) {
        if self.find == text {
            return;
        }
        self.find = text;
        self.revealed = 0;
        self.filter_rows();
        self.render(false);
    }
    pub(super) fn sort_tracks(&mut self, order: String) {
        if let Some(key) = sort_key(&self.page, &self.context) {
            let _ = self.core.setting(key, Some(order.clone()));
        }
        self.page_bar_key.clear();
        self.sort = order;
        self.revealed = 0;
        self.filter_rows();
        self.render(false);
    }
    pub(super) fn edit_order(&mut self, on: bool) {
        self.editing_order =
            on && self.context["kind"] == "playlists" && self.context["readonly"] != true;
        self.page_bar_key.clear();
        self.filter_rows();
        self.render(false);
    }
    pub(super) fn filter_rows(&mut self) {
        self.extra = self.source_extra.clone();
        if self.editing_order {
            self.rows.clone_from(&self.source_rows);
            return;
        }
        if self.page == "Search"
            && !self.resolved()
            && matches!(self.search_filter.as_str(), "artists" | "albums" | "songs")
        {
            let (rows, sections) = ui::filter_search(
                &self.source_rows,
                &self.source_extra["sections"],
                &self.search_filter,
            );
            self.rows = rows;
            if self.extra.is_object() {
                self.extra["sections"] = sections;
            }
        } else {
            let needle = self.find.trim().to_lowercase();
            self.rows = self
                .source_rows
                .iter()
                .filter(|r| ui::matches(r, &needle))
                .cloned()
                .collect();
            order(&mut self.rows, &self.sort, self.page == "Liked Songs");
        }
    }
}

fn sort_key(page: &str, context: &Value) -> Option<String> {
    match page {
        "Liked Songs" => Some("collectionSort.liked".into()),
        "Collection" if context["kind"] == "playlists" => Some(format!(
            "collectionSort.playlists.{}",
            context["id"].as_str()?
        )),
        _ => None,
    }
}

fn order(rows: &mut [Value], key: &str, liked: bool) {
    match key {
        "added" => rows.sort_by_cached_key(|s| {
            std::cmp::Reverse(
                s[if liked { "starred" } else { "created" }]
                    .as_str()
                    .unwrap_or("")
                    .to_owned(),
            )
        }),
        "title" | "album" | "artist" => rows.sort_by_cached_key(|r| {
            (
                r[key].as_str().unwrap_or("").to_lowercase(),
                title(r).to_lowercase(),
            )
        }),
        _ => {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn display_sort_preserves_edit_target_and_likes_use_star_time() {
        let mut rows = vec![
            json!({"title":"Zulu","playlistIndex":0,"starred":"2026-12-03","created":"2026-11-21"}),
            json!({"title":"Alfa","playlistIndex":1,"starred":"2026-12-01","created":"2026-12-08"}),
        ];
        order(&mut rows, "title", false);
        assert_eq!(rows[0]["playlistIndex"], 1);
        order(&mut rows, "added", true);
        assert_eq!(rows[0]["playlistIndex"], 0);
    }
}
