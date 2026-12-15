mod common;

use common::{parse, Root};
use serde_json::{json, Value};
use zay_core::NativeCore;

fn synthetic_songs(count: usize) -> Value {
    Value::Array(
        (0..count)
            .map(|i| {
                json!({
                    "id": format!("song-{i:04}"),
                    "title": format!("Synthetic track {i} with a realistic title"),
                    "artist": format!("Artist {}", i % 50),
                    "album": format!("Album {}", i / 12),
                    "albumId": format!("album-{}", i / 12),
                    "artistId": format!("artist-{}", i % 50),
                    "coverArt": format!("al-{}", i / 12),
                    "duration": 180 + (i % 60),
                    "suffix": "opus",
                    "track": (i % 12) + 1,
                    "discNumber": 1,
                    "year": 2020 + (i % 5),
                    "genre": "Synth",
                    "starred": "2026-01-01T00:00:00Z",
                    "replayGain": {"trackGain": -3.5, "fallbackGain": -4.0, "baseGain": 0.0}
                })
            })
            .collect(),
    )
}

fn queue(core: &NativeCore, command: Value) -> Value {
    parse(&core.queue_command(command.to_string()).unwrap())
}

fn command(core: &NativeCore, mut command: Value) -> Value {
    command["view"] = json!("playback");
    queue(core, command)
}

fn assert_playback_fields_match(compact: &Value, full: &Value) {
    for (key, value) in compact.as_object().unwrap() {
        if key == "state" {
            continue;
        }
        // `restart` describes the previous command itself; a later snapshot reports false.
        if key == "restart" {
            continue;
        }
        assert_eq!(full.get(key), Some(value), "compact field {key} differs");
    }
    assert_eq!(
        compact["state"].as_object().unwrap().len(),
        2,
        "compact state must only contain playback modes"
    );
    assert_eq!(compact["state"]["shuffle"], full["state"]["shuffle"]);
    assert_eq!(compact["state"]["repeat"], full["state"]["repeat"]);
}

#[test]
fn compact_playback_matches_full_state_and_shrinks_large_queue_payloads() {
    let root = Root::new("playback-lane-size");
    let core = root.core("http://127.0.0.1:9");
    queue(
        &core,
        json!({
            "op": "set",
            "songs": synthetic_songs(600),
            "context": {"kind": "albums", "id": "album-0", "name": "Synthetic album"}
        }),
    );
    for _ in 0..120 {
        let next = command(&core, json!({"op": "next"}));
        assert_eq!(next["continue"], true);
    }

    // The Queue screen reads the full queue rows through browse, independent of the playback view.
    let queue_rows = parse(&core.browse("Queue".into(), "".into()).unwrap());
    assert_eq!(queue_rows["rows"].as_array().unwrap().len(), 479);

    let modes = command(&core, json!({"op": "shuffle"}));
    assert_eq!(modes["state"]["shuffle"], true);
    let modes = command(&core, json!({"op": "repeat"}));
    assert_eq!(modes["state"]["repeat"], "all");

    let full_text = core.queue_command("{}".into()).unwrap();
    let compact_text = core
        .queue_command(json!({"view": "playback"}).to_string())
        .unwrap();
    let full = parse(&full_text);
    let compact_state = parse(&compact_text);
    assert_playback_fields_match(&compact_state, &full);
    assert_eq!(full["state"]["queue"].as_array().unwrap().len(), 600);
    assert_eq!(full["state"]["history"].as_array().unwrap().len(), 120);
    assert_eq!(full["state"]["shuffle"], true);
    assert_eq!(full["state"]["repeat"], "all");
    assert!(compact_state["state"].get("queue").is_none());
    assert!(compact_state["state"].get("history").is_none());
    assert_eq!(compact_state["current"]["id"], full["current"]["id"]);
    assert_eq!(
        compact_state["upcoming"].as_array().unwrap().len(),
        full["upcoming"].as_array().unwrap().len()
    );
    assert!(
        compact_text.len() * 4 < full_text.len(),
        "compact playback payload {} bytes should be far smaller than full {} bytes",
        compact_text.len(),
        full_text.len()
    );
    println!(
        "large synthetic queue: full={} bytes, compact playback={} bytes ({:.1}%), queue=600 history=120",
        full_text.len(),
        compact_text.len(),
        compact_text.len() as f64 * 100.0 / full_text.len() as f64
    );
}

#[test]
fn compact_playback_results_match_full_snapshots_across_control_operations() {
    let root = Root::new("playback-lane-controls");
    let core = root.core("http://127.0.0.1:9");
    queue(
        &core,
        json!({
            "op": "set",
            "songs": synthetic_songs(30),
            "context": {"kind": "albums", "id": "album-0", "name": "Synthetic album"}
        }),
    );
    for _ in 0..5 {
        let next = command(&core, json!({"op": "next"}));
        assert_eq!(next["continue"], true);
    }

    let operations = [
        json!({"op": "shuffle"}),
        json!({"op": "repeat"}),
        json!({"op": "next"}),
        json!({"op": "previous", "position": 0.5}),
        json!({"op": "previous", "position": 4.0}),
        json!({"op": "jump", "index": 10}),
        json!({"op": "shuffle"}),
        json!({"op": "repeat"}),
        json!({"op": "repeat"}),
        json!({"op": "playNext", "songs": [{"id": "extra-p", "title": "Extra P"}]}),
        json!({"op": "playLast", "songs": [{"id": "extra-l", "title": "Extra L"}]}),
        json!({"op": "shuffle"}),
    ];
    for operation in operations {
        let is_restart =
            operation["op"] == "previous" && operation["position"].as_f64().unwrap_or(0.) > 3.;
        let response = command(&core, operation);
        let full = queue(&core, json!({}));
        assert_playback_fields_match(&response, &full);
        assert_eq!(response["restart"], is_restart);
        assert!(full["state"]["queue"].is_array());
    }
}

#[test]
fn a_slow_shortcut_cannot_replace_a_later_tap_or_create_a_recent_context() {
    use common::{rest, Server};
    use std::{sync::mpsc, time::Duration};
    let (started, opening) = mpsc::channel();
    let (release, released) = mpsc::channel();
    let server = Server::new(move |r| {
        if r.route() != "GET /rest/getAlbum" {
            return None;
        }
        started.send(()).unwrap();
        released.recv_timeout(Duration::from_secs(5)).unwrap();
        Some(rest(
            json!({"album":{"id":"old", "name":"Old", "song":[{"id":"late","title":"Late"}]}}),
        ))
    });
    let root = Root::new("playback-shortcut");
    let core = root.core(&server.url);
    let slow = core.clone();
    let old = core.begin_playback_request();
    let shortcut = std::thread::spawn(move || {
        slow.play_request(
            old,
            json!({"op":"shortcut","context":{"kind":"albums","id":"old","name":"Old"}})
                .to_string(),
        )
    });
    opening.recv_timeout(Duration::from_secs(5)).unwrap();
    let new = core.begin_playback_request();
    let tap = json!({"op":"tap","index":1,"songs":synthetic_songs(3)});
    let result = parse(&core.play_request(new, tap.to_string()).unwrap());
    assert_eq!(result["current"]["id"], "song-0001");
    release.send(()).unwrap();
    assert!(shortcut.join().unwrap().is_err());
    assert_eq!(queue(&core, json!({}))["current"]["id"], "song-0001");
    assert_eq!(parse(&core.recent_contexts().unwrap()), json!([]));
    drop(core);
    let reopened = root.core(&server.url);
    assert_eq!(queue(&reopened, json!({}))["current"]["id"], "song-0001");
}

#[test]
fn pause_cancels_prepared_taps_and_shuffles_before_any_mutation() {
    let root = Root::new("pause-preparation");
    let core = root.core("https://example.invalid");
    let initial = queue(&core, json!({"op":"set","songs":synthetic_songs(3)}));
    let old = core.begin_playback_request();
    core.begin_playback_request();
    for op in ["tap", "collection", "shuffle"] {
        assert!(core
            .play_request(
                old,
                json!({"op":op,"index":2,"songs":synthetic_songs(4)}).to_string()
            )
            .is_err());
    }
    let after = queue(&core, json!({}));
    assert_eq!(after["generation"], initial["generation"]);
    assert_eq!(after["state"], initial["state"]);
}

#[test]
fn background_starts_preserve_search_priority_album_order_and_playlist_shuffle() {
    let root = Root::new("playback-request");
    let core = root.core("https://example.invalid");
    let select = |command: Value| {
        parse(
            &core
                .play_request(core.begin_playback_request(), command.to_string())
                .unwrap(),
        )
    };
    let shuffled = select(
        json!({"op":"collection","songs":synthetic_songs(6),"context":{"kind":"playlists","id":"list","name":"List"}}),
    );
    assert_eq!(shuffled["state"]["shuffle"], true);
    assert!(shuffled["state"]["queue"].is_null());
    assert_eq!(shuffled["context"]["id"], "list");
    let album = select(
        json!({"op":"collection","songs":synthetic_songs(3),"context":{"kind":"newAlbums","id":"record","name":"Record"}}),
    );
    assert_eq!(album["current"]["id"], "song-0000");
    assert_eq!(album["state"]["shuffle"], false);
    let artist = select(
        json!({"op":"shuffle","songs":synthetic_songs(3),"context":{"kind":"artists","id":"artist","name":"Artist"}}),
    );
    assert_eq!(artist["state"]["shuffle"], true);
    queue(
        &core,
        json!({"op":"playNext","songs":[{"id":"priority","title":"Next"}]}),
    );
    let result =
        select(json!({"op":"tap","fromSearch":true,"songs":[{"id":"song","title":"Now"}]}));
    assert_eq!(result["state"]["shuffle"], false);
    assert_eq!(result["current"]["id"], "song");
    assert_eq!(
        queue(&core, json!({"op":"next"}))["current"]["id"],
        "priority"
    );
}

#[test]
fn consecutive_skips_save_only_the_cursor_and_restore_the_full_state() {
    for shuffled in [false, true] {
        let root = Root::new("queue-linear-restore");
        let core = root.core("http://127.0.0.1:9");
        let mut snapshot = command(
            &core,
            json!({
                "op":"set","index":3,"songs":synthetic_songs(100),
                "context":{"kind":"albums","id":"record"}
            }),
        );
        if shuffled {
            snapshot = command(&core, json!({"op":"shuffle"}));
        }
        let base = core.setting("queue".into(), None).unwrap();
        for _ in 0..48 {
            let predicted = snapshot["upcoming"][0].clone();
            snapshot = command(&core, json!({"op":"next"}));
            assert_eq!(snapshot["current"], predicted);
        }
        assert_eq!(core.setting("queue".into(), None).unwrap(), base);
        let cursor = core.setting("queueCursor".into(), None).unwrap();
        assert_ne!(cursor, "null");
        assert!(cursor.len() < 64);
        let current = snapshot["current"]["id"].as_str().unwrap().to_owned();
        core.save_playback_position(snapshot["playbackEpoch"].as_u64().unwrap(), current, 13.5)
            .unwrap();
        let expected = queue(&core, json!({}));
        drop(core);

        let core = root.core("http://127.0.0.1:9");
        let actual = queue(&core, json!({}));
        assert_eq!(actual["state"], expected["state"]);
        assert_eq!(actual["upcoming"], expected["upcoming"]);
        assert_eq!(actual["resumePosition"], 13.5);
        let previous = queue(&core, json!({"op":"previous"}));
        assert_eq!(previous["current"], expected["state"]["history"][47]);
        assert_eq!(core.setting("queueCursor".into(), None).unwrap(), "null");
        drop(core);
        let core = root.core("http://127.0.0.1:9");
        assert_eq!(queue(&core, json!({}))["state"], previous["state"]);
    }
}

#[test]
fn planned_priority_and_shuffle_wraps_match_all_three_predictions_across_relaunch() {
    for length in [1, 2, 3, 6] {
        let root = Root::new("queue-wrap-restore");
        let core = root.core("http://127.0.0.1:9");
        command(&core, json!({"op":"set","songs":synthetic_songs(length)}));
        command(&core, json!({"op":"shuffle"}));
        command(&core, json!({"op":"repeat"}));
        let mut state = queue(
            &core,
            json!({"op":"playNext","songs":[
                {"id":"p1","title":"One"},{"id":"p2","title":"Two"},{"id":"p3","title":"Three"},{"id":"p4","title":"Four"}
            ]}),
        );
        for _ in 0..5 {
            let expected = state["upcoming"].as_array().unwrap().clone();
            assert_eq!(expected.len(), 3);
            for row in expected {
                state = queue(&core, json!({"op":"next"}));
                assert_eq!(state["current"], row);
                let reloaded = root.core("http://127.0.0.1:9");
                assert_eq!(queue(&reloaded, json!({}))["state"], state["state"]);
            }
        }
        let held = queue(&core, json!({"op":"repeat"}));
        assert_eq!(held["state"]["repeat"], "one");
        for song in held["upcoming"].as_array().unwrap() {
            assert_eq!(song, &held["current"]);
        }
        assert_eq!(queue(&core, json!({"op":"next"}))["state"], held["state"]);
    }
}

#[test]
fn invalid_or_stale_cursor_preserves_the_last_complete_queue() {
    let root = Root::new("queue-bad-cursor");
    let core = root.core("http://127.0.0.1:9");
    let initial = queue(&core, json!({"op":"set","songs":synthetic_songs(6)}));
    for value in [
        "[4200000000,\"missing\"]",
        "[4,\"another-song\"]",
        "invalid",
        "null",
    ] {
        core.setting("queueCursor".into(), Some(value.into()))
            .unwrap();
        let reopened = root.core("http://127.0.0.1:9");
        assert_eq!(queue(&reopened, json!({}))["state"], initial["state"]);
    }
}
