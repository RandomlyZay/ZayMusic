//! User-triggered "Report a problem" dialog and the payload it posts to the
//! gateway. Only this app's own window is captured; paths, headers, account
//! details and credential-shaped text are never copied into the report.
use std::{
    collections::VecDeque,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Mutex,
    },
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use base64::Engine as _;
use relm4::adw::{self, prelude::*};
use relm4::gtk::{self, glib, graphene};
use serde_json::{json, Map, Value};

use crate::App;

const APP_NAME: &str = "ZayMusic";
const MAX_RECENT_ERRORS: usize = 20;
const MAX_RECENT_REQUESTS: usize = 30;
const MAX_NOTE_CHARS: usize = 4000;
const MAX_TEXT_CHARS: usize = 300;
const MAX_REQUEST_PATH_CHARS: usize = 512;
const MAX_QUERY_VALUE_CHARS: usize = 160;
const MAX_REPORT_BODY_BYTES: usize = 20 * 1024 * 1024;
const MAX_SCREENSHOT_EDGE: i32 = 8192;
const MAX_SCREENSHOT_PIXELS: i64 = 16_000_000;
const MAX_SCREENSHOT_PNG_BYTES: usize = 8 * 1024 * 1024;
const PNG_SIGNATURE: &[u8] = b"\x89PNG\r\n\x1a\n";
const SENT_ITEMS: &[(&str, &str)] = &[
    ("view-grid-symbolic", "Current screen and open dialogs"),
    ("computer-symbolic", "App build and desktop details"),
    (
        "audio-x-generic-symbolic",
        "Current track, queue, labels and search text",
    ),
    ("dialog-information-symbolic", "Recent errors and requests"),
    ("camera-photo-symbolic", "Screenshot of this app window"),
];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Phase {
    Idle,
    Sending,
    Sent,
    Failed,
}

/// One POST per dialog presentation; failure may retry, late replies after
/// closing are ignored.
struct ReportGate {
    phase: Phase,
    closed: bool,
}

impl ReportGate {
    fn new() -> Self {
        Self {
            phase: Phase::Idle,
            closed: false,
        }
    }
    fn begin(&mut self) -> bool {
        if self.closed || !matches!(self.phase, Phase::Idle | Phase::Failed) {
            return false;
        }
        self.phase = Phase::Sending;
        true
    }
    fn close(&mut self) {
        self.closed = true;
    }
    fn receive(&mut self, success: bool) -> Option<Phase> {
        if self.closed || self.phase != Phase::Sending {
            return None;
        }
        self.phase = if success { Phase::Sent } else { Phase::Failed };
        Some(self.phase)
    }
    fn is_sent_open(&self) -> bool {
        !self.closed && self.phase == Phase::Sent
    }
}

struct ReportBase {
    build: String,
    platform: String,
    user_agent: String,
    viewport_width: f64,
    viewport_height: f64,
    device_pixel_ratio: f64,
    screen: String,
    ui_state: Value,
    errors: Vec<Value>,
    requests: Vec<Value>,
    screenshot: Option<String>,
}

// Keep the diagnostic structure useful without copying raw service payloads.
// Song data can carry local paths, owner fields and signed artwork/preview URLs.
fn report_item(value: &Value) -> Value {
    let Some(fields) = value.as_object() else {
        return Value::Null;
    };
    let mut result = Map::new();
    for key in [
        "id",
        "title",
        "name",
        "kind",
        "browseKind",
        "artist",
        "album",
        "duration",
        "track",
        "year",
        "artistMode",
        "songCount",
        "source",
        "viaRadio",
        "autoplay",
    ] {
        if let Some(v) = fields.get(key) {
            let entry = match v {
                Value::String(text) => json!(sanitize_text(text)),
                Value::Number(_) | Value::Bool(_) => v.clone(),
                _ => continue,
            };
            result.insert(key.into(), entry);
        }
    }
    Value::Object(result)
}

fn report_queue(queue: &Value) -> Value {
    let mut state = json!({"index":queue["index"],"shuffle":queue["shuffle"],"repeat":queue["repeat"],
        "shufflePos":queue["shufflePos"], "activeSong":report_item(&queue["activeSong"])});
    for name in ["queue", "secondaryQueue", "history"] {
        let rows = queue[name]
            .as_array()
            .map(Vec::as_slice)
            .unwrap_or_default();
        state[format!("{name}Count")] = json!(rows.len());
        // Bound long library shuffles around the current cursor.
        let start = match name {
            "queue" => (queue["index"].as_u64().unwrap_or(0) as usize).saturating_sub(5),
            "history" => rows.len().saturating_sub(20),
            _ => 0,
        };
        state[format!("{name}Offset")] = json!(start);
        state[name] = json!(rows
            .iter()
            .skip(start)
            .take(50)
            .map(report_item)
            .collect::<Vec<_>>());
    }
    state
}

impl App {
    fn report_screen(&self) -> String {
        let mut parts = vec![match self.page.as_str() {
            "Collection" | "Shelf" | "Label" if !self.header.is_empty() => {
                sanitize_text(&self.header)
            }
            other => other.to_string(),
        }];
        if self.queue_dialog.is_some() {
            parts.push("Play queue dialog".into());
        }
        parts.push("Report a problem dialog".into());
        parts.join(" / ")
    }

    fn report_ui_state(&self) -> Value {
        let mut state = Map::new();
        state.insert("current_track".into(), report_item(&self.current));
        state.insert("playing".into(), json!(self.playing));
        state.insert("position".into(), json!(self.position));
        state.insert("duration".into(), json!(self.duration));
        state.insert("shuffle".into(), json!(self.shuffle));
        state.insert("repeat".into(), json!(self.repeat));
        state.insert("autoplay".into(), json!(self.autoplay_enabled));
        state.insert(
            "radio_error".into(),
            json!(sanitize_text(&self.last_radio_error)),
        );
        state.insert(
            "labels".into(),
            json!(self.playlists.iter().map(report_item).collect::<Vec<_>>()),
        );
        state.insert("search_text".into(), json!(sanitize_text(&self.query)));
        state.insert(
            "library_search_text".into(),
            json!(sanitize_text(&self.sidebar.text)),
        );
        state.insert(
            "collection_search_text".into(),
            json!(sanitize_text(&self.find)),
        );
        state.insert("search_filter".into(), json!(self.search_filter));
        state.insert("sort".into(), json!(self.sort));
        state.insert("page".into(), json!(self.page));
        state.insert("header".into(), json!(sanitize_text(&self.header)));
        state.insert("context".into(), report_item(&self.context));
        state.insert(
            "offline".into(),
            json!(self.offline || self.library.offline),
        );
        state.insert(
            "downloads".into(),
            json!({
                "status": self.progress.status,
                "total": self.progress.total,
                "ready": self.progress.ready,
                "paused": self.progress.paused,
            }),
        );
        if let Ok(text) = self.core.queue_command("{}".into()) {
            let snapshot = serde_json::from_str::<Value>(&text).unwrap_or(Value::Null);
            if snapshot.as_object().is_some_and(|map| !map.is_empty()) {
                state.insert("queue".into(), report_queue(&snapshot["state"]));
                state.insert(
                    "upcoming".into(),
                    json!(snapshot["upcoming"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .map(report_item)
                        .collect::<Vec<_>>()),
                );
                state.insert("queue_context".into(), report_item(&snapshot["context"]));
            }
        }
        Value::Object(state)
    }

    /// Opens the native report dialog. The snapshot of the app state and the
    /// screenshot are taken now, at invocation, and only the note changes later.
    pub(super) fn report_problem(&self) {
        if self.window.visible_dialog().is_some() {
            return;
        }
        let screenshot = screenshot_data_url(&self.window);
        let now = timestamp_now();
        let build = build_string();
        let platform = platform_string();
        let base = Arc::new(ReportBase {
            build: build.clone(),
            platform: platform.clone(),
            user_agent: format!("{APP_NAME}/{build} ({platform})"),
            viewport_width: self.window.width() as f64,
            viewport_height: self.window.height() as f64,
            device_pixel_ratio: self.window.scale_factor() as f64,
            screen: self.report_screen(),
            ui_state: self.report_ui_state(),
            errors: error_entries(&self.errors, &now),
            requests: self
                .core
                .recent_requests()
                .ok()
                .map(|raw| recent_requests(&raw))
                .unwrap_or_default(),
            screenshot,
        });
        let server = self.server.clone();
        let gate = Arc::new(Mutex::new(ReportGate::new()));

        let dialog = adw::Dialog::builder()
            .title("Report a problem")
            .content_width(460)
            .content_height(562)
            .build();
        let toolbar = adw::ToolbarView::new();
        let header = adw::HeaderBar::new();
        let header_title = gtk::Label::new(Some("Report a problem"));
        header_title.add_css_class("title");
        header.set_title_widget(Some(&header_title));
        toolbar.add_top_bar(&header);

        let content = gtk::Box::new(gtk::Orientation::Vertical, 14);
        content.set_margin_top(18);
        content.set_margin_bottom(20);
        content.set_margin_start(20);
        content.set_margin_end(20);

        let note_view = gtk::TextView::new();
        note_view.set_wrap_mode(gtk::WrapMode::WordChar);
        note_view.set_accepts_tab(false);
        note_view.set_top_margin(10);
        note_view.set_bottom_margin(10);
        note_view.set_left_margin(12);
        note_view.set_right_margin(12);
        note_view.set_pixels_above_lines(2);
        note_view.set_pixels_below_lines(2);
        note_view.set_widget_name("report-note");
        let prompt = "What went wrong? (optional)";
        note_view.update_property(&[gtk::accessible::Property::Label(prompt)]);
        let note_buffer = note_view.buffer();

        let placeholder = gtk::Label::new(Some(prompt));
        placeholder.set_halign(gtk::Align::Start);
        placeholder.set_valign(gtk::Align::Start);
        placeholder.set_margin_start(14);
        placeholder.set_margin_top(9);
        placeholder.add_css_class("dim");
        placeholder.set_can_target(false);
        let placeholder_weak = placeholder.downgrade();
        note_buffer.connect_changed(move |buffer| {
            if let Some(label) = placeholder_weak.upgrade() {
                let (start, end) = buffer.bounds();
                label.set_visible(buffer.text(&start, &end, false).is_empty());
            }
        });

        let note_overlay = gtk::Overlay::new();
        note_overlay.set_child(Some(&note_view));
        note_overlay.add_overlay(&placeholder);
        let note_scroll = gtk::ScrolledWindow::new();
        note_scroll.set_min_content_height(88);
        note_scroll.set_max_content_height(180);
        note_scroll.set_propagate_natural_height(true);
        note_scroll.set_policy(gtk::PolicyType::Never, gtk::PolicyType::Automatic);
        note_scroll.add_css_class("card");
        note_scroll.set_child(Some(&note_overlay));
        content.append(&note_scroll);

        let section = gtk::Label::new(Some("What will be sent"));
        section.set_xalign(0.0);
        section.add_css_class("heading");
        content.append(&section);

        let items = gtk::ListBox::new();
        items.add_css_class("boxed-list");
        items.set_selection_mode(gtk::SelectionMode::None);
        for &(icon, item) in SENT_ITEMS {
            if item.starts_with("Screenshot") && base.screenshot.is_none() {
                continue;
            }
            let row = gtk::ListBoxRow::new();
            row.set_activatable(false);
            row.set_selectable(false);
            let line = gtk::Box::new(gtk::Orientation::Horizontal, 10);
            line.set_margin_top(10);
            line.set_margin_bottom(10);
            line.set_margin_start(12);
            line.set_margin_end(12);
            let check = gtk::Image::from_icon_name(icon);
            check.set_valign(gtk::Align::Start);
            check.add_css_class("dim");
            let label = gtk::Label::new(Some(item));
            label.set_xalign(0.0);
            label.set_hexpand(true);
            label.set_wrap(true);
            label.set_wrap_mode(gtk::pango::WrapMode::WordChar);
            label.add_css_class("dim");
            line.append(&check);
            line.append(&label);
            row.set_child(Some(&line));
            items.append(&row);
        }
        content.append(&items);

        let send_content = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        send_content.set_halign(gtk::Align::Center);
        send_content.set_size_request(-1, 44);
        send_content.set_accessible_role(gtk::AccessibleRole::Status);
        send_content.add_css_class("report-status");
        send_content.set_visible(false);
        let spinner = gtk::Spinner::new();
        spinner.set_visible(false);
        spinner.set_size_request(20, 20);
        spinner.set_valign(gtk::Align::Center);
        let sent_check = gtk::Image::from_icon_name("object-select-symbolic");
        sent_check.set_visible(false);
        sent_check.set_valign(gtk::Align::Center);
        let send_label = gtk::Label::new(None);
        send_content.append(&spinner);
        send_content.append(&sent_check);
        send_content.append(&send_label);

        let send_button = gtk::Button::with_label("Send");
        send_button.add_css_class("suggested-action");
        send_button.add_css_class("pill");
        send_button.set_halign(gtk::Align::Fill);
        send_button.set_hexpand(true);
        send_button.set_size_request(-1, 44);
        send_button.set_widget_name("report-send");
        send_button.set_tooltip_text(Some("Send"));
        send_button.update_property(&[gtk::accessible::Property::Label("Send")]);

        let error_label = gtk::Label::new(Some("Couldn’t send. Try again."));
        error_label.set_wrap(true);
        error_label.set_wrap_mode(gtk::pango::WrapMode::WordChar);
        error_label.add_css_class("warning-text");
        error_label.set_accessible_role(gtk::AccessibleRole::Alert);
        error_label.set_xalign(0.5);
        error_label.set_visible(false);
        error_label.set_widget_name("report-error");
        let footer = gtk::Box::new(gtk::Orientation::Vertical, 12);
        footer.set_margin_start(20);
        footer.set_margin_end(20);
        footer.set_margin_bottom(20);
        footer.append(&error_label);
        footer.append(&send_button);
        footer.append(&send_content);
        let scroll = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .propagate_natural_height(true)
            .child(&content)
            .build();
        toolbar.set_content(Some(&scroll));
        toolbar.add_bottom_bar(&footer);
        dialog.set_child(Some(&toolbar));

        let weak_button = glib::SendWeakRef::from(send_button.downgrade());
        let weak_spinner = glib::SendWeakRef::from(spinner.downgrade());
        let weak_check = glib::SendWeakRef::from(sent_check.downgrade());
        let weak_label = glib::SendWeakRef::from(send_label.downgrade());
        let weak_error = glib::SendWeakRef::from(error_label.downgrade());
        let weak_dialog = glib::SendWeakRef::from(dialog.downgrade());
        let click_gate = gate.clone();
        let click_server = server;
        let click_base = base;
        send_button.connect_clicked(move |_| {
            let (Some(button), Some(spinner), Some(check), Some(label), Some(error)) = (
                weak_button.upgrade(),
                weak_spinner.upgrade(),
                weak_check.upgrade(),
                weak_label.upgrade(),
                weak_error.upgrade(),
            ) else {
                return;
            };
            let begun = click_gate
                .lock()
                .map(|mut gate| gate.begin())
                .unwrap_or(false);
            if !begun {
                return;
            }
            let (start, end) = note_buffer.bounds();
            let note = clip_note(&note_buffer.text(&start, &end, true));
            apply_phase(&button, &spinner, &check, &label, &error, Phase::Sending);

            let report = make_report(&click_base, &note, report_id(), timestamp_now());
            let job = endpoint_url(&click_server)
                .and_then(|url| encode_body(report).map(|body| (url, body)));
            let agent = click_base.user_agent.clone();
            let worker_gate = click_gate.clone();
            let worker_button = weak_button.clone();
            let worker_spinner = weak_spinner.clone();
            let worker_check = weak_check.clone();
            let worker_label = weak_label.clone();
            let worker_error = weak_error.clone();
            let worker_dialog = weak_dialog.clone();
            std::thread::spawn(move || {
                let success = match job {
                    Some((url, body)) => post_report(url.as_str(), &body, &agent),
                    None => false,
                };
                glib::MainContext::default().invoke(move || {
                    let updated = worker_gate
                        .lock()
                        .ok()
                        .and_then(|mut gate| gate.receive(success));
                    let Some(phase) = updated else {
                        return;
                    };
                    if let (Some(button), Some(spinner), Some(check), Some(label), Some(error)) = (
                        worker_button.upgrade(),
                        worker_spinner.upgrade(),
                        worker_check.upgrade(),
                        worker_label.upgrade(),
                        worker_error.upgrade(),
                    ) {
                        apply_phase(&button, &spinner, &check, &label, &error, phase);
                    }
                    if phase == Phase::Sent {
                        let close_gate = worker_gate.clone();
                        let close_dialog = worker_dialog.clone();
                        glib::timeout_add_local_once(Duration::from_millis(650), move || {
                            let still_sent = close_gate
                                .lock()
                                .map(|gate| gate.is_sent_open())
                                .unwrap_or(false);
                            if still_sent {
                                if let Some(dialog) = close_dialog.upgrade() {
                                    let _ = dialog.close();
                                }
                            }
                        });
                    }
                });
            });
        });

        let closed_gate = gate.clone();
        dialog.connect_closed(move |_| {
            if let Ok(mut gate) = closed_gate.lock() {
                gate.close();
            }
        });
        dialog.present(Some(&self.window));
        let _ = note_view.grab_focus();
    }
}

fn apply_phase(
    button: &gtk::Button,
    spinner: &gtk::Spinner,
    check: &gtk::Image,
    label: &gtk::Label,
    error: &gtk::Label,
    phase: Phase,
) {
    let (title, sensitive) = match phase {
        Phase::Sending => {
            spinner.set_visible(true);
            spinner.start();
            check.set_visible(false);
            error.set_visible(false);
            ("Sending…", false)
        }
        Phase::Sent => {
            spinner.stop();
            spinner.set_visible(false);
            check.set_visible(true);
            error.set_visible(false);
            ("Sent", false)
        }
        Phase::Idle | Phase::Failed => {
            spinner.stop();
            spinner.set_visible(false);
            check.set_visible(false);
            error.set_visible(phase == Phase::Failed);
            ("Send", true)
        }
    };
    label.set_text(title);
    // A progress message is status text and must remain legible in themes
    // that dim inactive controls. The send gate still rejects duplicate sends.
    button.set_visible(sensitive);
    if let Some(status) = label.parent() {
        status.set_visible(!sensitive);
    }
}

/// Renders this app window only through a widget paintable. Returns no image
/// when the window is unrealized, too large, or the renderer is unavailable.
fn screenshot_data_url(window: &adw::ApplicationWindow) -> Option<String> {
    let width = window.width();
    let height = window.height();
    let scale = window.scale_factor();
    if !screenshot_allowed(width, height, scale) {
        return None;
    }
    // Capture the content's render node. A native window is not a
    // drawable child in GTK and can produce an empty WidgetPaintable.
    let content = window.content()?;
    let paintable = gtk::WidgetPaintable::new(Some(&content));
    let snapshot = gtk::Snapshot::new();
    paintable.snapshot(&snapshot, width as f64, height as f64);
    let node = snapshot.to_node().or_else(|| {
        let snapshot = gtk::Snapshot::new();
        content.parent()?.snapshot_child(&content, &snapshot);
        snapshot.to_node()
    })?;
    let renderer = window.native()?.renderer()?;
    let viewport = graphene::Rect::new(0.0, 0.0, width as f32, height as f32);
    let texture = renderer.render_texture(&node, Some(&viewport));
    let png = texture.save_to_png_bytes();
    let png: &[u8] = png.as_ref();
    if png.is_empty() || png.len() > MAX_SCREENSHOT_PNG_BYTES || !png.starts_with(PNG_SIGNATURE) {
        return None;
    }
    Some(format!(
        "data:image/png;base64,{}",
        base64::engine::general_purpose::STANDARD.encode(png)
    ))
}

fn screenshot_allowed(width: i32, height: i32, scale: i32) -> bool {
    if width <= 0
        || height <= 0
        || scale <= 0
        || width > MAX_SCREENSHOT_EDGE
        || height > MAX_SCREENSHOT_EDGE
    {
        return false;
    }
    let pixels = (width as i64)
        .saturating_mul(height as i64)
        .saturating_mul((scale as i64).saturating_mul(scale as i64));
    pixels <= MAX_SCREENSHOT_PIXELS
}

fn build_string() -> String {
    clean_build(option_env!("ZAY_REVISION").unwrap_or(""))
}

fn clean_build(raw: &str) -> String {
    let cleaned: String = raw
        .trim()
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
        .take(64)
        .collect();
    let cleaned = cleaned.trim_matches('.');
    if cleaned.is_empty() {
        "local".into()
    } else {
        cleaned.to_string()
    }
}

fn env_hint(name: &str) -> Option<String> {
    let raw = std::env::var_os(name)?;
    clean_env_hint(&raw.to_string_lossy())
}

fn clean_env_hint(raw: &str) -> Option<String> {
    if raw.is_empty() || raw.chars().any(|c| c == '/' || c == '\\' || c.is_control()) {
        return None;
    }
    let cleaned: String = raw
        .chars()
        .map(|c| {
            if c == ':' {
                ' '
            } else if c.is_ascii_alphanumeric() || matches!(c, ' ' | '-' | '_' | '.') {
                c
            } else {
                ' '
            }
        })
        .collect();
    let collapsed = cleaned.split_whitespace().collect::<Vec<_>>().join(" ");
    if collapsed.is_empty() {
        None
    } else {
        Some(collapsed.chars().take(48).collect())
    }
}

fn platform_string() -> String {
    let mut parts = vec![format!("Linux {}", std::env::consts::ARCH)];
    if let Some(desktop) = env_hint("XDG_CURRENT_DESKTOP") {
        parts.push(desktop);
    }
    if let Some(session) = env_hint("XDG_SESSION_TYPE") {
        parts.push(session);
    }
    parts.push(format!(
        "GTK {}.{}.{}",
        gtk::major_version(),
        gtk::minor_version(),
        gtk::micro_version()
    ));
    parts.join(" · ")
}

fn report_id() -> String {
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    let sequence = COUNTER.fetch_add(1, Ordering::Relaxed);
    format!(
        "linux-{:x}-{:x}-{:x}",
        now.as_nanos(),
        std::process::id(),
        sequence
    )
}

fn timestamp_now() -> String {
    glib::DateTime::now_utc()
        .and_then(|date| date.format_iso8601())
        .map(|text| text.to_string())
        .unwrap_or_default()
}

fn clip_note(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.chars().count() <= MAX_NOTE_CHARS {
        trimmed.to_string()
    } else {
        trimmed
            .chars()
            .take(MAX_NOTE_CHARS)
            .collect::<String>()
            .trim_end()
            .to_string()
    }
}

fn make_report(base: &ReportBase, note: &str, id: String, created_at: String) -> Value {
    json!({
        "id": id,
        "created_at": created_at,
        "app": APP_NAME,
        "build": base.build,
        "platform": base.platform,
        "user_agent": base.user_agent,
        "viewport": {
            "width": base.viewport_width,
            "height": base.viewport_height,
        },
        "device_pixel_ratio": base.device_pixel_ratio,
        "screen": base.screen,
        "ui_state": base.ui_state,
        "note": note,
        "recent_errors": base.errors,
        "recent_requests": base.requests,
        "screenshot": base.screenshot.clone().map(Value::String).unwrap_or(Value::Null),
    })
}

fn encode_body(report: Value) -> Option<Vec<u8>> {
    encode_body_limit(report, MAX_REPORT_BODY_BYTES)
}

fn encode_body_limit(mut report: Value, limit: usize) -> Option<Vec<u8>> {
    let mut body = serde_json::to_vec(&report).ok()?;
    if body.len() <= limit {
        return Some(body);
    }
    if report
        .get("screenshot")
        .is_some_and(|value| value.is_string())
    {
        report["screenshot"] = Value::Null;
        body = serde_json::to_vec(&report).ok()?;
        if body.len() <= limit {
            return Some(body);
        }
    }
    None
}

fn endpoint_url(server: &str) -> Option<reqwest::Url> {
    let trimmed = server.trim();
    let mut url = reqwest::Url::parse(trimmed).ok()?;
    if !matches!(url.scheme(), "http" | "https")
        || url.host_str().is_none_or(str::is_empty)
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return None;
    }
    let base = url.path().trim_end_matches('/');
    url.set_path(&format!("{base}/api/agent-reports"));
    url.set_query(None);
    url.set_fragment(None);
    Some(url)
}

fn post_report(url: &str, body: &[u8], user_agent: &str) -> bool {
    let Ok(client) = reqwest::blocking::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(Duration::from_secs(30))
        .build()
    else {
        return false;
    };
    let response = client
        .post(url)
        .header(reqwest::header::CONTENT_TYPE, "application/json")
        .header(reqwest::header::ACCEPT, "application/json")
        .header(reqwest::header::USER_AGENT, user_agent)
        .body(body.to_vec())
        .send();
    response.is_ok_and(|response| response.status().is_success())
}

fn error_entries(errors: &VecDeque<String>, timestamp: &str) -> Vec<Value> {
    let skip = errors.len().saturating_sub(MAX_RECENT_ERRORS);
    errors
        .iter()
        .skip(skip)
        .filter_map(|raw| {
            let message = sanitize_text(raw);
            if message.trim().is_empty() {
                return None;
            }
            Some(json!({
                "timestamp": timestamp,
                "type": "error",
                "message": message,
                "stack": [],
            }))
        })
        .collect()
}

fn recent_requests(raw: &str) -> Vec<Value> {
    let items = serde_json::from_str::<Value>(raw)
        .ok()
        .and_then(|value| value.as_array().cloned())
        .unwrap_or_default();
    let skip = items.len().saturating_sub(MAX_RECENT_REQUESTS);
    items
        .iter()
        .skip(skip)
        .filter_map(|item| {
            let object = item.as_object()?;
            let method = match object.get("method").and_then(Value::as_str) {
                Some(method @ ("GET" | "POST" | "DELETE" | "PUT" | "PATCH")) => method.to_owned(),
                _ => "OTHER".into(),
            };
            let path =
                sanitize_request_path(object.get("path").and_then(Value::as_str).unwrap_or(""));
            let status = object
                .get("status")
                .and_then(Value::as_u64)
                .filter(|status| *status <= 999)
                .map(Value::from)
                .unwrap_or(Value::Null);
            let duration_ms = object
                .get("duration_ms")
                .and_then(Value::as_f64)
                .filter(|value| value.is_finite() && *value >= 0.0)
                .unwrap_or(0.0);
            let error = object
                .get("error")
                .and_then(Value::as_str)
                .map(sanitize_text)
                .filter(|message| !message.is_empty())
                .map(Value::String)
                .unwrap_or(Value::Null);
            Some(json!({
                "method": method,
                "path": path,
                "status": status,
                "duration_ms": duration_ms,
                "error": error,
            }))
        })
        .collect()
}

const SENSITIVE_MARKERS: &[&str] = &[
    "authorization:",
    "authorization=",
    "proxy-authorization",
    "cookie:",
    "set-cookie:",
    "password=",
    "passwd=",
    "pwd=",
    "token=",
    "access_token=",
    "refresh_token=",
    "secret=",
    "client_secret=",
    "api_key=",
    "apikey=",
    "x-api-key:",
    "bearer ",
    "session=",
];

fn sanitize_text(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let bounded: String = trimmed.chars().take(2000).collect();
    let lower = bounded.to_ascii_lowercase();
    if bounded.chars().any(|c| c.is_control())
        || SENSITIVE_MARKERS
            .iter()
            .any(|marker| lower.contains(marker))
    {
        return "Details redacted.".into();
    }
    bounded
        .split_whitespace()
        .map(|word| {
            let word_lower = word.to_ascii_lowercase();
            if word_lower.contains("http://")
                || word_lower.contains("https://")
                || word_lower.contains("file://")
            {
                "[url]"
            } else if contains_absolute_path(word) || word.contains('@') || looks_like_token(word) {
                "[redacted]"
            } else {
                word
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
        .chars()
        .take(MAX_TEXT_CHARS)
        .collect()
}

fn contains_absolute_path(raw: &str) -> bool {
    let word = raw.trim_matches(|c: char| {
        matches!(
            c,
            '"' | '\'' | '(' | ')' | '[' | ']' | '<' | '>' | ',' | ';' | '{' | '}'
        )
    });
    let lower = word.to_ascii_lowercase();
    lower.starts_with("/home/")
        || lower.starts_with("/users/")
        || lower.starts_with("/root/")
        || lower.starts_with("/tmp/")
        || lower.starts_with("/var/")
        || lower.starts_with("/etc/")
        || lower.starts_with("/opt/")
        || lower.starts_with("/usr/")
        || lower.starts_with("/srv/")
        || lower.starts_with("/mnt/")
        || lower.starts_with("/media/")
        || lower.starts_with("~/")
        || lower.starts_with("file://")
        || lower.contains("../")
        || is_windows_path(word)
}

fn is_windows_path(word: &str) -> bool {
    let bytes = word.as_bytes();
    bytes.len() > 2
        && bytes[0].is_ascii_alphabetic()
        && bytes[1] == b':'
        && (word.contains('\\') || word.contains('/'))
}

fn looks_like_token(raw: &str) -> bool {
    let clean = raw.trim_matches(|c: char| {
        !c.is_alphanumeric() && !matches!(c, '-' | '_' | '+' | '/' | '=' | '.')
    });
    clean.len() >= 24
        && clean
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '+' | '/' | '=' | '.'))
}

fn sanitize_request_path(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let path_query = if trimmed.contains("://") {
        match reqwest::Url::parse(trimmed) {
            Ok(url) => {
                let mut value = url.path().to_owned();
                if let Some(query) = url.query() {
                    value.push('?');
                    value.push_str(query);
                }
                value
            }
            Err(_) => "/[redacted]".into(),
        }
    } else {
        trimmed.to_owned()
    };
    let (path, query) = match path_query.split_once('?') {
        Some((path, query)) => (path, Some(query)),
        None => (path_query.as_str(), None),
    };
    let mut out = sanitize_path_component(path);
    if let Some(query) = query {
        let pairs: Vec<String> = query
            .split('&')
            .filter(|pair| !pair.is_empty())
            .map(|pair| {
                let (key, value) = pair.split_once('=').unwrap_or((pair, ""));
                let decoded_key = percent_decode_lossy(key).to_ascii_lowercase();
                let clean_key = clean_query_key(key);
                if is_sensitive_query_key(&decoded_key) {
                    format!("{clean_key}=[redacted]")
                } else {
                    format!("{clean_key}={}", sanitize_query_value(value))
                }
            })
            .collect();
        if !pairs.is_empty() {
            out.push('?');
            out.push_str(&pairs.join("&"));
        }
    }
    out.chars().take(MAX_REQUEST_PATH_CHARS).collect()
}

fn sanitize_path_component(path: &str) -> String {
    if path.is_empty() {
        return "/".into();
    }
    let decoded = percent_decode_lossy(path).to_ascii_lowercase();
    if path.chars().any(|c| c.is_control())
        || decoded.contains("://")
        || decoded.contains("token=")
        || decoded.contains("password=")
        || decoded.contains("secret=")
        || decoded.contains("/home/")
        || decoded.contains("/users/")
        || decoded.contains("/tmp/")
        || decoded.contains("/var/")
        || decoded.contains("/etc/")
        || decoded.contains("file://")
        || decoded
            .split('/')
            .any(|segment| segment == ".." || segment == ".")
    {
        return "/[redacted]".into();
    }
    let cleaned: String = path
        .chars()
        .filter(|c| {
            c.is_ascii_alphanumeric()
                || matches!(c, '/' | '-' | '_' | '.' | '~' | '%' | ':' | '@' | '+' | '=')
        })
        .take(MAX_REQUEST_PATH_CHARS)
        .collect();
    if cleaned.is_empty() {
        "/".into()
    } else if cleaned.starts_with('/') {
        cleaned
    } else {
        format!("/{cleaned}")
    }
}

fn clean_query_key(key: &str) -> String {
    let decoded = percent_decode_lossy(key);
    let cleaned: String = decoded
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.'))
        .take(32)
        .collect();
    if cleaned.is_empty() {
        "param".into()
    } else {
        cleaned
    }
}

fn is_sensitive_query_key(key: &str) -> bool {
    matches!(
        key,
        "u" | "p"
            | "t"
            | "s"
            | "c"
            | "v"
            | "f"
            | "user"
            | "username"
            | "password"
            | "passwd"
            | "pwd"
            | "token"
            | "access_token"
            | "refresh_token"
            | "secret"
            | "key"
            | "api_key"
            | "apikey"
            | "auth"
            | "authorization"
            | "cookie"
            | "session"
            | "account"
            | "email"
            | "code"
    ) || key.contains("token")
        || key.contains("secret")
        || key.contains("password")
        || key.contains("authorization")
        || key.contains("api_key")
        || key.contains("apikey")
        || key.contains("cookie")
        || key.contains("session")
        || key.contains("email")
        || key.contains("account")
}

fn sanitize_query_value(raw: &str) -> String {
    let decoded = percent_decode_lossy(raw);
    let lower = decoded.to_ascii_lowercase();
    if decoded.chars().any(|c| c.is_control())
        || SENSITIVE_MARKERS
            .iter()
            .any(|marker| lower.contains(marker))
        || decoded.contains('@')
        || contains_absolute_path(&decoded)
        || looks_like_token(&decoded)
    {
        return "[redacted]".into();
    }
    raw.chars()
        .filter(|c| !c.is_control())
        .take(MAX_QUERY_VALUE_CHARS)
        .collect()
}

fn percent_decode_lossy(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index] == b'%' && index + 2 < bytes.len() {
            if let (Some(high), Some(low)) =
                (hex_value(bytes[index + 1]), hex_value(bytes[index + 2]))
            {
                out.push(high * 16 + low);
                index += 3;
                continue;
            }
        }
        out.push(bytes[index]);
        index += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex_value(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        b'A'..=b'F' => Some(byte - b'A' + 10),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn base(screenshot: Option<String>) -> ReportBase {
        ReportBase {
            build: "deadbeef".into(),
            platform: "Linux x86_64 · GNOME · GTK 4.14.4".into(),
            user_agent: "ZayMusic/deadbeef (Linux x86_64 · GNOME · GTK 4.14.4)".into(),
            viewport_width: 1260.0,
            viewport_height: 820.0,
            device_pixel_ratio: 1.0,
            screen: "Home / Report a problem dialog".into(),
            ui_state: json!({
                "current_track": {"title": "Fixture song"},
                "search_text": "fixture search",
                "labels": [{"name": "Fixture label"}],
            }),
            errors: vec![json!({"type": "error", "message": "boom", "stack": []})],
            requests: vec![json!({
                "method": "GET",
                "path": "/api/fetch/search?q=fixture",
                "status": 200,
                "duration_ms": 4,
                "error": null,
            })],
            screenshot,
        }
    }

    #[test]
    fn error_ring_keeps_last_twenty_oldest_first_and_redacts() {
        let mut errors = VecDeque::new();
        for index in 0..25 {
            errors.push_back(format!("failure {index}"));
        }
        errors.push_back(
            "GET https://user:secret@host/x failed at /home/isaiah/private password=hunter2".into(),
        );
        let entries = error_entries(&errors, "2026-01-01T00:00:00.000+00:00");
        assert_eq!(entries.len(), MAX_RECENT_ERRORS);
        assert_eq!(entries.first().unwrap()["message"], "failure 6");
        let last = entries.last().unwrap();
        assert_eq!(last["type"], "error");
        assert_eq!(last["timestamp"], "2026-01-01T00:00:00.000+00:00");
        assert_eq!(last["stack"], json!([]));
        let serialized = serde_json::to_string(&entries).unwrap();
        assert!(!serialized.contains("secret"));
        assert!(!serialized.contains("hunter2"));
        assert!(!serialized.contains("/home/isaiah"));
        assert!(!serialized.contains("https://"));
    }

    #[test]
    fn recent_requests_drops_headers_and_redacts_tokens_and_paths() {
        let raw = json!([
            {
                "method": "GET",
                "path": "https://user:pass@host/rest/search3?query=fixture&u=alice&token=abc123&s=signature",
                "status": 200,
                "duration_ms": 4.5,
                "error": null,
                "headers": {"Authorization": "Bearer super-secret-token", "Cookie": "sid=xyz"}
            },
            {
                "method": "POST",
                "path": "/api/fetch/home",
                "status": null,
                "duration_ms": 3,
                "error": "failed /home/isaiah/.cache/secret at http://host"
            },
            {
                "method": "GET",
                "path": "/api/fetch/search?q=%2Fhome%2Fisaiah%2Fsecret&page=2",
                "status": 500,
                "duration_ms": 9,
                "error": "Server returned HTTP 500"
            }
        ])
        .to_string();
        let entries = recent_requests(&raw);
        assert_eq!(entries.len(), 3);
        assert_eq!(entries[0]["method"], "GET");
        assert_eq!(
            entries[0]["path"],
            "/rest/search3?query=fixture&u=[redacted]&token=[redacted]&s=[redacted]"
        );
        let serialized = serde_json::to_string(&entries).unwrap();
        for secret in [
            "alice",
            "abc123",
            "signature",
            "super-secret-token",
            "sid=xyz",
            "Authorization",
            "Cookie",
            "/home/isaiah",
            "user:pass",
        ] {
            assert!(
                !serialized.contains(secret),
                "leaked {secret}: {serialized}"
            );
        }
        assert_eq!(entries[1]["status"], Value::Null);
        assert_eq!(entries[1]["error"], "failed [redacted] at [url]");
        assert_eq!(entries[2]["path"], "/api/fetch/search?q=[redacted]&page=2");
        assert_eq!(entries[2]["error"], "Server returned HTTP 500");
    }

    #[test]
    fn item_diagnostics_exclude_paths_urls_and_unknown_owner_fields() {
        let track = json!({"title":"River","artist":"A","duration":201,"owner":"private",
            "path":"/home/private/media","previewUrl":"https://invalid.test/private", "item":{"owner":"private"}});
        let page =
            report_queue(&json!({"index":80,"queue":vec![track.clone();120],"activeSong":track}));
        assert_eq!(
            page["activeSong"],
            json!({"title":"River","artist":"A","duration":201})
        );
        assert_eq!(page["queueCount"], 120);
        assert_eq!(page["queueOffset"], 75);
        assert_eq!(page["queue"][5]["title"], "River");
        assert!(!page.to_string().contains("private"));
    }

    #[test]
    fn make_report_has_every_gateway_field_and_data_url_screenshot() {
        let report = make_report(
            &base(Some("data:image/png;base64,iVBORw==".into())),
            "Playback stopped.",
            "report-1".into(),
            "1970-01-01T05:30:00.000+05:30".into(),
        );
        assert_eq!(report["created_at"], "1970-01-01T05:30:00.000+05:30");
        assert_eq!(report["app"], "ZayMusic");
        assert_eq!(report["build"], "deadbeef");
        assert_eq!(report["device_pixel_ratio"], 1.0);
        assert_eq!(report["screenshot"], "data:image/png;base64,iVBORw==");
        for key in [
            "id",
            "created_at",
            "app",
            "build",
            "platform",
            "user_agent",
            "viewport",
            "device_pixel_ratio",
            "screen",
            "ui_state",
            "note",
            "recent_errors",
            "recent_requests",
            "screenshot",
        ] {
            assert!(!report[key].is_null(), "missing {key}");
        }
        let roundtrip: Value = serde_json::from_slice(&encode_body(report).unwrap()).unwrap();
        assert_eq!(roundtrip["note"], "Playback stopped.");
    }

    #[test]
    fn send_gate_sends_once_ignores_late_replies_and_allows_retry() {
        let mut gate = ReportGate::new();
        assert!(gate.begin());
        assert!(!gate.begin(), "a second tap while sending is ignored");
        gate.close();
        assert_eq!(
            gate.receive(true),
            None,
            "late reply after closing is ignored"
        );
        assert_eq!(gate.phase, Phase::Sending);
        assert!(!gate.begin(), "a closed dialog cannot send again");

        let mut failed = ReportGate::new();
        assert!(failed.begin());
        assert_eq!(failed.receive(false), Some(Phase::Failed));
        assert!(failed.begin(), "a failed send can be retried");
        assert_eq!(failed.receive(true), Some(Phase::Sent));
        assert!(!failed.begin(), "a sent report is not posted twice");
    }

    #[test]
    fn endpoint_url_appends_under_base_path_without_credentials_or_query() {
        assert_eq!(
            endpoint_url("https://host:8445/").unwrap().as_str(),
            "https://host:8445/api/agent-reports"
        );
        assert_eq!(
            endpoint_url("http://127.0.0.1:1234/prefix/")
                .unwrap()
                .as_str(),
            "http://127.0.0.1:1234/prefix/api/agent-reports"
        );
        assert_eq!(
            endpoint_url("https://host/base?x=1#frag").unwrap().as_str(),
            "https://host/base/api/agent-reports"
        );
        for bad in ["not a server", "ftp://host/", "https://user:pass@host/"] {
            assert!(endpoint_url(bad).is_none(), "accepted {bad}");
        }
    }

    #[test]
    fn oversized_screenshot_and_note_fall_back_without_a_giant_body() {
        let huge = format!("data:image/png;base64,{}", "A".repeat(4096));
        let report = make_report(
            &base(Some(huge)),
            &"x".repeat(9000),
            "id".into(),
            "t".into(),
        );
        let full_len = serde_json::to_vec(&report).unwrap().len();
        let mut without = report.clone();
        without["screenshot"] = Value::Null;
        without["note"] = json!(clip_note(&"x".repeat(9000)));
        let trimmed_len = serde_json::to_vec(&without).unwrap().len();
        assert!(trimmed_len < full_len);

        let encoded = encode_body_limit(report.clone(), full_len - 1).unwrap();
        let decoded: Value = serde_json::from_slice(&encoded).unwrap();
        assert!(decoded["screenshot"].is_null());
        assert!(encoded.len() < full_len);
        assert!(encode_body_limit(report, trimmed_len - 1).is_none());
        assert_eq!(clip_note(&"x".repeat(9000)).chars().count(), MAX_NOTE_CHARS);
        let unicode = clip_note(&"é".repeat(MAX_NOTE_CHARS + 5));
        assert_eq!(unicode.chars().count(), MAX_NOTE_CHARS);
    }

    #[test]
    fn screenshot_limits_allow_desktop_windows_and_reject_oversize() {
        assert!(screenshot_allowed(1260, 820, 1));
        assert!(screenshot_allowed(1260, 820, 2));
        assert!(!screenshot_allowed(0, 820, 1));
        assert!(!screenshot_allowed(1260, -1, 1));
        assert!(!screenshot_allowed(1260, 820, 0));
        assert!(!screenshot_allowed(9000, 100, 1));
        assert!(!screenshot_allowed(4000, 3000, 2));
    }

    #[test]
    fn timestamp_and_sanitized_environment_helpers_are_bounded() {
        assert!(timestamp_now().contains('T'));
        assert_eq!(clean_build(""), "local");
        assert_eq!(clean_build("../bad value"), "badvalue");
        assert_eq!(
            clean_env_hint("ubuntu:GNOME").as_deref(),
            Some("ubuntu GNOME")
        );
        assert_eq!(clean_env_hint("/home/isaiah/secret"), None);
        assert_eq!(clean_env_hint("GNOME\nHOME=/home/isaiah"), None);
        let id = report_id();
        assert!(id.len() <= 64);
        assert!(id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_'));
    }
}
