mod common;
use common::{ids, parse, Root};
use serde_json::{json, Value};
use zay_core::NativeCore;

fn recent(core: &NativeCore) -> Value {
    parse(&core.recent_songs().unwrap())
}

fn snapshot(songs: Vec<Value>, history: Value, removed: Value, artists: Value) -> String {
    json!({"songs": songs, "albums": [], "labels": [],
           "removed": removed, "listeningHistory": history, "artists": artists})
    .to_string()
}

#[test]
fn imported_history_seeds_below_local_plays_once_in_order() {
    let root = Root::new("history-import");
    let core = root.core("http://127.0.0.1:9");
    root.played(&[("local", 100), ("also-imported", 90)]);
    let songs = vec![
        json!({"id":"hist1","title":"Hist one"}),
        json!({"id":"also-imported","title":"Snapshot title"}),
        json!({"id":"hist2","title":"Hist two"}),
        json!({"id":"gone","title":"Removed"}),
    ];
    let value = snapshot(
        songs,
        json!([
            {"id":"hist1","period":"Last week"},
            {"id":"also-imported","period":"Last week"},
            {"id":"gone","period":"November 2026"},
            {"id":"hist2","period":"November 2026"},
            {"id":"unknown","period":"Last week"},
            {"id":"hist1","period":"Last week"},
        ]),
        json!(["gone"]),
        json!([]),
    );
    core.cache_library(value.clone()).unwrap();
    let rows = recent(&core);
    assert_eq!(ids(&rows), ["local", "also-imported", "hist1", "hist2"]);
    // Existing local rows are never overwritten by the snapshot copy.
    assert_eq!(rows[1]["title"], "Recent also-imported");
    assert_eq!(rows[1]["playedAt"], 90);
    // A fresh sync of the same snapshot neither repeats nor reorders them.
    core.cache_library(value).unwrap();
    assert_eq!(recent(&core), rows);
}

#[test]
fn imported_history_respects_the_local_fifty_cap() {
    let root = Root::new("history-cap");
    let core = root.core("http://127.0.0.1:9");
    let songs: Vec<Value> = (0..60)
        .map(|i| json!({"id": format!("h{i}"), "title": format!("H{i}")}))
        .collect();
    let history: Vec<Value> = (0..60)
        .map(|i| json!({"id": format!("h{i}"), "period": "Last week"}))
        .collect();
    core.cache_library(snapshot(songs, json!(history), json!([]), json!([])))
        .unwrap();
    let rows = recent(&core);
    let got = ids(&rows);
    assert_eq!(got.len(), 50);
    assert_eq!(got[0], "h0");
    assert_eq!(got[49], "h49");
}

#[test]
fn only_remote_artists_are_cached_as_followed() {
    let root = Root::new("followed-artists");
    let core = root.core("http://127.0.0.1:9");
    let artists = json!([
        {"id":"ytartist:aaa","name":"Remote A"},
        {"id":"nav-1","name":"Local Artist"},
        {"id":"ytartist:bbb","name":"Remote B"},
        {"id":"ytartist:aaa","name":"Duplicate"},
    ]);
    core.cache_library(snapshot(vec![], json!([]), json!([]), artists))
        .unwrap();
    assert_eq!(
        parse(
            &core
                .setting("library.followedArtists".into(), None)
                .unwrap()
        ),
        json!([{"id":"ytartist:aaa","name":"Remote A"},
               {"id":"ytartist:bbb","name":"Remote B"}])
    );
    // A snapshot without an artists key leaves the cached follows untouched.
    core.cache_library(json!({"songs":[],"albums":[],"labels":[],"removed":[]}).to_string())
        .unwrap();
    assert_eq!(
        parse(
            &core
                .setting("library.followedArtists".into(), None)
                .unwrap()
        )[0]["id"],
        "ytartist:aaa"
    );
}

#[test]
fn unsaved_listens_remain_playable_without_saving_them() {
    let root = Root::new("history-preview");
    let core = root.core("http://127.0.0.1:9");
    core.cache_library(snapshot(
        vec![],
        json!([{"id":"yt:abcXYZ12345","title":"A","artist":"B","duration":90}]),
        json!([]),
        json!([]),
    ))
    .unwrap();
    let rows = recent(&core);
    assert_eq!(rows[0]["candidate"]["videoId"], "abcXYZ12345");
    assert_eq!(rows[0]["artist"], "B");
}
