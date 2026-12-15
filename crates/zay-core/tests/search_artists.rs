mod common;
use common::{fetch, ids, parse, Root, Server};
use serde_json::{json, Value};

fn row<'a>(page: &'a Value, id: &str) -> &'a Value {
    page["rows"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["id"] == id)
        .unwrap()
}

#[test]
fn online_search_uses_the_first_rank_per_kind_and_raw_id() {
    let server = Server::new(|r| {
        (r.route() == "GET /api/fetch/search").then(|| fetch(json!({
        "candidates":[{"videoId":"shared","title":"Song A"},{"videoId":"other","title":"Song B"}],
        "albums":[{"browseId":"shared","title":"Record","pinned":true}],
        "artists":[
            {"browseId":"shared","name":"Artist A","thumbnails":[{"url":"small"},{"url":"large"}]},
            {"browseId":"UCtwo","name":"Artist B"}
        ],
        "searchOrder":[
            {"type":"artist","id":"UCtwo"}, {"type":"album","id":"shared"},
            {"type":"song","id":"shared"}, {"type":"artist","id":"shared"},
            {"type":"song","id":"yt:other"}, {"type":"artist","id":"UCtwo"}
        ],
        "suggestions":["Another query"]
    })))
    });
    let root = Root::new("search-rank");
    let core = root.core(&server.url);
    let page = parse(&core.browse("Omnibar".into(), "Find".into()).unwrap());
    assert_eq!(
        ids(&page["rows"]),
        [
            "yt:shared",
            "yt:other",
            "shared",
            "ytartist:shared",
            "ytartist:UCtwo"
        ]
    );
    for (rank, id) in ["ytartist:UCtwo", "shared", "yt:shared", "ytartist:shared"]
        .iter()
        .enumerate()
    {
        assert_eq!(row(&page, id)["searchRank"], rank);
    }
    assert!(row(&page, "yt:other").get("searchRank").is_none());
    assert_eq!(row(&page, "shared")["pinned"], true);
    let artist = row(&page, "ytartist:shared");
    assert_eq!(artist["browseKind"], "artists");
    assert_eq!(artist["title"], "Artist A");
    assert_eq!(artist["artworkUrl"], "large");
    assert_eq!(artist["remote"], true);
    assert_eq!(
        ids(&page["extra"]["sections"]),
        ["newSongs", "newAlbums", "newArtists"]
    );
    assert_eq!(page["extra"]["suggestions"], json!(["Another query"]));
}

#[test]
fn malformed_optional_fields_do_not_hide_valid_or_legacy_results() {
    let server = Server::new(|r| {
        let mut body = json!({
            "candidates":[{"videoId":"v1","title":"Vid","channel":"C"}],
            "albums":[{"browseId":"a1","title":"Alb"}]
        });
        if r.param("q") == Some("mixed") {
            body["artists"] = json!([
                {"browseId":"bad/id","name":"Slash"}, {"browseId":"UCgood","name":"   "},
                {"name":"No id"}, "junk",
                {"browseId":"UCgood","name":" Good Artist ","thumbnails":"bad"},
                {"browseId":"UCgood","name":"Duplicate"}
            ]);
            body["searchOrder"] = json!([
                {"type":"unknown","id":"v1"}, {"type":"song","id":123},
                {"type":"song","id":"v1"}, "junk", {"type":"artist","id":"UCgood"}
            ]);
        }
        Some(fetch(body))
    });
    let root = Root::new("search-invalid");
    let core = root.core(&server.url);
    let page = parse(&core.browse("New music".into(), "mixed".into()).unwrap());
    assert_eq!(ids(&page["rows"]), ["yt:v1", "a1", "ytartist:UCgood"]);
    assert_eq!(row(&page, "yt:v1")["searchRank"], 2);
    let artist = row(&page, "ytartist:UCgood");
    assert_eq!(artist["name"], "Good Artist");
    assert!(artist["artworkUrl"].is_null());
    assert_eq!(artist["searchRank"], 4);
    let old = parse(&core.browse("New music".into(), "old".into()).unwrap());
    assert_eq!(ids(&old["rows"]), ["yt:v1", "a1"]);
    assert!(old["rows"][0].get("searchRank").is_none());
    assert_eq!(ids(&old["extra"]["sections"]), ["newSongs", "newAlbums"]);
}

const ID: &str = "ytartist:UCnew";

fn artist_server() -> Server {
    Server::new(|r| match r.route().as_str() {
        "GET /api/fetch/search" => Some(fetch(json!({
            "candidates":[
                {"videoId":"first","title":"One","channel":"New Artist","durationSec":200},
                {"videoId":"other","title":"Other","channel":"Other Artist","durationSec":200},
                {"videoId":"second","title":"Two","channel":"new artist","durationSec":180}
            ],
            "artists":[{"browseId":"UCnew","name":"New Artist","thumbnails":[{"url":"image"}]}],
            "searchOrder":[{"type":"artist","id":"UCnew"},{"type":"song","id":"second"}]
        }))),
        "POST /api/fetch/library/followed-artists"
        | "POST /api/fetch/library/followed-artists/unfollow" => Some(fetch(json!({"artists":[]}))),
        _ => None,
    })
}

#[test]
fn opening_an_artist_uses_ranked_tracks_without_following_or_calling_navidrome() {
    let server = artist_server();
    let root = Root::new("artist-open");
    let core = root.core(&server.url);
    core.browse("New music".into(), "Find".into()).unwrap();
    let page = parse(&core.artist_page(ID.into()).unwrap());
    assert_eq!(page["title"], "New Artist");
    assert_eq!(page["context"]["id"], ID);
    assert_eq!(page["context"]["artworkUrl"], "image");
    assert!(page["context"]["starred"].is_null());
    assert_eq!(page["offline"], false);
    let tracks = ["yt:second", "yt:first"];
    assert_eq!(ids(&page["topSongs"]), tracks);
    assert_eq!(ids(&parse(&core.artist_songs(ID.into()).unwrap())), tracks);
    let collection = parse(&core.open_collection("artists".into(), ID.into()).unwrap());
    assert_eq!(collection["kind"], "songs");
    assert_eq!(ids(&collection["rows"]), tracks);
    assert_eq!(
        core.setting("library.followedArtists".into(), None)
            .unwrap(),
        "null"
    );
    assert!(server
        .take()
        .iter()
        .skip(1)
        .all(|r| match r.route().as_str() {
            "GET /api/fetch/artist" => r.param("browseId") == Some("UCnew"),
            "GET /api/fetch/search" => r.param("q") == Some("New Artist"),
            _ => false,
        }));

    // Cached song lists are arrays. Updating the follow must handle both
    // those lists and the cached page objects.
    for (op, followed) in [("save", true), ("unsave", false)] {
        core.library_command(json!({"op":op, "kind":"artists","item":page["context"]}).to_string())
            .unwrap();
        let current = parse(&core.artist_page(ID.into()).unwrap());
        assert_eq!(!current["context"]["starred"].is_null(), followed);
        let online = parse(&core.browse("New music".into(), "Find".into()).unwrap());
        assert_eq!(!row(&online, ID)["starred"].is_null(), followed);
    }
}

#[test]
fn cached_artist_page_starts_from_search_without_a_second_request_or_follow() {
    let server = artist_server();
    let root = Root::new("artist-preview");
    let core = root.core(&server.url);
    core.browse("New music".into(), "Find".into()).unwrap();
    let seed = parse(
        &core
            .cached_collection("artistPage".into(), ID.into())
            .unwrap(),
    );
    assert_eq!(seed["preview"], true);
    assert_eq!(seed["cached"], true);
    assert_eq!(seed["context"]["artworkUrl"], "image");
    assert!(seed["context"]["starred"].is_null());
    assert_eq!(ids(&seed["topSongs"]), ["yt:second", "yt:first"]);
    assert_eq!(server.routes(), ["GET /api/fetch/search"]);
}

#[test]
fn search_preview_uses_artist_credits_and_never_guesses_from_substrings() {
    let server = Server::new(|r| match r.route().as_str() {
        "GET /api/fetch/search" => Some(fetch(json!({
            "artists":[{"browseId":"UCday","name":"Day"},{"browseId":"UCshort","name":"Short"}],
            "candidates":[
                {"videoId":"long","title":"Unrelated","channel":"Green Day"},
                {"videoId":"same","title":"Namesake","channel":"Day","artistBrowseIds":["UCother"]},
                {"videoId":"guest","title":"Together","channel":"Lead","artistBrowseIds":["UClead","UCday"]},
                {"videoId":"topic","title":"Solo","channel":"DAY - Topic"},
                {"videoId":"short","title":"Detail","channel":"Shorter"}
            ]
        }))),
        _ => None,
    });
    let root = Root::new("artist-credits");
    let core = root.core(&server.url);
    core.browse("New music".into(), "Find".into()).unwrap();
    let preview = |id: &str| {
        parse(
            &core
                .cached_collection("artistPage".into(), id.into())
                .unwrap(),
        )
    };
    assert_eq!(
        ids(&preview("ytartist:UCday")["topSongs"]),
        ["yt:guest", "yt:topic"]
    );
    assert!(ids(&preview("ytartist:UCshort")["topSongs"]).is_empty());
    assert_eq!(server.routes(), ["GET /api/fetch/search"]);
}

#[test]
fn a_late_mixed_order_preserves_the_ranked_cache_until_the_artist_arrives() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    let count = AtomicUsize::new(0);
    let server = Server::new(move |r| match r.route().as_str() {
        "GET /api/fetch/search" => {
            let attempt = count.fetch_add(1, Ordering::SeqCst);
            if attempt == 1 {
                return Some(fetch(json!({"searchOrderPending":true,
                    "candidates":[{"videoId":"track","title":"A song","channel":"Artist"}]})));
            }
            let key = if attempt == 0 {
                "UCprevious"
            } else {
                "UCcurrent"
            };
            Some(fetch(json!({"artists":[{"browseId":key,"name":"Artist"}],
                              "searchOrder":[{"id":key,"type":"artist"}]})))
        }
        _ => None,
    });
    let root = Root::new("late-order");
    let core = root.core(&server.url);
    let search = || parse(&core.browse("New music".into(), "Artist".into()).unwrap());
    let cached = || {
        parse(
            &core
                .cached_page("New music".into(), "Artist".into())
                .unwrap(),
        )
    };
    assert_eq!(ids(&search()["rows"]), ["ytartist:UCprevious"]);
    let first = search();
    assert_eq!(ids(&first["rows"]), ["yt:track"]);
    assert_eq!(first["extra"]["searchOrderPending"], true);
    assert_eq!(ids(&cached()["rows"]), ["ytartist:UCprevious"]);
    let complete = search();
    assert_ne!(complete["extra"]["searchOrderPending"], true);
    assert_eq!(row(&complete, "ytartist:UCcurrent")["searchRank"], 0);
    assert_eq!(ids(&cached()["rows"]), ["ytartist:UCcurrent"]);
    assert_eq!(server.routes().len(), 3);
}

#[test]
fn saved_online_order_uses_the_latest_follow_state_without_a_network_call() {
    let server = artist_server();
    let root = Root::new("artist-cached-follow");
    let core = root.core(&server.url);
    core.browse("New music".into(), "Find".into()).unwrap();
    let saved = || parse(&core.cached_page("New music".into(), "Find".into()).unwrap());
    let sync = |artists: Value| {
        core.cache_library(
            json!({"labels":[],"albums":[],"songs":[],"removed":[],"artists":artists}).to_string(),
        )
        .unwrap();
    };
    let before = saved();
    assert!(row(&before, ID)["starred"].is_null());
    sync(json!([{"id":ID,"name":"New Artist"}]));
    let followed = saved();
    assert_eq!(row(&followed, ID)["starred"], true);
    assert_eq!(row(&followed, ID)["searchRank"], 0);
    assert_eq!(ids(&before["rows"]), ids(&followed["rows"]));
    sync(json!([]));
    assert!(row(&saved(), ID)["starred"].is_null());
    assert_eq!(server.routes(), ["GET /api/fetch/search"]);
}

#[test]
fn synced_follows_without_timestamps_leave_search_on_unfollow() {
    let server = artist_server();
    let root = Root::new("artist-index");
    let core = root.core(&server.url);
    let item = json!({"id":ID,"name":"New Artist"});
    core.cache_library(
        json!({"labels":[],"albums":[],"songs":[],"removed":[],"artists":[item]}).to_string(),
    )
    .unwrap();
    let local = || parse(&core.browse("Search".into(), "New Artist".into()).unwrap());
    assert_eq!(row(&local(), ID)["starred"], true);
    core.library_command(json!({"op":"unsave","kind":"artists","item":item}).to_string())
        .unwrap();
    assert!(ids(&local()["rows"]).is_empty());
}

#[test]
fn offline_search_reopens_the_artist_after_restart_without_a_saved_artist_page() {
    let server = artist_server();
    let root = Root::new("offline-search-artist");
    {
        let core = root.core(&server.url);
        core.browse("New music".into(), "Find".into()).unwrap();
    }
    let core = root.core("http://127.0.0.1:9");
    let page = parse(&core.artist_page(ID.into()).unwrap());
    assert_eq!(page["title"], "New Artist");
    assert_eq!(page["offline"], true);
    assert!(page["context"]["starred"].is_null());
    assert_eq!(ids(&page["topSongs"]), ["yt:second", "yt:first"]);
    let collection = parse(&core.open_collection("artists".into(), ID.into()).unwrap());
    assert_eq!(collection["offline"], true);
    assert_eq!(collection["rows"], page["topSongs"]);
}
