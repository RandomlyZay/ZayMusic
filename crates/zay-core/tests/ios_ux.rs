mod common;

use common::{fetch, ids, parse, rest, Reply, Root, Server};
use serde_json::{json, Value};
use std::sync::{
    atomic::{AtomicBool, AtomicUsize, Ordering},
    Arc, Mutex, Weak,
};
use zay_core::{CoreObserver, NativeCore};

#[test]
fn cached_home_refreshes_history_without_requests_and_keeps_partial_shelves() {
    let discovery = Arc::new(AtomicBool::new(false));
    let server = Server::new({
        let discovery = discovery.clone();
        move |request| match request.path.as_str() {
            "/api/fetch/home" if discovery.load(Ordering::Relaxed) => Some(fetch(
                json!({"topSongs":[{"id":"top"}],"rediscover":[{"id":"old"}]}),
            )),
            "/rest/getAlbumList2" => {
                assert_eq!(request.param("type"), Some("newest"));
                assert_eq!(request.param("size"), Some("12"));
                Some(rest(
                    json!({"albumList2":{"album":[{"id":"new","name":"New album"}]}}),
                ))
            }
            "/rest/getPlaylists" => Some(rest(json!({"playlists":{}}))),
            _ => None,
        }
    });
    let root = Root::new("home-shelves");
    let core = root.core(&server.url);
    assert_eq!(core.cached_page("Home".into(), "".into()).unwrap(), "null");
    discovery.store(true, Ordering::Relaxed);
    core.browse("Home".into(), "".into()).unwrap();
    discovery.store(false, Ordering::Relaxed);
    let partial = parse(&core.browse("Home".into(), "".into()).unwrap());
    assert_eq!(partial["offline"], false);
    assert_eq!(ids(&partial["extra"]["shelves"][2]["items"]), ["top"]);
    assert_eq!(
        partial["extra"]["shelves"][1]["items"][0]["browseKind"],
        "albums"
    );

    core.record_context(json!({"kind":"playlists","id":"p","name":"Road trip"}).to_string())
        .unwrap();
    root.played(&[("recent", 10)]);
    server.take();
    let home = parse(&core.cached_page("Home".into(), "".into()).unwrap());
    assert_eq!(home["cached"], true);
    assert_eq!(
        ids(&home["extra"]["shelves"]),
        [
            "recentlyPlayedCollections",
            "recentlyAddedAlbums",
            "topSongs",
            "rediscover",
            "recentlyPlayedSongs"
        ]
    );
    assert_eq!(
        home["extra"]["shelves"][0]["items"][0]["browseKind"],
        "playlists"
    );
    assert_eq!(ids(&home["extra"]["shelves"][4]["items"]), ["recent"]);
    core.setting(
        "library.removed".into(),
        Some(json!(["top", "recent"]).to_string()),
    )
    .unwrap();
    let filtered = parse(&core.cached_page("Home".into(), "".into()).unwrap());
    assert_eq!(ids(&filtered["rows"]), ["old"]);
    assert!(ids(&filtered["extra"]["shelves"][2]["items"]).is_empty());
    assert!(ids(&filtered["extra"]["shelves"][4]["items"]).is_empty());
    let settings = format!("browse:{}", json!(["Settings", ""]));
    core.setting(settings, Some(json!({"title":"Settings"}).to_string()))
        .unwrap();
    assert_eq!(
        core.cached_page("Settings".into(), "".into()).unwrap(),
        "null"
    );
    assert!(server.take().is_empty());
}

#[test]
fn artist_ranks_library_tracks_and_preserves_release_types_and_offline_cache() {
    let matching_top = Arc::new(AtomicBool::new(false));
    let fixture = matching_top.clone();
    let server = Server::new(move |request| match request.path.as_str() {
        "/rest/getArtist" => Some(rest(
            json!({"artist":{"id":"artist","name":"The Rivers","coverArt":"art","starred":"2026-01-01","album":[
                {"id":"z","name":"Zulu","year":2026,"songCount":1,"releaseTypes":["album"]},
                {"id":"a","name":"Alpha","year":2023,"songCount":3},
                {"id":"b","name":"Bravo","year":2025,"songCount":5,"releaseTypes":["EP"]}
            ]}}),
        )),
        "/rest/getTopSongs" => {
            assert_eq!(request.param("artist"), Some("The Rivers"));
            let key = if fixture.load(Ordering::Relaxed) {
                "z1"
            } else {
                "wrong"
            };
            Some(rest(json!({"topSongs":{"song":[{"id":key}]}})))
        }
        "/rest/search3" => {
            assert_eq!(request.param("artistCount"), Some("0"));
            assert_eq!(request.param("albumCount"), Some("0"));
            Some(rest(json!({"searchResult3":{"song":[
                {"id":"a1","artistId":"artist","album":"Alpha","track":1},
                {"id":"compilation","artistId":"guest","artists":[{"id":"artist"}],"album":"Compilation","track":8},
                {"id":"same-name","artist":"The Rivers","artistId":"different","album":"Unrelated"}
            ]}})))
        }
        "/rest/getAlbum" => {
            let songs = match request.param("id") {
                Some("a") => json!([
                    {"id":"a2","track":2,"playCount":10},{"id":"a1","track":1,"playCount":10},
                    {"id":"guest","track":3,"artistId":"another-artist","playCount":100}
                ]),
                Some("b") => json!([{"id":"b1","playCount":20,"created":"2025-01-01T00:00:00Z"}]),
                _ => json!([{"id":"z1","playCount":2}]),
            };
            Some(rest(json!({"album":{"song":songs}})))
        }
        _ => None,
    });
    let root = Root::new("artist-page");
    let core = root.core(&server.url);
    root.played(&[("a2", 10)]);
    let page = parse(&core.artist_page("artist".into()).unwrap());
    assert_eq!(page["context"]["coverArt"], "art");
    assert_eq!(
        ids(&page["topSongs"]),
        ["b1", "a2", "a1", "z1", "compilation"]
    );
    assert_eq!(ids(&page["albums"]), ["z"]);
    assert_eq!(ids(&page["singles"]), ["b", "a"]);
    assert_eq!(
        ids(&parse(&core.artist_songs("artist".into()).unwrap())),
        ["a1", "a2", "b1", "compilation", "z1"]
    );
    matching_top.store(true, Ordering::Relaxed);
    assert_eq!(
        ids(&parse(&core.artist_page("artist".into()).unwrap())["topSongs"]),
        ["z1"]
    );
    server.take();
    let cached = parse(
        &core
            .cached_collection("artistPage".into(), "artist".into())
            .unwrap(),
    );
    assert_eq!(cached["cached"], true);
    let tracks = core
        .cached_collection("artistSongs".into(), "artist".into())
        .unwrap();
    assert_eq!(ids(&parse(&tracks)), ["a1", "a2", "b1", "compilation", "z1"]);
    assert!(server.take().is_empty());
    drop(server);
    let offline = parse(&core.artist_page("artist".into()).unwrap());
    assert_eq!(offline["offline"], true);
    assert_eq!(ids(&offline["topSongs"]), ["z1"]);
    assert_eq!(
        ids(&parse(&core.artist_songs("artist".into()).unwrap())),
        ["a1", "a2", "b1", "compilation", "z1"]
    );
}

fn queue(core: &NativeCore, command: Value) -> Value {
    parse(&core.queue_command(command.to_string()).unwrap())
}

fn queue_rows(core: &NativeCore) -> Vec<Value> {
    parse(&core.browse("Queue".into(), "".into()).unwrap())["rows"]
        .as_array()
        .unwrap()
        .clone()
}

#[test]
fn shuffle_moves_use_visible_positions_and_invalidate_prepared_playback() {
    let root = Root::new("queue-lanes");
    let core = root.core("http://127.0.0.1:9");
    let songs = json!([{"id":"a"},{"id":"b"},{"id":"c"},{"id":"d"},{"id":"e"}]);
    let context = json!({"kind":"albums","id":"album","name":"Album"});
    queue(&core, json!({"op":"set","songs":songs,"context":context}));
    queue(&core, json!({"op":"shuffle"}));
    queue(&core, json!({"op":"playLast","songs":[{"id":"p"}]}));
    let rows = queue_rows(&core);
    assert_eq!(rows[0]["queueLane"], "priority");
    let moved = &rows[3];
    let state = queue(
        &core,
        json!({"op":"moveItem","fromLane":"main","from":moved["queueIndex"],"toLane":"main","to":0}),
    );
    assert_eq!(state["upcoming"][1]["id"], moved["id"]);
    let state = queue(
        &core,
        json!({"op":"moveItem","fromLane":"main","from":moved["queueIndex"],"toLane":"priority","to":0}),
    );
    assert_eq!(state["current"]["id"], "a");
    assert_eq!(state["context"], context);
    assert_eq!(state["upcoming"][0]["id"], moved["id"]);
    assert_eq!(state["upcoming"][1]["id"], "p");
    let state = queue(&core, json!({"op":"next"}));
    assert_eq!(state["current"]["id"], moved["id"]);
    assert_eq!(ids(&state["state"]["history"]), ["a"]);

    let state = queue(&core, json!({"op":"clearMain"}));
    assert_eq!(state["current"]["id"], moved["id"]);
    assert_eq!(ids(&state["upcoming"]), ["p"]);
    queue(&core, json!({"op":"clearSecondary"}));
    let state = queue(
        &core,
        json!({"op":"restore","song":{"id":"lost"},"lane":"main","to":0}),
    );
    assert_eq!(ids(&state["upcoming"]), ["lost"]);
    let state = queue(&core, json!({"op":"next"}));
    assert_eq!(state["current"]["id"], "lost");
    drop(core);
    let core = root.core("http://127.0.0.1:9");
    let snapshot = queue(&core, json!({}));
    assert_eq!(snapshot["context"], context);
    let next = queue(&core, json!({"op":"next"}));
    assert_eq!(next["continue"], false);
    assert_eq!(next["state"]["history"], snapshot["state"]["history"]);
    let state = queue(&core, json!({"op":"set","songs":songs}));
    assert!(state["context"].is_null());
    queue(
        &core,
        json!({"op":"radio","songs":[{"id":"radio","title":"Radio"}]}),
    );
    let row = queue_rows(&core)
        .into_iter()
        .find(|row| row["id"] == "radio")
        .unwrap();
    assert_eq!(row["autoplay"], true);
}

#[test]
fn playlist_membership_reuses_revisions_and_edits_fresh_positions() {
    let entries = Arc::new(Mutex::new(vec![
        "a".to_owned(),
        "b".to_owned(),
        "a".to_owned(),
    ]));
    let revision = Arc::new(AtomicUsize::new(1));
    let server = Server::new({
        let entries = entries.clone();
        let revision = revision.clone();
        move |request| {
            let mut entries = entries.lock().unwrap();
            let changed = format!("revision-{}", revision.load(Ordering::Relaxed));
            let params = |name: &str| {
                request
                    .query
                    .iter()
                    .filter(|(key, _)| key == name)
                    .map(|(_, value)| value.clone())
                    .collect::<Vec<_>>()
            };
            match request.path.as_str() {
                "/rest/getPlaylists" => Some(rest(json!({"playlists":{"playlist":[
                    {"id":"q","name":"Unchanged","songCount":1,"duration":3},
                    {"id":"p","name":"Edited","songCount":entries.len(),"changed":changed}
                ]}}))),
                "/rest/getPlaylist" if request.param("id") == Some("q") => Some(rest(
                    json!({"playlist":{"id":"q","name":"Unchanged","duration":3,"readonly":true,"entry":[{"id":"b"}]}}),
                )),
                "/rest/getPlaylist" => {
                    let songs: Vec<_> = entries.iter().map(|id| json!({"id":id})).collect();
                    Some(rest(
                        json!({"playlist":{"id":"p","name":"Edited","changed":changed,"readonly":false,"entry":songs}}),
                    ))
                }
                "/rest/updatePlaylist" => {
                    for index in params("songIndexToRemove").iter().rev() {
                        entries.remove(index.parse::<usize>().unwrap());
                    }
                    entries.extend(params("songIdToAdd"));
                    revision.fetch_add(1, Ordering::Relaxed);
                    Some(rest(json!({})))
                }
                "/rest/createPlaylist" => {
                    *entries = params("songId");
                    revision.fetch_add(1, Ordering::Relaxed);
                    Some(rest(json!({"playlist":{"id":"p"}})))
                }
                "/api/fetch/jobs" => {
                    assert_eq!(request.json()["playlistIds"], json!(["p"]));
                    Some(fetch(json!({"job":{"id":"preview-job"}})))
                }
                _ => Some(Reply::Status(404)),
            }
        }
    });
    let root = Root::new("membership");
    let core = root.core(&server.url);
    core.record_context(json!({"kind":"playlists","id":"p","name":"Edited"}).to_string())
        .unwrap();
    let songs = json!([{"id":"a"},{"id":"a"},{"id":"b"},{"id":"d"}]);
    let membership = || parse(&core.playlist_membership(songs.to_string()).unwrap());
    let first = membership();
    assert_eq!(ids(&first["playlists"]), ["p", "q"]);
    assert_eq!(first["playlists"][0]["contains"], 2);
    assert_eq!(first["playlists"][1]["contains"], 1);
    for (id, readonly) in [("p", false), ("q", true)] {
        let cached = core.cached_collection("playlists".into(), id.into()).unwrap();
        assert_eq!(parse(&cached)["context"]["readonly"], readonly);
    }
    server.take();
    assert_eq!(membership(), first);
    assert_eq!(server.routes(), ["GET /rest/getPlaylists"]);
    entries.lock().unwrap().insert(0, "x".into());
    revision.fetch_add(1, Ordering::Relaxed);
    server.take();
    membership();
    assert_eq!(
        server.routes(),
        ["GET /rest/getPlaylists", "GET /rest/getPlaylist"]
    );
    let edit = |command: Value| parse(&core.playlist_command(command.to_string()).unwrap());
    let removed = edit(json!({"op":"removeSongs","id":"p","songIds":["a"]}));
    assert_eq!(
        removed,
        json!({"removed":[{"songId":"a","index":1},{"songId":"a","index":3}]})
    );
    for item in removed["removed"].as_array().unwrap() {
        edit(json!({"op":"insert","id":"p","songId":item["songId"],"index":item["index"]}));
    }
    let added = edit(
        json!({"op":"addMissing","id":"p","songs":[{"id":"a"},{"id":"d"},{"id":"d"},{"id":"yt:preview"}]}),
    );
    assert_eq!(added, json!({"added":1,"queued":1}));
    assert_eq!(*entries.lock().unwrap(), ["x", "a", "b", "a", "d"]);
    assert_eq!(membership()["playlists"][0]["contains"], 3);
    drop(server);
    let offline = membership();
    assert_eq!(offline["offline"], true);
    assert_eq!(offline["playlists"][0]["contains"], 3);
}

struct ReentrantObserver {
    core: Weak<NativeCore>,
    topics: Arc<Mutex<Vec<String>>>,
}

impl CoreObserver for ReentrantObserver {
    fn changed(&self, topic: String) {
        let core = self.core.upgrade().unwrap();
        match topic.as_str() {
            "queue" => {
                core.queue_command("{}".into()).unwrap();
            }
            "downloads" => {
                core.download_states(json!(["song"]).to_string()).unwrap();
            }
            "attention" => {
                core.attention_summary(false).unwrap();
            }
            _ => {}
        }
        self.topics.lock().unwrap().push(topic);
    }
}

#[test]
fn observer_reenters_queue_and_download_reads_and_states_match_requested_ids() {
    let root = Root::new("observer");
    let core = root.core("http://127.0.0.1:9");
    let topics = Arc::new(Mutex::new(vec![]));
    core.set_observer(Some(Box::new(ReentrantObserver {
        core: Arc::downgrade(&core),
        topics: topics.clone(),
    })));
    queue(&core, json!({"op":"set","songs":[{"id":"song"}]}));
    let plan = parse(
        &core
            .queue_download(json!({"id":"song"}).to_string())
            .unwrap(),
    );
    let ticket = plan["ticket"].as_u64().unwrap();
    core.begin_download("song".into(), ticket, "task".into())
        .unwrap();
    core.download_progress("song".into(), ticket, 1, 4).unwrap();
    let states = parse(
        &core
            .download_states(json!(["song", "unknown", "song"]).to_string())
            .unwrap(),
    );
    assert_eq!(
        states,
        json!({"song":{"state":"downloading","progress":0.25,"error":null}})
    );
    core.fail_download("song".into(), ticket, "http".into())
        .unwrap();
    let states = parse(&core.download_states(json!(["song"]).to_string()).unwrap());
    let all = parse(&core.download_states("[]".into()).unwrap());
    assert_eq!(all["song"], states["song"], "An empty list reads every download");
    assert_eq!(states["song"]["state"], "failed");
    assert_eq!(states["song"]["error"], "Server rejected the download.");
    assert_eq!(
        *topics.lock().unwrap(),
        [
            "queue",
            "downloads",
            "downloads",
            "downloads",
            "downloads",
            "attention"
        ]
    );
    core.set_observer(None);
    core.delete_download("song".into()).unwrap();
    assert_eq!(
        core.download_states(json!(["song"]).to_string()).unwrap(),
        "{}"
    );
    assert_eq!(topics.lock().unwrap().len(), 6);
}
