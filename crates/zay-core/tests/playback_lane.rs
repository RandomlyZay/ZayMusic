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
fn compact_playback_lane_matches_full_state_and_shrinks_large_queue_payloads() {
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
        let is_restart = operation["op"] == "previous"
            && operation["position"].as_f64().unwrap_or(0.) > 3.;
        let response = command(&core, operation);
        let full = queue(&core, json!({}));
        assert_playback_fields_match(&response, &full);
        assert_eq!(response["restart"], is_restart);
        assert!(full["state"]["queue"].is_array());
    }
}
