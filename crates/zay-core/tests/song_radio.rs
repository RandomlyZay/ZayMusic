mod common;

use common::{fetch, ids, parse, Root, Server};
use serde_json::{json, Value};
use std::{
    sync::{
        atomic::{AtomicBool, AtomicUsize, Ordering},
        mpsc,
    },
    time::Duration,
};
use zay_core::NativeCore;

const REMOTE: &str = "yt:abcdefghijk";

fn seed() -> Value {
    json!({"id": REMOTE, "title": "The Song", "artist": "One"})
}

fn start(core: &NativeCore, seed: &Value) -> Value {
    let id = seed["id"].as_str().unwrap();
    let title = seed["title"].as_str().unwrap();
    let artist = seed["artist"].as_str().unwrap();
    parse(
        &core
            .play_request(
                core.begin_playback_request(),
                json!({
                    "op":"songRadio",
                    "context":{"kind":"songRadio","id":id,"name":title,"artist":artist},
                    "songs":[seed]
                })
                .to_string(),
            )
            .unwrap(),
    )
}

fn command(core: &NativeCore, op: &str) -> Value {
    parse(&core.queue_command(json!({"op":op}).to_string()).unwrap())
}

fn rows(core: &NativeCore) -> Value {
    parse(&core.browse("Queue".into(), "".into()).unwrap())["rows"].clone()
}

fn cache(core: &NativeCore) {
    core.cache_library(
        json!({
            "labels":[], "albums":[], "artists":[], "removed":[],
            "listenLater":{"streamOnlyIds":[]},
            "songs":[
                {"id":"a","title":"One","artistId":"river","artist":"The Rivers"},
                {"id":"b","title":"Two","artistId":"river","artist":"The Rivers"}
            ]
        })
        .to_string(),
    )
    .unwrap();
}

#[test]
fn starts_immediately_with_exact_seed_and_preserves_user_autoplay() {
    let server = Server::new(|_| None);
    let root = Root::new("song-start");
    let core = root.core(&server.url);
    command(&core, "shuffle");
    command(&core, "repeat");
    core.set_autoplay(true).unwrap();

    let started = start(&core, &seed());
    assert!(
        server.routes().is_empty(),
        "starting must not use the network"
    );
    assert_eq!(started["current"]["id"], REMOTE);
    assert_eq!(started["current"]["title"], "The Song");
    assert_eq!(started["current"]["artist"], "One");
    assert_eq!(started["context"]["kind"], "songRadio");
    assert_eq!(started["context"]["id"], REMOTE);
    assert_eq!(started["context"]["name"], "The Song");
    assert_eq!(started["state"], json!({"repeat":"off","shuffle":false}));
    assert_eq!(started["upcoming"], json!([]));
    assert_eq!(started["autoplay"], true);

    let snapshot = command(&core, "snapshot");
    assert_eq!(ids(&snapshot["state"]["queue"]), [REMOTE]);
    assert_eq!(snapshot["state"]["queue"][0]["title"], "The Song");
    assert_eq!(snapshot["state"]["queue"][0]["artist"], "One");
    assert!(ids(&rows(&core)).is_empty());
    assert_eq!(
        parse(&core.recent_contexts().unwrap()),
        json!([]),
        "song radio is a station, not a fake Home collection shortcut"
    );
}

#[test]
fn fills_in_provider_order_without_seed_duplicates_or_extra_tracks() {
    let server = Server::new(|_| {
        Some(fetch(json!({
            "sources":["ytm-song-radio"],
            "candidates":[
                {"videoId":"abcdefghijk","title":"The Song","channel":"One"},
                {"videoId":"00000000002","title":"Zulu","channel":"Two"},
                {"videoId":"00000000002","title":"Zulu","channel":"Two"},
                {"videoId":"00000000001","title":"Alpha","channel":"Three"},
                {"videoId":"00000000003","title":"Mike","channel":"Four"}
            ]
        })))
    });
    let root = Root::new("song-order");
    let core = root.core(&server.url);
    start(&core, &seed());
    assert!(core.ensure_radio().unwrap());

    let calls = server.take();
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0].route(), "GET /api/fetch/radio");
    assert_eq!(calls[0].param("songRadio"), Some("true"));
    assert_eq!(calls[0].param("videoId"), Some("abcdefghijk"));
    assert_eq!(calls[0].param("songId"), None);

    let expected = ["yt:00000000002", "yt:00000000001", "yt:00000000003"];
    let snapshot = command(&core, "snapshot");
    assert_eq!(snapshot["current"]["id"], REMOTE);
    assert_eq!(
        ids(&snapshot["state"]["queue"]),
        [REMOTE, expected[0], expected[1], expected[2]]
    );
    let queued = rows(&core);
    assert_eq!(ids(&queued), expected);
    assert!(queued
        .as_array()
        .unwrap()
        .iter()
        .all(|row| row["autoplay"] != true));
}

#[test]
fn distinct_titles_are_not_collapsed_by_fuzzy_autoplay_matching() {
    let server = Server::new(|_| {
        Some(fetch(json!({
            "sources":["ytm-song-radio"],
            "candidates":[
                {"videoId":"00000000001","title":"+","channel":"Group"},
                {"videoId":"00000000003","title":"+","channel":"Group"},
                {"videoId":"00000000002","title":"÷","channel":"Group"},
                {"videoId":"00000000004","title":"Unavailable","channel":"Group","isAvailable":false},
                {"videoId":"invalid","title":"Invalid","channel":"Group"}
            ]
        })))
    });
    let root = Root::new("station-titles");
    let core = root.core(&server.url);
    start(&core, &seed());
    assert!(core.ensure_radio().unwrap());
    assert_eq!(ids(&rows(&core)), ["yt:00000000001", "yt:00000000002"]);
    assert_eq!(
        command(&core, "snapshot")["context"]["afterVideoId"],
        "00000000002"
    );
}

#[test]
fn refills_with_the_original_seed_after_next_restore_and_for_saved_songs() {
    let counter = AtomicUsize::new(0);
    let server = Server::new(move |_| {
        let n = counter.fetch_add(1, Ordering::SeqCst);
        Some(fetch(json!({
            "sources":["ytm-song-radio"],
            "candidates":[
                {"videoId":format!("fresh00000{n}"),"title":format!("Fresh {n}"),"channel":"Similar"}
            ]
        })))
    });
    let root = Root::new("song-refill");
    let core = root.core(&server.url);
    start(&core, &seed());
    assert!(core.ensure_radio().unwrap());
    assert_eq!(command(&core, "next")["current"]["id"], "yt:fresh000000");
    assert!(core.ensure_radio().unwrap());
    drop(core);

    let restored = root.core(&server.url);
    let snapshot = command(&restored, "snapshot");
    assert_eq!(snapshot["context"]["kind"], "songRadio");
    assert_eq!(snapshot["current"]["id"], "yt:fresh000000");
    assert!(restored.ensure_radio().unwrap());

    let calls = server.take();
    assert_eq!(calls.len(), 3);
    assert_eq!(calls[0].param("afterVideoId"), None);
    assert_eq!(calls[1].param("afterVideoId"), Some("fresh000000"));
    assert_eq!(calls[2].param("afterVideoId"), Some("fresh000001"));
    for call in calls {
        assert_eq!(call.route(), "GET /api/fetch/radio");
        assert_eq!(call.param("songRadio"), Some("true"));
        assert_eq!(call.param("limit"), Some("50"));
        assert_eq!(call.param("videoId"), Some("abcdefghijk"));
        assert_eq!(call.param("songId"), None);
    }
    assert_eq!(
        ids(&command(&restored, "snapshot")["state"]["queue"]),
        [REMOTE, "yt:fresh000000", "yt:fresh000001", "yt:fresh000002"]
    );

    let saved_server = Server::new(|_| {
        Some(fetch(json!({
            "sources":["ytm-song-radio"],
            "candidates":[{"videoId":"fresh000010","title":"Next","channel":"Similar"}]
        })))
    });
    let saved_root = Root::new("saved-song-refill");
    let saved_core = saved_root.core(&saved_server.url);
    let saved = json!({"id":"local-song","title":"Saved","artist":"One"});
    start(&saved_core, &saved);
    assert!(saved_core.ensure_radio().unwrap());
    let calls = saved_server.take();
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0].route(), "GET /api/fetch/radio");
    assert_eq!(calls[0].param("songRadio"), Some("true"));
    assert_eq!(calls[0].param("songId"), Some("local-song"));
    assert_eq!(calls[0].param("videoId"), None);
    assert_eq!(
        ids(&command(&saved_core, "snapshot")["state"]["queue"]),
        ["local-song", "yt:fresh000010"]
    );
}

#[test]
fn skips_one_repeated_page_instead_of_restarting_or_adding_local_picks() {
    let server = Server::new(|call| {
        let page = match call.param("afterVideoId") {
            None => vec![1, 2],
            Some("00000000002") => vec![1],
            Some("00000000001") => vec![2, 4, 3],
            _ => vec![],
        };
        let candidates = page
            .into_iter()
            .map(|i| {
                json!({
                    "videoId":format!("{i:011}"), "title":format!("Song {i}"), "channel":"Act"
                })
            })
            .collect::<Vec<_>>();
        Some(fetch(
            json!({"sources":["ytm-song-radio"],"candidates":candidates}),
        ))
    });
    let root = Root::new("station-repeats");
    let core = root.core(&server.url);
    start(&core, &seed());
    assert!(core.ensure_radio().unwrap());
    assert!(core.ensure_radio().unwrap());
    assert_eq!(
        ids(&rows(&core)),
        [
            "yt:00000000001",
            "yt:00000000002",
            "yt:00000000004",
            "yt:00000000003"
        ]
    );
    assert_eq!(server.take().len(), 3);
    let restarted = start(&core, &seed());
    assert!(restarted["context"]["afterVideoId"].is_null());
    assert!(core.ensure_radio().unwrap());
    assert_eq!(server.take()[0].param("afterVideoId"), None);
}

#[test]
fn starting_from_now_playing_retains_position_and_rejects_the_old_player_clock() {
    let root = Root::new("song-station-position");
    let core = root.core("http://127.0.0.1:9");
    let mut current = seed();
    current["viaRadio"] = json!(true);
    let old = parse(
        &core
            .play_rows(json!([current, {"id":"old"}]).to_string(), 0, "{}".into())
            .unwrap(),
    );
    let epoch = old["playbackEpoch"].as_u64().unwrap();
    core.save_playback_position(epoch, REMOTE.into(), 42.25)
        .unwrap();
    let station = start(&core, &current);
    assert_eq!(station["resumePosition"], 42.25);
    assert_ne!(station["playbackEpoch"], epoch);
    assert_eq!(station["current"]["viaRadio"], false);
    core.save_playback_position(epoch, REMOTE.into(), 99.)
        .unwrap();
    drop(core);
    let core = root.core("http://127.0.0.1:9");
    let restored = command(&core, "snapshot");
    assert_eq!(restored["resumePosition"], 42.25);
    assert_eq!(ids(&restored["state"]["queue"]), [REMOTE]);
    assert_eq!(
        start(&core, &json!({"id":"another","title":"New","artist":"Two"}))["resumePosition"],
        0.
    );
}

#[test]
fn autoplay_setting_never_disables_or_strips_song_station() {
    let counter = AtomicUsize::new(0);
    let server = Server::new(move |_| {
        let n = counter.fetch_add(1, Ordering::SeqCst);
        Some(fetch(json!({
            "sources":["ytm-song-radio"],
            "candidates":[
                {"videoId":format!("fresh00000{n}"),"title":format!("Fresh {n}"),"channel":"Similar"}
            ]
        })))
    });
    let root = Root::new("song-autoplay");
    let core = root.core(&server.url);
    core.set_autoplay(true).unwrap();
    start(&core, &seed());
    assert!(core.ensure_radio().unwrap());

    core.set_autoplay(false).unwrap();
    let snapshot = command(&core, "snapshot");
    assert_eq!(snapshot["context"]["kind"], "songRadio");
    assert_eq!(ids(&snapshot["state"]["queue"]), [REMOTE, "yt:fresh000000"]);
    assert_eq!(ids(&rows(&core)), ["yt:fresh000000"]);
    assert_eq!(command(&core, "next")["current"]["id"], "yt:fresh000000");
    assert!(core.ensure_radio().unwrap());

    let calls = server.take();
    assert_eq!(calls.len(), 2);
    assert_eq!(calls[1].param("songRadio"), Some("true"));
    assert_eq!(calls[1].param("videoId"), Some("abcdefghijk"));
    assert_eq!(
        ids(&command(&core, "snapshot")["state"]["queue"]),
        [REMOTE, "yt:fresh000000", "yt:fresh000001"]
    );
}

#[test]
fn non_ytm_sources_and_empty_results_cannot_populate_song_station() {
    for (tag, response) in [
        (
            "wrong-source",
            json!({
                "sources":["ytm-radio"],
                "candidates":[{"videoId":"00000000001","title":"Wrong","channel":"Other"}]
            }),
        ),
        (
            "mixed-sources",
            json!({
                "sources":["ytm-song-radio","lastfm"],
                "candidates":[{"videoId":"00000000001","title":"Mixed","channel":"Other"}]
            }),
        ),
        (
            "empty",
            json!({"sources":["ytm-song-radio"],"candidates":[]}),
        ),
        (
            "missing-source",
            json!({
                "candidates":[{"videoId":"00000000002","title":"Unsourced","channel":"Other"}]
            }),
        ),
    ] {
        let server = Server::new(move |_| Some(fetch(response.clone())));
        let root = Root::new(tag);
        let core = root.core(&server.url);
        start(&core, &seed());
        assert!(!core.ensure_radio().unwrap(), "{tag}");
        let snapshot = command(&core, "snapshot");
        assert_eq!(snapshot["current"]["id"], REMOTE, "{tag}");
        assert_eq!(ids(&snapshot["state"]["queue"]), [REMOTE], "{tag}");
        assert!(ids(&rows(&core)).is_empty(), "{tag}");
    }
}

#[test]
fn invalid_song_station_requests_preserve_current_queue() {
    let server = Server::new(|_| None);
    let root = Root::new("song-invalid");
    let core = root.core(&server.url);
    core.play_search(json!({"id":"current","title":"Current","artist":"One"}).to_string())
        .unwrap();
    let before = command(&core, "snapshot");
    let seed = seed();
    let requests = [
        json!({"op":"songRadio","context":{"kind":"songRadio","id":"other"},"songs":[seed]}),
        json!({"op":"songRadio","context":{"kind":"songRadio","id":"yt:bad"},"songs":[{"id":"yt:bad"}]}),
        json!({"op":"songRadio","context":{"kind":"songRadio","id":"album"},"songs":[{"id":"album","browseKind":"albums"}]}),
        json!({
            "op":"songRadio",
            "context":{"kind":"songRadio","id":REMOTE,"name":"The Song","artist":"One"},
            "songs":[]
        }),
        json!({
            "op":"songRadio",
            "context":{"kind":"songRadio","id":REMOTE,"name":"The Song","artist":"One"},
            "songs":[seed.clone(), {"id":"yt:bbbbbbbbbbb","title":"Two","artist":"One"}]
        }),
        json!({
            "op":"songRadio",
            "context":{"kind":"artists","id":REMOTE,"name":"The Song","artist":"One"},
            "songs":[seed.clone()]
        }),
        json!({
            "op":"songRadio",
            "context":{"kind":"songRadio","id":REMOTE,"name":"The Song","artist":"One"},
            "songs":[{"id":"","title":"No ID","artist":"One"}]
        }),
    ];
    for request in requests {
        assert!(core
            .play_request(core.begin_playback_request(), request.to_string())
            .is_err());
    }
    assert_eq!(command(&core, "snapshot"), before);
    assert_eq!(parse(&core.recent_contexts().unwrap()), json!([]));
    assert!(server.routes().is_empty());
}

#[test]
fn a_late_station_response_cannot_overwrite_a_newer_tap() {
    let (started_tx, started) = mpsc::sync_channel(1);
    let (finish, finish_rx) = mpsc::sync_channel(1);
    let server = Server::new(move |_| {
        started_tx.send(()).unwrap();
        finish_rx.recv_timeout(Duration::from_secs(5)).unwrap();
        Some(fetch(json!({
            "sources":["ytm-song-radio"],
            "candidates":[{"videoId":"00000000001","title":"Late","channel":"Related"}]
        })))
    });
    let root = Root::new("song-race");
    let core = root.core(&server.url);
    start(&core, &seed());
    let other = core.clone();
    let pending = std::thread::spawn(move || other.ensure_radio().unwrap());
    started.recv_timeout(Duration::from_secs(5)).unwrap();

    let tap = json!({
        "op":"tap",
        "context":{"kind":"albums","id":"record","name":"Record"},
        "songs":[{"id":"yt:newer000001","title":"Newer","artist":"One"}]
    });
    let newer = parse(
        &core
            .play_request(core.begin_playback_request(), tap.to_string())
            .unwrap(),
    );
    assert_eq!(newer["current"]["id"], "yt:newer000001");
    finish.send(()).unwrap();
    assert!(!pending.join().unwrap());

    let snapshot = command(&core, "snapshot");
    assert_eq!(snapshot["current"]["id"], "yt:newer000001");
    assert_eq!(snapshot["context"]["kind"], "albums");
    assert_ne!(snapshot["context"]["kind"], "songRadio");
    assert_eq!(ids(&snapshot["state"]["queue"]), ["yt:newer000001"]);
    assert_eq!(snapshot["radioError"], "");
    assert_eq!(snapshot["radioLoading"], false);
}

#[test]
fn replacement_exits_station_while_artist_radio_library_and_autoplay_still_work() {
    let fail_song_radio = AtomicBool::new(true);
    let server = Server::new(move |r| {
        if r.param("songRadio") == Some("true") {
            if fail_song_radio.swap(false, Ordering::SeqCst) {
                return None;
            }
            return Some(fetch(json!({
                "sources":["ytm-song-radio"],
                "candidates":[{"videoId":"00000000005","title":"Station","channel":"One"}]
            })));
        }
        if let Some(artist) = r.param("artistBrowseId") {
            return Some(fetch(json!({
                "sources":["ytm-artist-radio"],
                "candidates":[{
                    "videoId":"00000000009",
                    "title":format!("Artist {artist}"),
                    "channel":"The Rivers"
                }]
            })));
        }
        Some(fetch(json!({
            "sources":["ytm-radio"],
            "candidates":[{"videoId":"00000000008","title":"Ordinary autoplay","channel":"Related"}]
        })))
    });
    let root = Root::new("song-replacement");
    let core = root.core(&server.url);
    cache(&core);

    start(&core, &seed());
    assert!(!core.ensure_radio().unwrap());
    let failed = command(&core, "snapshot");
    assert_eq!(failed["current"]["id"], REMOTE);
    assert!(!failed["radioError"].as_str().unwrap_or("").is_empty());
    assert_eq!(ids(&failed["state"]["queue"]), [REMOTE]);

    core.set_autoplay(true).unwrap();
    core.play_search(json!({"id":"yt:normal000001","title":"Normal","artist":"One"}).to_string())
        .unwrap();
    let replaced = command(&core, "snapshot");
    assert_eq!(replaced["current"]["id"], "yt:normal000001");
    assert_ne!(replaced["context"]["kind"], "songRadio");
    assert_eq!(replaced["radioError"], "");
    assert_eq!(replaced["radioLoading"], false);
    assert!(core.ensure_radio().unwrap());
    let calls = server.take();
    assert_eq!(calls.len(), 2);
    assert_eq!(calls[1].param("songRadio"), None);
    assert_eq!(calls[1].param("videoId"), Some("normal000001"));
    assert_eq!(
        ids(&command(&core, "snapshot")["state"]["queue"]),
        ["yt:normal000001", "yt:00000000008"]
    );

    let remote_artist = "ytartist:UC0123456789012345678901";
    let artist = parse(
        &core
            .play_request(
                core.begin_playback_request(),
                json!({
                    "op":"artistRadio",
                    "context":{"kind":"artists","id":remote_artist,"name":"The Rivers"},
                    "songs":[{"id":"yt:artistseed1","title":"Artist Song","artist":"The Rivers"}]
                })
                .to_string(),
            )
            .unwrap(),
    );
    assert_eq!(artist["context"]["artistMode"], "radio");
    assert_ne!(artist["context"]["kind"], "songRadio");
    assert!(core.ensure_radio().unwrap());
    let calls = server.take();
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0].param("artistBrowseId"), Some(&remote_artist[9..]));
    assert_eq!(calls[0].param("songRadio"), None);
    assert_eq!(calls[0].param("videoId"), Some("artistseed1"));
    let artist_state = command(&core, "snapshot");
    assert_eq!(artist_state["context"]["artistMode"], "radio");
    assert_eq!(
        ids(&artist_state["state"]["queue"]),
        ["yt:artistseed1", "yt:00000000009"]
    );

    let library = parse(
        &core
            .play_request(
                core.begin_playback_request(),
                json!({
                    "op":"artistLibraryShuffle",
                    "context":{"kind":"artists","id":"river","name":"The Rivers"},
                    "songs":[]
                })
                .to_string(),
            )
            .unwrap(),
    );
    assert_eq!(library["context"]["artistMode"], "libraryShuffle");
    assert_ne!(library["context"]["kind"], "songRadio");
    assert_eq!(library["state"], json!({"repeat":"off","shuffle":true}));
    assert!(!core.ensure_radio().unwrap());
    assert!(server.routes().is_empty(), "library shuffle stays local");
    let library_state = command(&core, "snapshot");
    let library_ids = ids(&library_state["state"]["queue"]);
    assert_eq!(library_ids.len(), 2);
    assert!(library_ids.iter().all(|id| id == "a" || id == "b"));
}
