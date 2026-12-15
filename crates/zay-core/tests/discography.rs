mod common;
use common::{fetch, ids, parse, Reply, Root, Server};
use serde_json::{json, Value};

const ARTIST: &str = "ytartist:UCstudio";

fn page(full: bool) -> Value {
    let mut data = json!({
        "browseId":"UCstudio", "name":"The Studio", "monthlyListeners":"12.4M",
        "thumbnails":[{"url":"small"},{"url":"portrait"}],
        "candidates":[{"videoId":"abc123", "title":"Top", "channel":"The Studio"},
                      {"videoId":"abc123", "title":"Duplicate"}, {"videoId":"bad/id", "title":"Invalid"}],
        "albums":[{"browseId":"MPRE_new", "title":"New", "year":2026, "thumbnails":[{"url":"cover"}]},
                  {"browseId":"MPRE_new","title":"Duplicate"},{"browseId":"bad/id","title":"Invalid"}],
        "singles":[{"browseId":"MPRE_single","title":"Single"}, {"browseId":"MPRE_new","title":"Duplicate"}],
        "hasMore": !full,
    });
    if full {
        data["candidates"]
            .as_array_mut()
            .unwrap()
            .push(json!({"videoId":"abc456","title":"Second","channel":"The Studio"}));
        data["albums"]
            .as_array_mut()
            .unwrap()
            .push(json!({"browseId":"MPRE_old","title":"First record","year":1991}));
        data["singles"]
            .as_array_mut()
            .unwrap()
            .push(json!({"browseId":"MPRE_ep","title":"An EP","releaseType":"EP"}));
    }
    data
}

fn albums_server() -> Server {
    Server::new(|r| match r.route().as_str() {
        "GET /api/fetch/artist" if r.param("browseId") == Some("UCstudio") => {
            Some(fetch(page(r.param("full") == Some("true"))))
        }
        "GET /api/fetch/album" => Some(fetch(json!({
            "album":{"title":"An EP","browseId":"MPRE_ep","artist":"The Studio"},
            "candidates":[{"title":"Track 1","videoId":"single","channel":"The Studio"}],
        }))),
        "POST /api/fetch/library/followed-artists"
        | "POST /api/fetch/library/followed-artists/unfollow" => Some(fetch(json!({}))),
        _ => None,
    })
}

#[test]
fn late_popular_tracks_keep_saved_songs_but_do_not_restore_a_removed_release() {
    let root = Root::new("late-popular");
    let previous = albums_server();
    {
        let core = root.core(&previous.url);
        core.artist_discography(ARTIST.into()).unwrap();
    }
    let current = Server::new(|request| {
        assert_eq!(request.route(), "GET /api/fetch/artist");
        assert_eq!(request.param("full"), Some("true"));
        let waiting = request.param("waitForSongs") == Some("true");
        let mut result = page(false);
        result["hasMore"] = json!(false);
        result["popularPending"] = json!(!waiting);
        if waiting {
            result["candidates"]
                .as_array_mut()
                .unwrap()
                .push(json!({"videoId":"abc789","title":"New track","channel":"The Studio"}));
        }
        Some(fetch(result))
    });
    let core = root.core(&current.url);
    let pending = parse(&core.artist_discography(ARTIST.into()).unwrap());
    assert_eq!(pending["popularPending"], true);
    assert_eq!(ids(&pending["albums"]), ["MPRE_new"]);
    assert_eq!(ids(&pending["topSongs"]), ["yt:abc123", "yt:abc456"]);
    let latest = parse(&core.artist_popular(ARTIST.into()).unwrap());
    assert_eq!(latest["popularPending"], false);
    assert_eq!(ids(&latest["albums"]), ["MPRE_new"]);
    assert_eq!(ids(&latest["topSongs"]), ["yt:abc123", "yt:abc789"]);
    let saved = parse(
        &core
            .cached_collection("artistPage".into(), ARTIST.into())
            .unwrap(),
    );
    assert_eq!(saved["topSongs"], latest["topSongs"]);
    assert_eq!(current.routes().len(), 2);
}

#[test]
fn overview_and_complete_pages_use_the_artist_id_and_the_remote_album_route() {
    let server = albums_server();
    let root = Root::new("artist-releases");
    let core = root.core(&server.url);
    let page = parse(&core.artist_page(ARTIST.into()).unwrap());
    assert_eq!(page["context"]["name"], "The Studio");
    assert_eq!(page["context"]["monthlyListeners"], "12.4M");
    assert_eq!(page["context"]["artworkUrl"], "portrait");
    assert!(page["context"]["starred"].is_null());
    assert_eq!(ids(&page["topSongs"]), ["yt:abc123"]);
    assert_eq!(ids(&page["albums"]), ["MPRE_new"]);
    assert_eq!(ids(&page["singles"]), ["MPRE_single"]);
    assert_eq!(page["albums"][0]["artist"], "The Studio");
    assert_eq!(page["albums"][0]["year"], 2026);
    assert_eq!(page["albums"][0]["artworkUrl"], "cover");
    assert_eq!(page["hasMore"], true);
    assert_eq!(server.routes(), ["GET /api/fetch/artist"]);
    assert_eq!(server.take()[0].param("full"), Some("false"));

    let full = parse(&core.artist_discography(ARTIST.into()).unwrap());
    assert_eq!(full["hasMore"], false);
    assert_eq!(full["context"]["albumCount"], 4);
    assert_eq!(ids(&full["topSongs"]), ["yt:abc123", "yt:abc456"]);
    assert_eq!(ids(&full["albums"]), ["MPRE_new", "MPRE_old"]);
    assert_eq!(ids(&full["singles"]), ["MPRE_single", "MPRE_ep"]);
    for field in ["albums", "singles"] {
        assert!(full[field]
            .as_array()
            .unwrap()
            .iter()
            .all(|row| row["browseKind"] == "newAlbums"));
    }
    let ep = &full["singles"][1];
    assert_eq!(ep["releaseType"], "EP");
    let opened = parse(
        &core
            .open_collection(
                ep["browseKind"].as_str().unwrap().into(),
                ep["id"].as_str().unwrap().into(),
            )
            .unwrap(),
    );
    assert_eq!(ids(&opened["rows"]), ["yt:single"]);
    assert_eq!(opened["context"]["id"], "MPRE_ep");
    let calls = server.take();
    assert_eq!(calls.len(), 2);
    assert_eq!(calls[0].param("full"), Some("true"));
    assert_eq!(calls[1].param("browseId"), Some("MPRE_ep"));
    assert_eq!(
        core.setting("library.followedArtists".into(), None)
            .unwrap(),
        "null"
    );
    assert!(core.artist_discography("libraryArtist".into()).is_err());
    assert!(server.routes().is_empty());
}

#[test]
fn a_new_overview_or_failed_expansion_keeps_the_complete_saved_page_and_playable_tracks() {
    let root = Root::new("artist-saved");
    let server = albums_server();
    let expected = {
        let core = root.core(&server.url);
        let full = parse(&core.artist_discography(ARTIST.into()).unwrap());
        let overview = parse(&core.artist_page(ARTIST.into()).unwrap());
        assert_eq!(overview["hasMore"], true);
        assert_eq!(overview["albums"], full["albums"]);
        assert_eq!(overview["singles"], full["singles"]);
        assert_eq!(overview["context"]["songCount"], 2);
        assert_eq!(overview["context"]["albumCount"], 4);
        full
    };
    let down = Server::new(|_| Some(Reply::Status(502)));
    let core = root.core(&down.url);
    assert!(core.artist_discography(ARTIST.into()).is_err());
    let offline = parse(&core.artist_page(ARTIST.into()).unwrap());
    assert_eq!(offline["offline"], true);
    assert_eq!(offline["albums"], expected["albums"]);
    assert_eq!(offline["singles"], expected["singles"]);
    assert_eq!(
        parse(&core.artist_songs(ARTIST.into()).unwrap()),
        expected["topSongs"]
    );
    assert!(down
        .routes()
        .iter()
        .all(|route| route == "GET /api/fetch/artist"));
}

#[test]
fn complete_refresh_replaces_removed_releases_and_respects_follow_changes() {
    let root = Root::new("artist-follow");
    let server = albums_server();
    let core = root.core(&server.url);
    let full = parse(&core.artist_discography(ARTIST.into()).unwrap());
    for (op, followed) in [("save", true), ("unsave", false)] {
        core.library_command(
            json!({"op":op, "kind":"artists", "item":full["context"]}).to_string(),
        )
        .unwrap();
        let now = parse(
            &core
                .cached_collection("artistPage".into(), ARTIST.into())
                .unwrap(),
        );
        assert_eq!(!now["context"]["starred"].is_null(), followed);
        let refreshed = parse(&core.artist_discography(ARTIST.into()).unwrap());
        assert_eq!(!refreshed["context"]["starred"].is_null(), followed);
    }
    drop(core);
    let fresh = Server::new(|_| {
        let mut shorter = page(false);
        shorter["hasMore"] = json!(false);
        Some(fetch(shorter))
    });
    let updated = parse(&root.core(&fresh.url).artist_page(ARTIST.into()).unwrap());
    assert_eq!(ids(&updated["albums"]), ["MPRE_new"]);
    assert_eq!(ids(&updated["singles"]), ["MPRE_single"]);
}

#[test]
fn a_mismatched_artist_never_gets_saved_over_the_requested_one() {
    let root = Root::new("artist-identity");
    let server = albums_server();
    let core = root.core(&server.url);
    let full = parse(&core.artist_discography(ARTIST.into()).unwrap());
    drop(core);
    let wrong = Server::new(|_| {
        let mut other = page(true);
        other["browseId"] = json!("UCother");
        Some(fetch(other))
    });
    let core = root.core(&wrong.url);
    assert!(core.artist_discography(ARTIST.into()).is_err());
    let cached = parse(
        &core
            .cached_collection("artistPage".into(), ARTIST.into())
            .unwrap(),
    );
    assert_eq!(full["albums"], cached["albums"]);
    assert_eq!(full["context"], cached["context"]);
}

#[test]
fn older_expansion_cannot_replace_newer_cached_page_or_queue() {
    use std::{
        io::{BufRead, BufReader, Write},
        net::TcpListener,
        sync::mpsc,
        time::Duration,
    };
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let root = Root::new("artist-overlap");
    let core = root.core(&format!("http://{}", listener.local_addr().unwrap()));
    let (start, started) = mpsc::channel();
    let (resume, gate) = mpsc::channel();
    let server = std::thread::spawn(move || {
        let request = || {
            let (stream, _) = listener.accept().unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .unwrap();
            let mut lines = BufReader::new(&stream).lines();
            assert!(lines
                .next()
                .unwrap()
                .unwrap()
                .starts_with("GET /api/fetch/artist?"));
            assert!(lines.any(|line| line.unwrap().is_empty()));
            stream
        };
        let write = |mut stream: std::net::TcpStream, data: Value| {
            let body = data.to_string();
            write!(stream, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",body.len()).unwrap();
        };
        let old = request();
        start.send(()).unwrap();
        let new = request();
        let mut fresh = page(true);
        fresh["name"] = json!("New name");
        fresh["candidates"][0]["videoId"] = json!("newTrack");
        write(new, fresh);
        gate.recv_timeout(Duration::from_secs(5)).unwrap();
        write(old, page(true));
    });
    let first = core.clone();
    let slow = std::thread::spawn(move || first.artist_discography(ARTIST.into()));
    started.recv_timeout(Duration::from_secs(5)).unwrap();
    let new = parse(&core.artist_discography(ARTIST.into()).unwrap());
    resume.send(()).unwrap();
    slow.join().unwrap().unwrap();
    server.join().unwrap();
    let cached = parse(
        &core
            .cached_collection("artistPage".into(), ARTIST.into())
            .unwrap(),
    );
    assert_eq!(cached["title"], "New name");
    let songs = parse(
        &core
            .cached_collection("artistSongs".into(), ARTIST.into())
            .unwrap(),
    );
    assert_eq!(songs, new["topSongs"]);
}
