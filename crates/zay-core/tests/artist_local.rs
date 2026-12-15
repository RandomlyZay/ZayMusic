mod common;
use common::{ids, parse, rest, Root, Server};
use serde_json::{json, Value};

fn alpha_songs() -> Vec<Value> {
    vec![
        json!({"id":"a1","title":"Alpha One","artist":"The Rivers","artistId":"artist","album":"Alpha","albumId":"a","track":1,"discNumber":1,"playCount":3,"duration":180.0,"suffix":"opus"}),
        json!({"id":"a2","title":"Alpha Two","artist":"The Rivers","artistId":"artist","album":"Alpha","albumId":"a","track":2,"discNumber":1,"playCount":10,"duration":190.0,"suffix":"opus"}),
        json!({"id":"guest","title":"Guest Song","artist":"Guest","artistId":"other","album":"Alpha","albumId":"a","track":3,"discNumber":1,"duration":170.0}),
    ]
}

fn bravo_songs() -> Vec<Value> {
    vec![
        json!({"id":"b1","title":"Bravo One","artist":"The Rivers","artistId":"artist","album":"Bravo","albumId":"b","track":1,"discNumber":1,"playCount":20,"duration":210.0,"suffix":"opus"}),
    ]
}

fn zulu_songs() -> Vec<Value> {
    vec![
        json!({"id":"z1","title":"Zulu One","artist":"The Rivers","artistId":"artist","album":"Zulu","albumId":"z","track":1,"discNumber":1,"playCount":2,"duration":220.0,"suffix":"opus"}),
    ]
}

fn appearances() -> Vec<Value> {
    vec![
        json!({"id":"c1","title":"Comp One","artist":"Various","artistId":"guest","artists":[{"id":"artist","name":"The Rivers"}],"album":"Compilation","albumId":"comp","track":8,"discNumber":1,"duration":200.0}),
        json!({"id":"uncredited","title":"No Credit","album":"Compilation","albumId":"comp","track":9,"duration":200.0}),
        json!({"id":"same-name","title":"Same Name","artist":"The Rivers","artistId":"different","album":"Unrelated","albumId":"unrel","track":1,"duration":200.0}),
        json!({"id":"c2","title":"Comp Two","artist":"Various","artistId":"guest","artists":[{"id":"artist","name":"The Rivers"}],"album":"Compilation","albumId":"comp","track":10,"discNumber":1,"duration":200.0}),
    ]
}

fn artist_server() -> Server {
    Server::new(move |request| match request.path.as_str() {
        "/rest/getArtist" => Some(rest(json!({"artist":{
            "id":"artist","name":"The Rivers","coverArt":"art","starred":"2026-01-01",
            "album":[
                {"id":"z","name":"Zulu","year":2026,"songCount":1,"releaseTypes":["album"]},
                {"id":"a","name":"Alpha","year":2023,"songCount":3,"releaseTypes":["album"]},
                {"id":"b","name":"Bravo","year":2025,"songCount":1,"releaseTypes":["EP"]}
            ]
        }}))),
        "/rest/getTopSongs" => Some(rest(json!({"topSongs":{"song":[
            {"id":"b1"},{"id":"a2"},{"id":"uncredited"}
        ]}}))),
        "/rest/search3" => {
            assert_eq!(request.param("artistCount"), Some("0"));
            assert_eq!(request.param("albumCount"), Some("0"));
            Some(rest(json!({"searchResult3":{"song":appearances()}})))
        }
        "/rest/getAlbum" => {
            let songs = match request.param("id") {
                Some("a") => alpha_songs(),
                Some("b") => bravo_songs(),
                Some("z") => zulu_songs(),
                _ => return None,
            };
            Some(rest(json!({"album":{"song":songs}})))
        }
        _ => None,
    })
}

fn full_snapshot() -> String {
    let mut songs = alpha_songs();
    songs.extend(bravo_songs());
    songs.extend(zulu_songs());
    songs.extend(appearances());
    json!({
        "labels": [], "albums": [], "artists": [], "songs": songs, "removed": [],
        "listenLater": {"streamOnlyIds": ["c2"], "items": []}
    })
    .to_string()
}

fn count(requests: &[common::Request], route: &str) -> usize {
    requests.iter().filter(|r| r.route() == route).count()
}

const ALL_TRACKS: [&str; 6] = ["a1", "a2", "b1", "c1", "c2", "z1"];

#[test]
fn synced_artist_opening_skips_album_requests_and_keeps_tracks_and_metadata() {
    let server = artist_server();
    let root = Root::new("artist-local-requests");
    let core = root.core(&server.url);

    let page_before = parse(&core.artist_page("artist".into()).unwrap());
    let songs_before = parse(&core.artist_songs("artist".into()).unwrap());
    let before = server.take();
    assert_eq!(count(&before, "GET /rest/getAlbum"), 6);
    assert_eq!(count(&before, "GET /rest/search3"), 2);
    assert_eq!(ids(&songs_before), ALL_TRACKS);
    assert_eq!(ids(&page_before["topSongs"]), ["b1", "a2"]);
    assert_eq!(ids(&page_before["albums"]), ["z", "a"]);
    assert_eq!(ids(&page_before["singles"]), ["b"]);
    assert_eq!(page_before["context"]["songCount"], 6);
    assert_eq!(page_before["context"]["albumCount"], 3);

    core.cache_library(full_snapshot()).unwrap();
    server.take();
    let page_after = parse(&core.artist_page("artist".into()).unwrap());
    let after = server.take();
    assert_eq!(
        count(&after, "GET /rest/getAlbum"),
        0,
        "synced artist page must not fetch each release"
    );
    assert_eq!(count(&after, "GET /rest/search3"), 0);
    assert_eq!(count(&after, "GET /rest/getArtist"), 1);
    assert_eq!(count(&after, "GET /rest/getTopSongs"), 1);
    assert_eq!(after.len(), 2);
    assert_eq!(page_after, page_before);

    let songs_after = parse(&core.artist_songs("artist".into()).unwrap());
    let after_songs = server.take();
    assert_eq!(ids(&songs_after), ALL_TRACKS);
    assert_eq!(songs_after, songs_before);
    assert_eq!(count(&after_songs, "GET /rest/getAlbum"), 0);
    assert_eq!(count(&after_songs, "GET /rest/search3"), 0);
    assert_eq!(after_songs.len(), 2);
}

#[test]
fn partial_or_empty_sync_falls_back_to_live_tracks_instead_of_hiding_them() {
    let server = artist_server();
    let root = Root::new("artist-local-partial");
    let core = root.core(&server.url);

    let partial = json!({
        "labels": [], "albums": [], "artists": [], "removed": [],
        "songs": [alpha_songs()[0].clone()]
    })
    .to_string();
    core.cache_library(partial).unwrap();
    server.take();
    let page = parse(&core.artist_page("artist".into()).unwrap());
    let requests = server.take();
    assert_eq!(count(&requests, "GET /rest/getAlbum"), 3);
    assert_eq!(count(&requests, "GET /rest/search3"), 1);
    assert_eq!(page["context"]["songCount"], 6);
    assert_eq!(
        ids(&parse(&core.artist_songs("artist".into()).unwrap())),
        ALL_TRACKS
    );
    server.take();
    assert_eq!(ids(&page["albums"]), ["z", "a"]);
    assert_eq!(ids(&page["singles"]), ["b"]);

    // An empty snapshot is also incomplete, never an empty artist page.
    let empty =
        json!({"labels": [], "albums": [], "artists": [], "removed": [], "songs": []}).to_string();
    core.cache_library(empty).unwrap();
    server.take();
    let songs = parse(&core.artist_songs("artist".into()).unwrap());
    let requests = server.take();
    assert_eq!(count(&requests, "GET /rest/getAlbum"), 3);
    assert_eq!(count(&requests, "GET /rest/search3"), 1);
    assert_eq!(ids(&songs), ALL_TRACKS);
}

#[test]
fn synced_local_artist_keeps_offline_availability() {
    let server = artist_server();
    let root = Root::new("artist-local-offline");
    let core = root.core(&server.url);
    core.cache_library(full_snapshot()).unwrap();
    server.take();
    let online = parse(&core.artist_page("artist".into()).unwrap());
    let online_songs = parse(&core.artist_songs("artist".into()).unwrap());
    let requests = server.take();
    assert_eq!(count(&requests, "GET /rest/getAlbum"), 0);
    drop(server);
    let offline = parse(&core.artist_page("artist".into()).unwrap());
    assert_eq!(offline["offline"], true);
    assert_eq!(offline["title"], online["title"]);
    assert_eq!(ids(&offline["topSongs"]), ids(&online["topSongs"]));
    assert_eq!(ids(&offline["albums"]), ids(&online["albums"]));
    assert_eq!(ids(&offline["singles"]), ids(&online["singles"]));
    let offline_songs = parse(&core.artist_songs("artist".into()).unwrap());
    assert_eq!(offline_songs, online_songs);
}

#[test]
fn a_new_sync_and_removal_invalidate_the_local_artist_index() {
    let server = artist_server();
    let root = Root::new("artist-local-invalidate");
    let core = root.core(&server.url);

    let mut first = alpha_songs();
    first[0]["title"] = json!("Alpha One Synced");
    let mut songs = first;
    songs.extend(bravo_songs());
    songs.extend(zulu_songs());
    songs.extend(appearances());
    let snapshot = |songs: Vec<Value>| {
        json!({
            "labels": [], "albums": [], "artists": [], "songs": songs, "removed": [],
            "listenLater": {"streamOnlyIds": ["c2"], "items": []}
        })
        .to_string()
    };
    core.cache_library(snapshot(songs.clone())).unwrap();
    server.take();
    let tracks = parse(&core.artist_songs("artist".into()).unwrap());
    let requests = server.take();
    assert_eq!(count(&requests, "GET /rest/getAlbum"), 0);
    assert_eq!(requests.len(), 2);
    assert_eq!(
        tracks
            .as_array()
            .unwrap()
            .iter()
            .find(|s| s["id"] == "a1")
            .unwrap()["title"],
        "Alpha One Synced"
    );
    assert_eq!(ids(&tracks), ALL_TRACKS);

    let mut second: Vec<Value> = songs
        .iter()
        .filter(|song| song["id"] != "c1")
        .cloned()
        .collect();
    second.iter_mut().find(|song| song["id"] == "a1").unwrap()["title"] =
        json!("Alpha One Resynced");
    core.cache_library(snapshot(second)).unwrap();
    server.take();
    let tracks = parse(&core.artist_songs("artist".into()).unwrap());
    let requests = server.take();
    assert_eq!(count(&requests, "GET /rest/getAlbum"), 0);
    assert_eq!(requests.len(), 2);
    assert_eq!(
        tracks
            .as_array()
            .unwrap()
            .iter()
            .find(|s| s["id"] == "a1")
            .unwrap()["title"],
        "Alpha One Resynced"
    );
    assert_eq!(ids(&tracks), ["a1", "a2", "b1", "c2", "z1"]);

    core.setting("library.removed".into(), Some(json!(["a2"]).to_string()))
        .unwrap();
    server.take();
    let tracks = parse(&core.artist_songs("artist".into()).unwrap());
    let requests = server.take();
    assert_eq!(count(&requests, "GET /rest/getAlbum"), 0);
    assert_eq!(requests.len(), 2);
    assert_eq!(ids(&tracks), ["a1", "b1", "c2", "z1"]);
}

#[test]
fn synced_artist_keeps_release_classification_from_stored_album_metadata() {
    let server = Server::new(|request| match request.path.as_str() {
        "/rest/getArtist" => Some(rest(json!({"artist":{
            "id":"artist","name":"The Rivers",
            "album":[{"id":"a","name":"Alpha","songCount":3}]
        }}))),
        "/rest/getTopSongs" => Some(rest(json!({"topSongs":{"song":[]}}))),
        "/rest/search3" => Some(rest(json!({"searchResult3":{"song":[]}}))),
        "/rest/getAlbum" => Some(rest(json!({"album":{
            "id":"a","name":"Alpha","year":2023,"songCount":3,
            "releaseTypes":["album"],"song":alpha_songs()
        }}))),
        _ => None,
    });
    let root = Root::new("artist-local-classification");
    let core = root.core(&server.url);
    let before = parse(&core.artist_page("artist".into()).unwrap());
    assert_eq!(ids(&before["albums"]), ["a"]);
    assert!(ids(&before["singles"]).is_empty());
    server.take();

    let snapshot = json!({
        "labels": [],
        "albums": [{"id":"a","name":"Alpha","year":2023,"songCount":3,"releaseTypes":["album"]}],
        "artists": [],
        "songs": alpha_songs(),
        "removed": []
    });
    core.cache_library(snapshot.to_string()).unwrap();
    let after = parse(&core.artist_page("artist".into()).unwrap());
    let requests = server.take();
    assert_eq!(count(&requests, "GET /rest/getAlbum"), 0);
    assert_eq!(count(&requests, "GET /rest/search3"), 0);
    assert_eq!(ids(&after["albums"]), ["a"]);
    assert!(ids(&after["singles"]).is_empty());
    assert_eq!(after["albums"][0]["year"], 2023);
    assert_eq!(after["albums"][0]["releaseTypes"], json!(["album"]));
}

#[test]
fn first_synced_preview_also_works_for_stream_only_artists_offline() {
    let root = Root::new("artist-stream-preview");
    let server = Server::new(|_| None);
    let core = root.core(&server.url);
    let mut songs = alpha_songs();
    songs.extend(bravo_songs());
    core.cache_library(
        json!({
            "labels":[], "artists":[], "albums":[], "songs":songs, "removed":["a1"],
            "listenLater":{"streamOnlyIds":["a1", "a2", "b1", "guest"]}
        })
        .to_string(),
    )
    .unwrap();
    let seed = parse(
        &core
            .cached_collection("artistPage".into(), "artist".into())
            .unwrap(),
    );
    assert_eq!(seed["title"], "The Rivers");
    assert_eq!(seed["preview"], true);
    assert_eq!(ids(&seed["previewSongs"]), ["a2", "b1"]);
    assert_eq!(ids(&seed["topSongs"]), ["b1", "a2"]);
    assert!(server.routes().is_empty());
    let offline = parse(&core.artist_page("artist".into()).unwrap());
    assert_eq!(offline["offline"], true);
    assert_eq!(offline["topSongs"], seed["topSongs"]);
    assert_eq!(
        ids(&parse(&core.artist_songs("artist".into()).unwrap())),
        ["a2", "b1"]
    );
}

#[test]
fn duplicate_releases_and_unnumbered_tracks_keep_their_real_order_without_delaying_the_page() {
    let root = Root::new("artist-order");
    let server = Server::new(|r| match r.route().as_str() {
        "GET /rest/getArtist" => Some(rest(json!({"artist":{
            "id":"artist","name":"The Rivers","album":[
                {"id":"a","name":"Alpha","songCount":3},
                {"id":"a","name":"Alpha","songCount":3},
                {"id":"b","name":"Beta","songCount":2}]
        }}))),
        "GET /rest/getTopSongs" => Some(rest(json!({"topSongs":{"song":[
            {"id":"a1"},{"id":"removed","artistId":"artist"}
        ]}}))),
        "POST /api/fetch/library/album-orders" => {
            assert_eq!(r.json()["albumIds"], json!(["a", "b"]));
            Some(common::fetch(json!({"albums":{
                "a":{"ids":["a1","a2","a3"],"tracks":{"a1":5,"a2":3,"a3":22}},
                "b":{"ids":["b2","b1"],"tracks":{}}
            }})))
        }
        _ => None,
    });
    let core = root.core(&server.url);
    let songs = [("a","a1",0),("a","a2",0),("a","a3",1),("b","b1",0),("b","b2",0)].map(|(album,id,track)| {
        json!({"id":id,"title":id,"artistId":"artist","artist":"The Rivers","albumId":album,"track":track})
    });
    core.cache_library(
        json!({"labels":[],"artists":[],"albums":[],"songs":songs,"removed":["removed"]})
            .to_string(),
    )
    .unwrap();
    let page = parse(&core.artist_overview("artist".into()).unwrap());
    assert_eq!(page["context"]["songCount"], 5);
    assert_eq!(ids(&page["topSongs"]), ["a1"]);
    assert_eq!(page["context"]["albumCount"], 2);
    assert_eq!(page["pendingOrder"], json!(["a", "b"]));
    assert_eq!(
        server.routes(),
        ["GET /rest/getArtist", "GET /rest/getTopSongs"]
    );
    server.take();
    let ordered = parse(&core.complete_artist_order("artist".into()).unwrap());
    assert_eq!(ids(&ordered), ["a3", "a2", "a1", "b2", "b1"]);
    assert_eq!(ordered[0]["track"], 1);
    assert_eq!(ordered[1]["track"], 3);
    assert_eq!(ordered[2]["track"], 5);
    assert_eq!(
        parse(&core.complete_artist_order("artist".into()).unwrap()),
        ordered
    );
    assert_eq!(server.routes(), ["POST /api/fetch/library/album-orders"]);
    assert_eq!(parse(&core.artist_songs("artist".into()).unwrap()), ordered);
}

#[test]
fn late_order_lookup_cannot_undo_an_edit() {
    use std::{sync::mpsc, time::Duration};
    let root = Root::new("artist-late-order");
    let (send, started) = mpsc::channel();
    let (resume, gate) = mpsc::channel();
    let server = Server::new(move |r| {
        assert_eq!(r.route(), "POST /api/fetch/library/album-orders");
        send.send(()).unwrap();
        gate.recv_timeout(Duration::from_secs(5)).unwrap();
        Some(common::fetch(
            json!({"albums":{"a":{"ids":["a1"],"tracks":{"a1":6}}}}),
        ))
    });
    let core = root.core(&server.url);
    core.setting(
        "artistSongs:artist".into(),
        Some(json!([{"id":"a1","albumId":"a","title":"Old"}]).to_string()),
    )
    .unwrap();
    core.setting(
        format!("collection:{}", json!(["artistPage", "artist"])),
        Some(json!({"pendingOrder":["a"]}).to_string()),
    )
    .unwrap();
    let loading = core.clone();
    let old = std::thread::spawn(move || loading.complete_artist_order("artist".into()));
    started.recv_timeout(Duration::from_secs(5)).unwrap();
    let edited = json!([{"id":"a1","albumId":"a","title":"Edited"}]);
    core.setting("artistSongs:artist".into(), Some(edited.to_string()))
        .unwrap();
    resume.send(()).unwrap();
    assert!(old.join().unwrap().is_err());
    assert_eq!(
        parse(
            &core
                .cached_collection("artistSongs".into(), "artist".into())
                .unwrap()
        ),
        edited
    );
}

#[test]
fn refresh_reuses_recovered_album_numbers_only_for_unchanged_tracks() {
    let server = Server::new(|r| match r.route().as_str() {
        "GET /rest/getArtist" => Some(rest(json!({"artist":{
            "id":"artist","name":"The Rivers","album":[{"id":"a","name":"Alpha","songCount":2}]
        }}))),
        "GET /rest/getTopSongs" => Some(rest(json!({"topSongs":{"song":[]}}))),
        "POST /api/fetch/library/album-orders" => Some(common::fetch(json!({
            "albums":{"a":{"ids":["a1","a2"],"tracks":{"a1":2,"a2":1}}}
        }))),
        _ => None,
    });
    let root = Root::new("artist-order-refresh");
    let core = root.core(&server.url);
    let mut songs = alpha_songs();
    songs.truncate(2);
    for track in &mut songs {
        track["track"] = Value::Null;
    }
    let snapshot = |songs: &[Value]| {
        json!({"labels":[],"artists":[],"albums":[],"songs":songs,"removed":[]}).to_string()
    };
    core.cache_library(snapshot(&songs)).unwrap();
    core.artist_overview("artist".into()).unwrap();
    let first = parse(&core.complete_artist_order("artist".into()).unwrap());
    assert_eq!(ids(&first), ["a2", "a1"]);
    server.take();
    let refresh = parse(&core.artist_overview("artist".into()).unwrap());
    assert!(refresh.get("pendingOrder").is_none());
    assert_eq!(
        parse(
            &core
                .cached_collection("artistSongs".into(), "artist".into())
                .unwrap()
        ),
        first
    );
    assert_eq!(
        server.routes(),
        ["GET /rest/getArtist", "GET /rest/getTopSongs"]
    );
    songs[0]["title"] = json!("Different title");
    core.cache_library(snapshot(&songs)).unwrap();
    let edited = parse(&core.artist_overview("artist".into()).unwrap());
    assert_eq!(edited["pendingOrder"], json!(["a"]));
}
