mod common;
use common::{fetch, ids, parse, Root, Server};
use serde_json::{json, Value};

fn row<'a>(rows: &'a [Value], id: &str) -> &'a Value {
    rows.iter().find(|row| row["id"] == id).unwrap()
}

#[test]
fn online_search_ranks_mixed_rows_and_adds_remote_artists() {
    let server = Server::new(|r| {
        (r.route() == "GET /api/fetch/search").then(|| {
            fetch(json!({
                "candidates":[
                    {"videoId":"vidA","title":"Song A","channel":"Channel A","durationSec":100},
                    {"videoId":"vidB","title":"Song B","channel":"Channel B","durationSec":120}
                ],
                "albums":[
                    {"browseId":"MPRE1","title":"Album One","artist":"Channel A","pinned":false},
                    {"browseId":"MPRE2","title":"Album Two","pinned":true}
                ],
                "artists":[
                    {"browseId":"UCone","name":"Artist One","thumbnails":[{"url":"https://img.invalid/s"},{"url":"https://img.invalid/l"}]},
                    {"browseId":"UCtwo","name":"Artist Two"}
                ],
                "searchOrder":[
                    {"type":"artist","id":"UCtwo"},
                    {"type":"album","id":"MPRE2"},
                    {"type":"song","id":"vidB"},
                    {"type":"artist","id":"UCone"},
                    {"type":"album","id":"MPRE1"},
                    {"type":"song","id":"vidA"},
                    {"type":"artist","id":"UCtwo"}
                ],
                "correction":null,
                "suggestions":[]
            }))
        })
    });
    let root = Root::new("search-rank");
    let core = root.core(&server.url);
    let page = parse(&core.browse("New music".into(), "Find".into()).unwrap());
    assert_eq!(
        ids(&page["rows"]),
        [
            "yt:vidA",
            "yt:vidB",
            "MPRE1",
            "MPRE2",
            "ytartist:UCone",
            "ytartist:UCtwo"
        ]
    );
    let rows = page["rows"].as_array().unwrap();
    assert_eq!(row(rows, "yt:vidA")["searchRank"], 5);
    assert_eq!(row(rows, "yt:vidB")["searchRank"], 2);
    assert_eq!(row(rows, "MPRE1")["searchRank"], 4);
    assert_eq!(row(rows, "MPRE2")["searchRank"], 1);
    assert_eq!(row(rows, "ytartist:UCone")["searchRank"], 3);
    assert_eq!(row(rows, "ytartist:UCtwo")["searchRank"], 0);
    assert_eq!(row(rows, "MPRE2")["pinned"], true);
    let artist = row(rows, "ytartist:UCone");
    assert_eq!(artist["browseKind"], "artists");
    assert_eq!(artist["name"], "Artist One");
    assert_eq!(artist["title"], "Artist One");
    assert_eq!(artist["remote"], true);
    assert_eq!(artist["artworkUrl"], "https://img.invalid/l");
    assert_eq!(row(rows, "ytartist:UCtwo")["artworkUrl"], Value::Null);
    let sections = page["extra"]["sections"].as_array().unwrap();
    assert_eq!(
        sections
            .iter()
            .map(|section| section["id"].as_str().unwrap())
            .collect::<Vec<_>>(),
        ["newSongs", "newAlbums", "newArtists"]
    );
    assert_eq!(sections[2]["title"], "New artists");
    assert_eq!(page["extra"]["correction"], Value::Null);
    assert_eq!(page["extra"]["suggestions"], json!([]));
}

#[test]
fn search_ranks_match_raw_ids_by_type_and_first_position() {
    let server = Server::new(|r| {
        (r.route() == "GET /api/fetch/search").then(|| {
            fetch(json!({
                "candidates":[
                    {"videoId":"shared","title":"Shared song","channel":"C"},
                    {"videoId":"other","title":"Other","channel":"C"}
                ],
                "albums":[{"browseId":"shared","title":"Shared album"}],
                "artists":[{"browseId":"shared","name":"Shared artist"}],
                "searchOrder":[
                    {"type":"album","id":"shared"},
                    {"type":"unknown","id":"shared"},
                    {"type":"song","id":"shared"},
                    {"type":"album","id":"shared"},
                    {"type":"artist","id":"ytartist:shared"},
                    {"type":"song","id":"yt:shared"}
                ]
            }))
        })
    });
    let root = Root::new("search-mixed-ids");
    let core = root.core(&server.url);
    let page = parse(&core.browse("Omnibar".into(), "query".into()).unwrap());
    let rows = page["rows"].as_array().unwrap();
    assert_eq!(row(rows, "yt:shared")["searchRank"], 2);
    assert_eq!(row(rows, "shared")["searchRank"], 0);
    assert!(!row(rows, "ytartist:shared")
        .as_object()
        .unwrap()
        .contains_key("searchRank"));
    assert!(!row(rows, "yt:other")
        .as_object()
        .unwrap()
        .contains_key("searchRank"));
}

#[test]
fn invalid_search_payloads_are_ignored_without_losing_valid_rows() {
    let server = Server::new(|r| {
        r.route()
            .eq("GET /api/fetch/search")
            .then(|| match r.param("q") {
                Some("bad-entries") => fetch(json!({
                    "candidates":[{"videoId":"v1","title":"Vid","channel":"C"}],
                    "albums":[{"browseId":"a1","title":"Alb"}],
                    "artists":[
                        {"browseId":"bad/id","name":"Slash"},
                        {"browseId":"UCblank","name":"   "},
                        {"name":"No id"},
                        "junk",
                        {"browseId":"UCgood","name":" Good Artist ","thumbnails":"not-an-array"},
                        {"browseId":"UCgood","name":"Duplicate Good"}
                    ],
                    "searchOrder":[
                        {"type":"unknown","id":"v1"},
                        {"type":"song","id":123},
                        {"type":"song","id":"v1"},
                        "junk",
                        {"type":"album","id":""},
                        {"type":"album","id":"a1"},
                        {"type":"artist","id":"UCgood"}
                    ]
                })),
                _ => fetch(json!({
                    "candidates":[{"videoId":"v1","title":"Vid","channel":"C"}],
                    "albums":[{"browseId":"a1","title":"Alb"}],
                    "artists":"not-an-array",
                    "searchOrder":{"type":"song","id":"v1"}
                })),
            })
    });
    let root = Root::new("search-invalid");
    let core = root.core(&server.url);
    let page = parse(
        &core
            .browse("New music".into(), "bad-entries".into())
            .unwrap(),
    );
    assert_eq!(ids(&page["rows"]), ["yt:v1", "a1", "ytartist:UCgood"]);
    let rows = page["rows"].as_array().unwrap();
    assert_eq!(row(rows, "yt:v1")["searchRank"], 2);
    assert_eq!(row(rows, "a1")["searchRank"], 5);
    let artist = row(rows, "ytartist:UCgood");
    assert_eq!(artist["name"], "Good Artist");
    assert_eq!(artist["title"], "Good Artist");
    assert_eq!(artist["artworkUrl"], Value::Null);
    assert_eq!(artist["searchRank"], 6);

    let old = parse(
        &core
            .browse("New music".into(), "wrong-shapes".into())
            .unwrap(),
    );
    assert_eq!(ids(&old["rows"]), ["yt:v1", "a1"]);
    assert!(!old["rows"][0]
        .as_object()
        .unwrap()
        .contains_key("searchRank"));
    assert!(old["extra"]["sections"]
        .as_array()
        .unwrap()
        .iter()
        .all(|section| section["id"] != "newArtists"));
}

#[test]
fn unfollowed_artist_opens_before_following_without_navidrome_or_phantom_follows() {
    let server = Server::new(|r| match r.route().as_str() {
        "GET /api/fetch/search" => {
            let body = if r.param("q") == Some("Find") {
                json!({
                    "candidates":[{"videoId":"wrong","title":"Wrong","channel":"Someone Else","durationSec":100}],
                    "albums":[],
                    "artists":[{"browseId":"UCnew","name":"New Artist","thumbnails":[{"url":"https://img.invalid/new.jpg"}]}],
                    "searchOrder":[{"type":"artist","id":"UCnew"},{"type":"song","id":"wrong"}]
                })
            } else {
                json!({
                    "candidates":[
                        {"videoId":"good1","title":"Hit One","channel":"New Artist","durationSec":200},
                        {"videoId":"other","title":"Not Them","channel":"Other Artist","durationSec":200},
                        {"videoId":"good2","title":"Hit Two","channel":"new artist","durationSec":180}
                    ],
                    "albums":[],
                    "artists":[],
                    "searchOrder":[]
                })
            };
            Some(fetch(body))
        }
        "POST /api/fetch/library/followed-artists"
        | "POST /api/fetch/library/followed-artists/unfollow" => Some(fetch(json!({"artists":[]}))),
        _ => None,
    });
    let root = Root::new("new-artist-open");
    let core = root.core(&server.url);
    assert_eq!(
        core.setting("library.followedArtists".into(), None)
            .unwrap(),
        "null"
    );
    let page = parse(&core.browse("New music".into(), "Find".into()).unwrap());
    let artist = row(page["rows"].as_array().unwrap(), "ytartist:UCnew");
    assert_eq!(artist["browseKind"], "artists");
    assert_eq!(artist["remote"], true);
    assert_eq!(artist["artworkUrl"], "https://img.invalid/new.jpg");
    assert_eq!(artist["searchRank"], 0);

    let id = "ytartist:UCnew";
    let artist_page = parse(&core.artist_page(id.into()).unwrap());
    assert_eq!(artist_page["title"], "New Artist");
    assert_eq!(artist_page["context"]["id"], id);
    assert_eq!(artist_page["context"]["name"], "New Artist");
    assert_eq!(artist_page["context"]["remote"], true);
    assert!(artist_page["context"]["starred"].is_null());
    assert_eq!(ids(&artist_page["topSongs"]), ["yt:good1", "yt:good2"]);
    assert_eq!(artist_page["offline"], false);
    let songs = parse(&core.artist_songs(id.into()).unwrap());
    assert_eq!(ids(&songs), ["yt:good1", "yt:good2"]);
    let collection = parse(&core.open_collection("artists".into(), id.into()).unwrap());
    assert_eq!(collection["kind"], "songs");
    assert_eq!(collection["context"]["id"], id);
    assert!(collection["context"]["starred"].is_null());
    assert_eq!(ids(&collection["rows"]), ["yt:good1", "yt:good2"]);
    assert_eq!(
        core.setting("library.followedArtists".into(), None)
            .unwrap(),
        "null"
    );
    let routes = server.take();
    assert!(routes
        .iter()
        .all(|request| request.route() == "GET /api/fetch/search"));

    core.library_command(
        json!({"op":"save","kind":"artists","item":{"id":id,"name":"New Artist","artworkUrl":"https://img.invalid/new.jpg"}})
            .to_string(),
    )
    .unwrap();
    let followed = parse(
        &core
            .setting("library.followedArtists".into(), None)
            .unwrap(),
    );
    assert_eq!(followed.as_array().unwrap().len(), 1);
    assert_eq!(followed[0]["id"], id);
    let followed_page = parse(&core.artist_page(id.into()).unwrap());
    assert!(!followed_page["context"]["starred"].is_null());
    let followed_collection = parse(&core.open_collection("artists".into(), id.into()).unwrap());
    assert!(!followed_collection["context"]["starred"].is_null());

    core.library_command(
        json!({"op":"unsave","kind":"artists","item":{"id":id,"name":"New Artist"}}).to_string(),
    )
    .unwrap();
    let unfollowed_page = parse(&core.artist_page(id.into()).unwrap());
    assert!(unfollowed_page["context"]["starred"].is_null());
    assert_eq!(
        parse(
            &core
                .setting("library.followedArtists".into(), None)
                .unwrap()
        ),
        json!([])
    );
}

#[test]
fn unfollowed_artist_opens_from_offline_search_cache() {
    let root = Root::new("offline-search-artist");
    let core = root.core("http://127.0.0.1:9");
    let key = format!("browse:{}", json!(["New music", "Offline Query"]));
    core.setting(
        key,
        Some(
            json!({
                "title":"New music",
                "kind":"songs",
                "rows":[
                    {"id":"yt:off1","title":"Offline Song","artist":"Cached Artist","durationSec":90},
                    {"id":"ytartist:UCoff","browseId":"UCoff","name":"Cached Artist","title":"Cached Artist","browseKind":"artists","remote":true,"artworkUrl":"https://img.invalid/off.png"}
                ],
                "extra":{"sections":[{"id":"newSongs","title":"New music","start":0,"count":1},{"id":"newArtists","title":"New artists","start":1,"count":1}]},
                "offline":false
            })
            .to_string(),
        ),
    )
    .unwrap();
    assert_eq!(
        core.setting("library.followedArtists".into(), None)
            .unwrap(),
        "null"
    );
    let page = parse(&core.artist_page("ytartist:UCoff".into()).unwrap());
    assert_eq!(page["title"], "Cached Artist");
    assert_eq!(page["offline"], true);
    assert_eq!(page["context"]["artworkUrl"], "https://img.invalid/off.png");
    assert!(page["context"]["starred"].is_null());
    assert_eq!(ids(&page["topSongs"]), ["yt:off1"]);
    assert_eq!(
        ids(&parse(&core.artist_songs("ytartist:UCoff".into()).unwrap())),
        ["yt:off1"]
    );
    let collection = parse(
        &core
            .open_collection("artists".into(), "ytartist:UCoff".into())
            .unwrap(),
    );
    assert_eq!(collection["kind"], "songs");
    assert_eq!(collection["offline"], true);
    assert_eq!(ids(&collection["rows"]), ["yt:off1"]);
    assert_eq!(
        core.setting("library.followedArtists".into(), None)
            .unwrap(),
        "null"
    );
}

#[test]
fn searched_artist_metadata_cache_stays_bounded() {
    let server = Server::new(|r| {
        let query = r.param("q").unwrap_or("").to_owned();
        (r.route() == "GET /api/fetch/search").then(|| {
            fetch(json!({
                "candidates":[],
                "albums":[],
                "artists":[{"browseId":format!("UC{query}"),"name":format!("Artist {query}")}],
                "searchOrder":[{"type":"artist","id":format!("UC{query}")}]
            }))
        })
    });
    let root = Root::new("artist-cache-bound");
    let core = root.core(&server.url);
    for index in 0..70 {
        core.browse("New music".into(), format!("q{index}"))
            .unwrap();
    }
    let cached = parse(&core.setting("search.remoteArtists".into(), None).unwrap());
    let ids: Vec<_> = cached
        .as_array()
        .unwrap()
        .iter()
        .map(|row| row["id"].as_str().unwrap())
        .collect();
    assert_eq!(ids.len(), 64);
    assert_eq!(ids[0], "ytartist:UCq69");
    assert_eq!(ids[63], "ytartist:UCq6");
}
