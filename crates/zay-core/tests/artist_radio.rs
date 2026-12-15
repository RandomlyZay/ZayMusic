mod common;

use common::{fetch, ids, parse, Root, Server};
use serde_json::{json, Value};
use std::{collections::HashSet, sync::mpsc, time::Duration};
use zay_core::NativeCore;

const REMOTE: &str = "ytartist:UC0123456789012345678901";

fn start(core: &NativeCore, op: &str, id: &str, songs: Value) -> Value {
    parse(&core.play_request(core.begin_playback_request(), json!({
        "op": op, "context":{"kind":"artists","id":id,"name":"The Rivers"}, "songs":songs
    }).to_string()).unwrap())
}

fn command(core: &NativeCore, op: &str) -> Value {
    parse(&core.queue_command(json!({"op":op}).to_string()).unwrap())
}

fn seed() -> Value {
    json!([{"id":"yt:abcdefghijk","artist":"The Rivers","title":"Downstream"}])
}

fn cache(core: &NativeCore) {
    core.cache_library(
        json!({
            "labels":[], "albums":[], "artists":[], "removed":["gone"],
            "listenLater":{"streamOnlyIds":["stream"]},
            "songs":[
                {"id":"a","title":"One","artistId":"river","artist":"The Rivers"},
                {"id":"b","title":"Two","artist":"One Guest","artistId":"other",
                 "artists":[{"id":"river","name":"The Rivers"}]},
                {"id":"unrelated","artistId":"other","artist":"Riverside"},
                {"id":"gone","artistId":"river","artist":"The Rivers"},
                {"id":"stream","artistId":"river","artist":"The Rivers"}
            ]
        })
        .to_string(),
    )
    .unwrap();
}

#[test]
fn station_starts_immediately_and_extends_without_autoplay_or_duplicates() {
    let server = Server::new(|_| {
        Some(fetch(json!({"candidates":[
            {"videoId":"abcdefghijk","title":"Downstream","channel":"The Rivers"},
            {"videoId":"00000000001","title":"Mix","channel":"Related"},
            {"videoId":"00000000002","title":"Mix","channel":"Related - Topic"},
            {"videoId":"00000000003","title":"Encore","channel":"The Rivers"},
            {"videoId":"00000000004","title":"Different","channel":"Related"}
        ]})))
    });
    let root = Root::new("station");
    let core = root.core(&server.url);
    command(&core, "repeat");
    command(&core, "repeat");
    command(&core, "shuffle");
    let started = start(&core, "artistRadio", REMOTE, seed());
    assert!(server.routes().is_empty());
    assert_eq!(started["current"]["id"], "yt:abcdefghijk");
    assert_eq!(started["context"]["artistMode"], "radio");
    assert_eq!(started["state"], json!({"repeat":"off","shuffle":false}));
    assert_eq!(started["autoplay"], false);
    assert!(core.ensure_radio().unwrap());
    assert!(!core.ensure_radio().unwrap());
    let requests = server.take();
    assert_eq!(requests.len(), 1);
    assert_eq!(requests[0].route(), "GET /api/fetch/radio");
    assert_eq!(requests[0].param("artistBrowseId"), Some(&REMOTE[9..]));
    assert_eq!(requests[0].param("videoId"), Some("abcdefghijk"));
    let queue = parse(&core.browse("Queue".into(), "".into()).unwrap());
    assert_eq!(
        ids(&queue["rows"]),
        ["yt:00000000001", "yt:00000000003", "yt:00000000004"]
    );
    assert!(queue["rows"]
        .as_array()
        .unwrap()
        .iter()
        .all(|r| r["autoplay"] != true));
    let recent = parse(&core.recent_contexts().unwrap());
    assert_eq!(recent[0]["id"], REMOTE);
    assert!(recent[0].get("artistMode").is_none());
    drop(core);
    let restored = root.core(&server.url);
    let snapshot = command(&restored, "next");
    assert_eq!(snapshot["context"]["artistMode"], "radio");
    assert_eq!(snapshot["current"]["id"], "yt:00000000001");
    assert_eq!(snapshot["state"]["queue"].as_array().unwrap().len(), 4);
    // Starting a normal collection from Now Playing loses station semantics.
    let fresh = parse(
        &restored
            .play_request(
                restored.begin_playback_request(),
                json!({"op":"collection","context":snapshot["context"],"songs":seed()}).to_string(),
            )
            .unwrap(),
    );
    assert!(fresh["context"].get("artistMode").is_none());
    assert!(!restored.ensure_radio().unwrap());
    assert!(server.routes().is_empty());
}

#[test]
fn library_shuffle_ignores_online_shelf_and_stays_saved_only_through_restore() {
    for id in ["river", REMOTE] {
        let server = Server::new(|_| None);
        let root = Root::new("saved-station");
        let core = root.core(&server.url);
        cache(&core);
        core.set_autoplay(true).unwrap();
        command(&core, "repeat");
        let snap = start(&core, "artistLibraryShuffle", id, seed());
        assert_eq!(snap["context"]["artistMode"], "libraryShuffle");
        assert_eq!(snap["state"], json!({"repeat":"off","shuffle":true}));
        assert_eq!(snap["autoplay"], true);
        let mut heard = HashSet::from([snap["current"]["id"].as_str().unwrap().to_string()]);
        assert!(!core.ensure_radio().unwrap());
        drop(core);
        let core = NativeCore::new(server.url.clone(), root.0.to_string_lossy().into()).unwrap();
        let second = command(&core, "next");
        assert_eq!(second["continue"], true);
        assert_eq!(second["autoplay"], true);
        assert_eq!(second["context"]["artistMode"], "libraryShuffle");
        heard.insert(second["current"]["id"].as_str().unwrap().to_string());
        assert_eq!(heard, HashSet::from(["a".to_string(), "b".to_string()]));
        assert!(!core.ensure_radio().unwrap());
        assert_eq!(command(&core, "next")["continue"], false);
        assert!(server.routes().is_empty());
        // An ordinary queue once again uses the user's preference.
        core.play_search(seed()[0].to_string()).unwrap();
        assert!(!core.ensure_radio().unwrap());
        assert_eq!(server.routes(), ["GET /api/fetch/radio"]);
    }
}

#[test]
fn empty_library_or_bad_request_preserves_the_current_queue() {
    let root = Root::new("no-saved-station");
    let core = root.core("http://127.0.0.1:9");
    core.play_search(seed()[0].to_string()).unwrap();
    let before = command(&core, "snapshot");
    assert_eq!(
        start(&core, "artistLibraryShuffle", REMOTE, seed()),
        json!({"emptyLibrary":true})
    );
    for request in [
        json!({"op":"artistRadio","context":{"kind":"artists","id":"artist","name":"Artist"},"songs":[]}),
        json!({"op":"artistRadio","context":{"kind":"albums","id":"album","name":"Album"},"songs":seed()}),
        json!({"op":"artistLibraryShuffle","context":{"kind":"artists","name":"No ID"}}),
    ] {
        assert!(core
            .play_request(core.begin_playback_request(), request.to_string())
            .is_err());
    }
    assert_eq!(before, command(&core, "snapshot"));
    assert_eq!(parse(&core.recent_contexts().unwrap()), json!([]));
}

#[test]
fn a_late_station_start_without_a_seed_cannot_replace_a_newer_tap() {
    let (started_tx, started) = mpsc::sync_channel(1);
    let (finish, finish_rx) = mpsc::sync_channel(1);
    let server = Server::new(move |_| {
        started_tx.send(()).unwrap();
        finish_rx.recv_timeout(Duration::from_secs(5)).unwrap();
        Some(fetch(json!({
            "sources":["ytm-artist-radio"],
            "candidates":[{"videoId":"00000000001","title":"Late","channel":"Related"}]
        })))
    });
    let root = Root::new("late-early-station");
    let core = root.core(&server.url);
    core.play_search(seed()[0].to_string()).unwrap();
    let before = command(&core, "snapshot");
    let other = core.clone();
    let pending =
        std::thread::spawn(move || {
            other.play_request(other.begin_playback_request(), json!({
            "op":"artistRadio", "context":{"kind":"artists","id":REMOTE,"name":"The Rivers"},
            "songs":[]
        }).to_string())
        });
    started.recv_timeout(Duration::from_secs(5)).unwrap();
    assert_eq!(command(&core, "snapshot"), before);
    cache(&core);
    start(&core, "artistLibraryShuffle", "river", json!([]));
    let selected = command(&core, "snapshot");
    finish.send(()).unwrap();
    assert!(pending.join().unwrap().is_err());
    assert_eq!(command(&core, "snapshot"), selected);
    let recent = parse(&core.recent_contexts().unwrap());
    assert_eq!(ids(&recent), ["river"]);
}

#[test]
fn stale_station_response_never_extends_a_new_library_shuffle() {
    let (started_tx, started) = mpsc::sync_channel(1);
    let (finish, finish_rx) = mpsc::sync_channel(1);
    let server = Server::new(move |_| {
        started_tx.send(()).unwrap();
        finish_rx.recv_timeout(Duration::from_secs(5)).unwrap();
        Some(fetch(
            json!({"candidates":[{"videoId":"00000000001","title":"Late","channel":"Late"}]}),
        ))
    });
    let root = Root::new("station-race");
    let core = root.core(&server.url);
    cache(&core);
    start(&core, "artistRadio", REMOTE, seed());
    let other = core.clone();
    let job = std::thread::spawn(move || other.ensure_radio().unwrap());
    started.recv_timeout(Duration::from_secs(5)).unwrap();
    start(&core, "artistLibraryShuffle", "river", json!([]));
    finish.send(()).unwrap();
    assert!(!job.join().unwrap());
    let after = command(&core, "snapshot");
    assert_eq!(after["context"]["artistMode"], "libraryShuffle");
    assert_eq!(ids(&after["state"]["queue"]), ["a", "b"]);
    assert_eq!(after["radioLoading"], false);
    assert_eq!(after["radioError"], "");
}

#[test]
fn repeated_provider_page_switches_to_another_song_by_the_requested_artist() {
    let server = Server::new(|r| {
        let candidate = if r.param("artistBrowseId").is_some() {
            json!({"videoId":"00000000001","title":"Same","channel":"Related"})
        } else {
            json!({"videoId":"00000000002","title":"Fresh","channel":"Similar"})
        };
        Some(fetch(
            json!({"candidates":[candidate],"sources":["ytm-artist-radio"]}),
        ))
    });
    let root = Root::new("station-refill");
    let core = root.core(&server.url);
    start(
        &core,
        "artistRadio",
        REMOTE,
        json!([
            {"id":"yt:aaaaaaaaaaa","artist":"The Rivers","title":"Artist A"},
            {"id":"yt:bbbbbbbbbbb","artist":"The Rivers","title":"Artist B"}
        ]),
    );
    assert!(core.ensure_radio().unwrap());
    assert_eq!(command(&core, "next")["current"]["artist"], "Related");
    assert!(core.ensure_radio().unwrap());
    let calls = server.take();
    assert_eq!(calls.len(), 3);
    assert_ne!(calls[0].param("videoId"), calls[1].param("videoId"));
    assert_eq!(calls[1].param("videoId"), calls[2].param("videoId"));
    assert_eq!(calls[2].param("artistBrowseId"), None);
    assert_eq!(calls[2].param("artist"), Some("The Rivers"));
    assert_eq!(command(&core, "next")["current"]["title"], "Fresh");
}

#[test]
fn local_radio_uses_page_artist_for_station_and_song_credit_for_the_fallback() {
    let server = Server::new(|_| {
        Some(fetch(json!({
            "sources":["ytm-artist-radio"], "candidates":[
                {"videoId":"00000000001","title":"Song","channel":"Similar"}
            ]
        })))
    });
    let root = Root::new("library-page-station");
    let core = root.core(&server.url);
    start(
        &core,
        "artistRadio",
        "local-id",
        json!([{
            "id":"local-song","artist":"Featured Act","title":"Together"
        }]),
    );
    assert!(core.ensure_radio().unwrap());
    let calls = server.take();
    assert_eq!(calls.len(), 1);
    let call = &calls[0];
    assert_eq!(call.param("stationArtist"), Some("The Rivers"));
    assert_eq!(call.param("artistBrowseId"), None);
    assert_eq!(call.param("artist"), Some("Featured Act"));
    assert_eq!(call.param("songId"), Some("local-song"));
}

#[test]
fn new_station_can_fill_before_an_old_station_responds() {
    use std::io::{BufRead, BufReader, Write};
    use std::net::TcpListener;

    // Two simultaneous HTTP connections: keep the first response pending
    // until the app has received and persisted the second station.
    let server = TcpListener::bind("127.0.0.1:0").unwrap();
    let root = Root::new("two-stations");
    let core = root.core(&format!("http://{}", server.local_addr().unwrap()));
    let (started_tx, started) = mpsc::channel();
    let (done_tx, done) = mpsc::channel();
    let (finish, finish_rx) = mpsc::channel();
    let worker = std::thread::spawn(move || {
        let accept = || {
            let (stream, _) = server.accept().unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .unwrap();
            for line in BufReader::new(&stream).lines() {
                if line.unwrap().is_empty() {
                    break;
                }
            }
            stream
        };
        let respond = |mut stream: std::net::TcpStream, title: &str| {
            let body =
                json!({"candidates":[{"videoId":"00000000002","title":title,"channel":"Similar"}]})
                    .to_string();
            write!(stream,"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",body.len()).unwrap();
        };
        let old = accept();
        started_tx.send(()).unwrap();
        respond(accept(), "New station");
        finish_rx.recv_timeout(Duration::from_secs(5)).unwrap();
        respond(old, "Wrong station");
    });
    start(&core, "artistRadio", REMOTE, seed());
    let first = core.clone();
    let pending = std::thread::spawn(move || first.ensure_radio().unwrap());
    started.recv_timeout(Duration::from_secs(5)).unwrap();
    start(
        &core,
        "artistRadio",
        "other",
        json!([{"id":"new","title":"Other","artist":"The Rivers"}]),
    );
    let second = core.clone();
    let current = std::thread::spawn(move || done_tx.send(second.ensure_radio().unwrap()).unwrap());
    assert!(done.recv_timeout(Duration::from_secs(5)).unwrap());
    finish.send(()).unwrap();
    assert!(!pending.join().unwrap());
    current.join().unwrap();
    worker.join().unwrap();
    let q = command(&core, "snapshot");
    assert_eq!(q["context"]["id"], "other");
    assert_eq!(q["upcoming"][0]["title"], "New station");
    assert_eq!(q["radioLoading"], false);
    assert_eq!(q["radioError"], "");
}

#[test]
fn a_failed_station_preserves_the_seed_and_does_not_leak_errors_to_other_queues() {
    let server = Server::new(|_| None);
    let root = Root::new("station-unavailable");
    let core = root.core(&server.url);
    start(&core, "artistRadio", REMOTE, seed());
    assert!(!core.ensure_radio().unwrap());
    let page = command(&core, "snapshot");
    assert_eq!(page["current"]["id"], "yt:abcdefghijk");
    assert!(!page["radioError"].as_str().unwrap().is_empty());
    assert!(!core.ensure_radio().unwrap());
    assert_eq!(server.routes().len(), 1, "Failed requests have a cooldown");
    cache(&core);
    let shuffle = start(&core, "artistLibraryShuffle", "river", json!([]));
    assert_eq!(shuffle["radioError"], "");
    assert_eq!(shuffle["radioLoading"], false);
}

#[test]
fn station_can_start_before_popular_arrives_with_or_without_saved_tracks() {
    let server = Server::new(|_| {
        Some(fetch(json!({
            "sources":["ytm-artist-radio"],
            "candidates":[{"videoId":"00000000001","title":"Fresh","channel":"Related"}]
        })))
    });
    let root = Root::new("early-station");
    let core = root.core(&server.url);
    let online = start(&core, "artistRadio", REMOTE, json!([]));
    assert_eq!(online["current"]["id"], "yt:00000000001");
    assert_eq!(online["current"]["viaRadio"], false);
    // No matching seed in the station. A refill must keep the exact artist.
    assert!(!core.ensure_radio().unwrap());
    let calls = server.take();
    assert_eq!(calls.len(), 2);
    for call in calls {
        assert_eq!(call.param("artistBrowseId"), Some(&REMOTE[9..]));
        assert_eq!(call.param("songId"), None);
        assert_eq!(call.param("videoId"), None);
    }
    cache(&core);
    let local = start(&core, "artistRadio", "river", json!([]));
    assert!(matches!(local["current"]["id"].as_str(), Some("a" | "b")));
    assert!(server.routes().is_empty());
}
