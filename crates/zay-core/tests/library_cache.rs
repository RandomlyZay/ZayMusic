mod common;
use common::{fetch, ids, parse, rest, Root, Server};
use rusqlite::Connection;
use serde_json::{json, Value};

fn library_server() -> Server {
    Server::new(|r| match r.route().as_str() {
        "GET /rest/star" | "GET /rest/unstar" => Some(rest(json!({}))),
        "POST /api/fetch/library/followed-artists"
        | "POST /api/fetch/library/followed-artists/unfollow" => {
            Some(fetch(json!({"artists": []})))
        }
        _ if r.method == "DELETE" && r.path.starts_with("/api/fetch/music/") => {
            Some(fetch(json!({"ok": true})))
        }
        _ if r.method == "POST"
            && r.path.starts_with("/api/fetch/music/")
            && r.path.ends_with("/tags") =>
        {
            Some(fetch(json!({"ok": true})))
        }
        _ => None,
    })
}

fn install_log(root: &Root) {
    let db = Connection::open(root.0.join("catalog.sqlite")).unwrap();
    db.execute_batch(
        r#"
        CREATE TABLE cache_write_log(seq INTEGER PRIMARY KEY AUTOINCREMENT, kind TEXT NOT NULL, key TEXT NOT NULL);
        CREATE TRIGGER log_kv_insert AFTER INSERT ON kv BEGIN
            INSERT INTO cache_write_log(kind,key) VALUES('kv-insert', NEW.key);
        END;
        CREATE TRIGGER log_kv_update AFTER UPDATE ON kv BEGIN
            INSERT INTO cache_write_log(kind,key) VALUES('kv-update', NEW.key);
        END;
        CREATE TRIGGER log_kv_delete AFTER DELETE ON kv BEGIN
            INSERT INTO cache_write_log(kind,key) VALUES('kv-delete', OLD.key);
        END;
        CREATE TRIGGER log_recent_update AFTER UPDATE ON recent_songs BEGIN
            INSERT INTO cache_write_log(kind,key) VALUES('recent-update', NEW.id);
        END;
        CREATE TRIGGER log_download_update AFTER UPDATE ON downloads BEGIN
            INSERT INTO cache_write_log(kind,key) VALUES('download-update', NEW.id);
        END;
        "#,
    )
    .unwrap();
}

fn log(root: &Root) -> Vec<(String, String)> {
    let db = Connection::open(root.0.join("catalog.sqlite")).unwrap();
    let mut stmt = db
        .prepare("SELECT kind,key FROM cache_write_log ORDER BY seq")
        .unwrap();
    stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
        .unwrap()
        .map(Result::unwrap)
        .collect()
}

fn clear_log(root: &Root) {
    let db = Connection::open(root.0.join("catalog.sqlite")).unwrap();
    db.execute("DELETE FROM cache_write_log", []).unwrap();
}

fn cache_writes(root: &Root) -> Vec<(String, String)> {
    log(root)
        .into_iter()
        .filter(|(kind, key)| {
            kind.starts_with("kv-")
                && (key.starts_with("browse:")
                    || key.starts_with("collection:")
                    || key.starts_with("artistSongs:"))
        })
        .collect()
}

fn write(core: &zay_core::NativeCore, key: &str, value: &Value) {
    core.setting(key.into(), Some(value.to_string())).unwrap();
}

fn read(core: &zay_core::NativeCore, key: &str) -> Value {
    parse(&core.setting(key.into(), None).unwrap())
}

#[test]
fn saves_and_deletes_leave_unrelated_cache_pages_untouched() {
    let server = library_server();
    let root = Root::new("cache-unrelated");
    let core = root.core(&server.url);
    let target = "target-song";
    let search_key = format!("browse:{}", json!(["New music", "quiet"]));
    let album_key = format!("collection:{}", json!(["albums", "other-album"]));
    let playlist_key = format!("collection:{}", json!(["playlists", "other-pl"]));
    let artist_songs_key = "artistSongs:other-artist".to_owned();
    let rows: Vec<Value> = (0..200)
        .map(|i| json!({"id": format!("other-{i}"), "title": format!("Other {i}")}))
        .collect();
    // The shelf title deliberately mentions the target string: it is a false
    // positive candidate and still must not be rewritten.
    let search = json!({
        "title": "New music",
        "kind": "songs",
        "rows": rows,
        "extra": {
            "sections": [{"title": "Results", "start": 0, "count": 200}],
            "shelves": [{"id": "top", "kind": "songs", "items": [{"id": "other-shelf", "title": target}]}]
        },
        "offline": false
    });
    let album = json!({
        "title": "Other Album",
        "kind": "songs",
        "rows": [{"id": "other-a", "title": "Other A"}],
        "context": {"id": "other-album", "name": "Other Album"},
        "extra": {"sections": [{"title": "Tracks", "start": 0, "count": 1}]},
        "offline": false
    });
    let playlist = json!({
        "title": "Other Playlist",
        "kind": "songs",
        "rows": [{"id": "other-p", "title": "Other P"}],
        "context": {"id": "other-pl", "name": "Other Playlist"},
        "extra": {"sections": [{"title": "Tracks", "start": 0, "count": 1}]},
        "offline": false
    });
    let artist_songs = json!([{"id": "other-s", "title": "Other S"}]);
    write(&core, &search_key, &search);
    write(&core, &album_key, &album);
    write(&core, &playlist_key, &playlist);
    write(&core, &artist_songs_key, &artist_songs);
    install_log(&root);

    for (label, command) in [
        (
            "save song",
            json!({"op": "save", "kind": "songs", "item": {"id": target, "title": "Target"}}),
        ),
        (
            "edit song",
            json!({"op": "editTags", "item": {"id": target}, "edits": {"title": "Edited"}}),
        ),
        (
            "delete song",
            json!({"op": "deleteSong", "item": {"id": target}}),
        ),
        (
            "unsave song",
            json!({"op": "unsave", "kind": "songs", "item": {"id": target}}),
        ),
        (
            "save album",
            json!({"op": "save", "kind": "albums", "item": {"id": "other-target-album"}}),
        ),
        (
            "unsave artist",
            json!({"op": "unsave", "kind": "artists", "item": {"id": "other-target-artist"}}),
        ),
    ] {
        clear_log(&root);
        core.library_command(command.to_string()).unwrap();
        assert_eq!(
            cache_writes(&root),
            [],
            "{label} must not write unrelated cache pages"
        );
    }
    assert_eq!(read(&core, &search_key), search);
    assert_eq!(read(&core, &album_key), album);
    assert_eq!(read(&core, &playlist_key), playlist);
    assert_eq!(read(&core, &artist_songs_key), artist_songs);
}

#[test]
fn owned_lists_insert_and_follow_contexts_update_across_escaped_ids() {
    let server = library_server();
    let root = Root::new("cache-owned");
    let core = root.core(&server.url);
    let song = r#"song "q" \\ %_ & b"#;
    let album = r#"album "q" \\ %_ & b"#;
    let artist = r#"artist "q" \\ %_ & b"#;
    let liked_key = format!("browse:{}", json!(["Liked Songs", ""]));
    let albums_key = format!("browse:{}", json!(["Albums", ""]));
    let artists_key = format!("browse:{}", json!(["Artists", ""]));
    let album_page_key = format!("collection:{}", json!(["albums", album]));
    let artist_page_key = format!("collection:{}", json!(["artistPage", artist]));
    write(
        &core,
        &liked_key,
        &json!({"title": "Liked Songs", "kind": "songs", "rows": [{"id": "keep-liked"}]}),
    );
    write(
        &core,
        &albums_key,
        &json!({"title": "Albums", "kind": "albums", "rows": [{"id": "keep-album"}]}),
    );
    write(
        &core,
        &artists_key,
        &json!({"title": "Artists", "kind": "artists", "rows": [{"id": "keep-artist"}]}),
    );
    write(
        &core,
        &album_page_key,
        &json!({
            "title": "Album Fixture",
            "kind": "songs",
            "rows": [],
            "context": {"id": album, "name": "Album Fixture", "starred": null},
            "offline": false
        }),
    );
    write(
        &core,
        &artist_page_key,
        &json!({
            "title": "Artist Fixture",
            "kind": "artists",
            "topSongs": [],
            "context": {"id": artist, "name": "Artist Fixture", "starred": null},
            "offline": false
        }),
    );
    install_log(&root);

    core.library_command(
        json!({"op": "save", "kind": "songs", "item": {"id": song, "title": "Saved Song"}})
            .to_string(),
    )
    .unwrap();
    let liked = read(&core, &liked_key);
    assert_eq!(ids(&liked["rows"]), [song, "keep-liked"]);
    assert_eq!(liked["rows"][0]["title"], "Saved Song");
    assert!(liked["rows"][0]["starred"].is_string());
    assert_eq!(
        cache_writes(&root),
        [("kv-update".into(), liked_key.clone())]
    );

    clear_log(&root);
    core.library_command(
        json!({"op": "save", "kind": "albums", "item": {"id": album, "title": "Saved Album"}})
            .to_string(),
    )
    .unwrap();
    let list = read(&core, &albums_key);
    assert_eq!(ids(&list["rows"]), [album, "keep-album"]);
    assert!(list["rows"][0]["starred"].is_string());
    let page = read(&core, &album_page_key);
    assert_eq!(page["context"]["id"], album);
    assert!(page["context"]["starred"].is_string());
    let writes = cache_writes(&root);
    assert!(writes.contains(&("kv-update".into(), albums_key.clone())));
    assert!(writes.contains(&("kv-update".into(), album_page_key.clone())));
    assert!(writes.iter().all(|(_, key)| key != &liked_key));

    clear_log(&root);
    core.library_command(
        json!({"op": "save", "kind": "artists", "item": {"id": artist, "name": "Saved Artist"}})
            .to_string(),
    )
    .unwrap();
    let list = read(&core, &artists_key);
    assert_eq!(ids(&list["rows"]), [artist, "keep-artist"]);
    assert!(list["rows"][0]["starred"].is_string());
    let page = read(&core, &artist_page_key);
    assert!(page["context"]["starred"].is_string());
    let writes = cache_writes(&root);
    assert!(writes.contains(&("kv-update".into(), artists_key.clone())));
    assert!(writes.contains(&("kv-update".into(), artist_page_key.clone())));
}

#[test]
fn edits_and_deletes_update_only_affected_cache_entries() {
    let server = library_server();
    let root = Root::new("cache-affected");
    let core = root.core(&server.url);
    let id = r#"song "q" \\ %_ & b"#;
    let album_key = format!("collection:{}", json!(["albums", "alb1"]));
    let artist_songs_key = "artistSongs:art1".to_owned();
    let home_key = format!("browse:{}", json!(["Home", ""]));
    let other_home_key = format!("browse:{}", json!(["Home", "other"]));
    let context_key = format!("browse:{}", json!(["Recent Collections", ""]));
    let liked_key = format!("browse:{}", json!(["Liked Songs", ""]));
    write(
        &core,
        &album_key,
        &json!({
            "title": "Album Fixture",
            "kind": "songs",
            "rows": [{"id": id, "title": "Old", "track": 3}, {"id": "keep", "title": "Keep"}],
            "context": {"id": "alb1", "name": "Album Fixture"},
            "extra": {
                "sections": [{"title": "Tracks", "start": 0, "count": 2}],
                "shelves": [{"id": "top", "kind": "songs", "items": [{"id": id, "title": "Old"}]}]
            },
            "offline": false
        }),
    );
    write(
        &core,
        &artist_songs_key,
        &json!([{"id": id, "title": "Old"}, {"id": "keep", "title": "Keep"}]),
    );
    write(
        &core,
        &home_key,
        &json!({
            "title": "Home",
            "kind": "songs",
            "rows": [{"id": id, "title": "Old"}, {"id": "keep", "title": "Keep"}],
            "topSongs": [{"id": id, "title": "Old"}, {"id": "keep-top", "title": "Keep Top"}],
            "extra": {
                "sections": [{"title": "Top songs", "start": 0, "count": 1}],
                "shelves": [
                    {"id": "songs", "kind": "songs", "items": [{"id": id, "title": "Old"}, {"id": "keep", "title": "Keep"}]},
                    {"id": "albums", "kind": "albums", "items": [{"id": id, "title": "Album Shelf"}]}
                ]
            },
            "offline": false
        }),
    );
    let other_home = json!({
        "title": "Home",
        "kind": "songs",
        "rows": [{"id": "other"}],
        "extra": {"sections": [{"title": "Other", "start": 0, "count": 1}]},
        "offline": false
    });
    write(&core, &other_home_key, &other_home);
    write(
        &core,
        &context_key,
        &json!({
            "title": "Recent Collections",
            "kind": "contexts",
            "rows": [],
            "context": {"id": id, "name": "Context", "title": "Old"},
            "extra": {"sections": [{"title": "Keep", "start": 0, "count": 0}]},
            "offline": false
        }),
    );
    write(
        &core,
        &liked_key,
        &json!({
            "title": "Liked Songs",
            "kind": "songs",
            "rows": [{"id": id, "title": "Old"}, {"id": "keep"}],
            "extra": {"sections": [{"title": "Liked", "start": 0, "count": 2}]}
        }),
    );
    root.played(&[(id, 10)]);
    core.queue_download(json!({"id": id, "title": "Old Download", "suffix": "wav"}).to_string())
        .unwrap();
    install_log(&root);

    core.library_command(
        json!({"op": "editTags", "item": {"id": id}, "edits": {"title": "Edited", "track": null}})
            .to_string(),
    )
    .unwrap();
    let album = read(&core, &album_key);
    assert_eq!(album["rows"][0]["title"], "Edited");
    assert_eq!(album["rows"][0]["track"], Value::Null);
    assert_eq!(album["rows"][1]["title"], "Keep");
    assert_eq!(album["extra"]["shelves"][0]["items"][0]["title"], "Edited");
    assert_eq!(album["extra"]["sections"][0]["title"], "Tracks");
    let songs = read(&core, &artist_songs_key);
    assert_eq!(songs[0]["title"], "Edited");
    assert_eq!(songs[1]["title"], "Keep");
    let home = read(&core, &home_key);
    assert_eq!(home["rows"][0]["title"], "Edited");
    assert_eq!(home["rows"][1]["title"], "Keep");
    assert_eq!(home["topSongs"][0]["title"], "Edited");
    assert_eq!(home["topSongs"][1]["title"], "Keep Top");
    assert_eq!(home["extra"]["shelves"][0]["items"][0]["title"], "Edited");
    assert_eq!(
        home["extra"]["shelves"][1]["items"][0]["title"],
        "Album Shelf"
    );
    assert_eq!(home["extra"]["sections"][0]["title"], "Top songs");
    let context = read(&core, &context_key);
    assert_eq!(context["context"]["title"], "Edited");
    assert_eq!(context["extra"]["sections"][0]["title"], "Keep");
    let liked = read(&core, &liked_key);
    assert_eq!(liked["rows"][0]["title"], "Edited");
    assert_eq!(read(&core, &other_home_key), other_home);
    let recent = parse(&core.recent_songs().unwrap());
    assert_eq!(recent[0]["title"], "Edited");
    assert_eq!(recent[0]["track"], Value::Null);
    let downloads = parse(&core.downloads().unwrap());
    assert_eq!(downloads[0]["song"]["title"], "Edited");
    assert_eq!(downloads[0]["song"]["track"], Value::Null);
    let writes = cache_writes(&root);
    assert!(writes.iter().all(|(_, key)| key != &other_home_key));
    let all = log(&root);
    assert!(all.contains(&("recent-update".into(), id.into())));
    assert!(all.contains(&("download-update".into(), id.into())));

    clear_log(&root);
    core.library_command(json!({"op": "deleteSong", "item": {"id": id}}).to_string())
        .unwrap();
    let album = read(&core, &album_key);
    assert_eq!(ids(&album["rows"]), ["keep"]);
    assert!(album["extra"]["shelves"][0]["items"]
        .as_array()
        .unwrap()
        .is_empty());
    assert_eq!(album["extra"]["sections"], json!([]));
    assert_eq!(ids(&read(&core, &artist_songs_key)), ["keep"]);
    let home = read(&core, &home_key);
    assert_eq!(ids(&home["rows"]), ["keep"]);
    assert_eq!(ids(&home["topSongs"]), ["keep-top"]);

    // The songs shelf lost the deleted row; the album shelf and unrelated
    // pages keep their contents and sections.
    assert_eq!(ids(&home["extra"]["shelves"][0]["items"]), ["keep"]);
    assert_eq!(ids(&home["extra"]["shelves"][1]["items"]), [id]);
    assert_eq!(home["extra"]["sections"], json!([]));
    assert_eq!(read(&core, &context_key)["extra"]["sections"], json!([]));
    assert_eq!(ids(&read(&core, &liked_key)["rows"]), ["keep"]);
    assert_eq!(read(&core, &other_home_key), other_home);
    let writes = cache_writes(&root);
    assert!(writes.iter().all(|(_, key)| key != &other_home_key));
    assert!(parse(&core.recent_songs().unwrap())
        .as_array()
        .unwrap()
        .is_empty());
}

#[test]
fn remote_artist_unfollow_removes_only_matching_library_rows() {
    let server = library_server();
    let root = Root::new("cache-follow");
    let core = root.core(&server.url);
    let remote = "ytartist:UCescaped";
    let library_key = format!("browse:{}", json!(["Library", ""]));
    let other_library_key = format!("browse:{}", json!(["Library", "other"]));
    let search_key = format!("browse:{}", json!(["New music", "Find"]));
    let artists_key = format!("browse:{}", json!(["Artists", ""]));
    let library = json!({
        "title": "Library",
        "kind": "library",
        "rows": [{"id": remote, "name": "Remote"}, {"id": "keep"}],
        "context": {"id": remote, "name": "Remote", "starred": "2026-01-01T00:00:00Z"},
        "extra": {"sections": [{"title": "Artists", "start": 0, "count": 1}]},
        "offline": false
    });
    let other_library = json!({
        "title": "Library",
        "kind": "library",
        "rows": [{"id": "keep"}],
        "extra": {"sections": [{"title": "Other", "start": 0, "count": 1}]},
        "offline": false
    });
    write(&core, &library_key, &library);
    write(&core, &other_library_key, &other_library);
    write(
        &core,
        &search_key,
        &json!({
            "title": "New music",
            "kind": "songs",
            "rows": [{"id": remote, "name": "Remote", "starred": "2026-01-01T00:00:00Z"}],
            "extra": {"sections": [{"title": "Artists", "start": 0, "count": 1}]},
            "offline": false
        }),
    );
    write(
        &core,
        &artists_key,
        &json!({
            "title": "Artists",
            "kind": "artists",
            "rows": [{"id": remote, "name": "Remote"}, {"id": "keep"}]
        }),
    );
    install_log(&root);
    core.library_command(
        json!({"op": "unsave", "kind": "artists", "item": {"id": remote, "name": "Remote"}})
            .to_string(),
    )
    .unwrap();
    let library = read(&core, &library_key);
    assert_eq!(ids(&library["rows"]), ["keep"]);
    assert_eq!(library["context"]["starred"], Value::Null);
    assert_eq!(library["extra"]["sections"][0]["title"], "Artists");
    assert_eq!(read(&core, &other_library_key), other_library);
    let search = read(&core, &search_key);
    assert_eq!(ids(&search["rows"]), [remote]);
    assert_eq!(search["rows"][0]["starred"], Value::Null);
    assert_eq!(ids(&read(&core, &artists_key)["rows"]), ["keep"]);
    // Unrelated Library cache stays unwritten; only pages mentioning the ID
    // (plus the owned Artists list) change.
    let writes = cache_writes(&root);
    assert!(writes.iter().all(|(_, key)| key != &other_library_key));
    assert!(writes.contains(&("kv-update".into(), library_key)));
    assert!(writes.contains(&("kv-update".into(), search_key)));
    assert!(writes.contains(&("kv-update".into(), artists_key)));
}

#[test]
fn follow_reply_reconciles_other_devices_and_inserts_browsable_offline_rows() {
    let server = Server::new(|r| match r.route().as_str() {
        "POST /api/fetch/library/followed-artists" => Some(fetch(json!({"artists":[
            {"id":"ytartist:UCB","name":" Other device "},
            {"id":"ytartist:UCB","name":"duplicate"},
            {"id":"invalid","name":"bad id"},
            {"id":"ytartist:UCC","name":"New artist","artworkUrl":"portrait"}
        ]}))),
        "POST /api/fetch/library/followed-artists/unfollow" => Some(fetch(json!({"artists":[
            {"id":"ytartist:UCB","name":"Other device"},
            {"id":"ytartist:UCD","name":"Newest"}
        ]}))),
        _ => None,
    });
    let root = Root::new("offline-follow-list");
    let core = root.core(&server.url);
    core.cache_library(
        json!({"labels":[], "albums":[], "songs":[], "removed":[],
            "artists":[{"id":"ytartist:UCA","name":"Old follow"},{"id":"local","name":"Local"}]
        })
        .to_string(),
    )
    .unwrap();
    let main = format!("browse:{}", json!(["Library", ""]));
    let filtered = format!(
        "browse:{}",
        json!(["Library", json!({"filter":"albums"}).to_string()])
    );
    let artists = format!("browse:{}", json!(["Artists", ""]));
    let playlist = format!("collection:{}", json!(["playlists", "fake"]));
    let empty = json!({"title":"Library","kind":"library","rows":[]});
    write(&core, &filtered, &empty);
    write(
        &core,
        &artists,
        &json!({"title":"Artists","rows":[{"id":"local"}]}),
    );
    write(
        &core,
        &playlist,
        &json!({"title":"Artists","kind":"songs","rows":[]}),
    );
    for (op, other) in [("save", "ytartist:UCC"), ("unsave", "ytartist:UCD")] {
        core.library_command(
            json!({"op":op,"kind":"artists","item":{"id":"ytartist:UCC","name":"New artist"}})
                .to_string(),
        )
        .unwrap();
        let saved = read(&core, "library.followedArtists");
        assert_eq!(ids(&saved), ["ytartist:UCB", other]);
        assert_eq!(saved[0]["name"], "Other device");
        let rows = &read(&core, &main)["rows"];
        assert_eq!(ids(rows), ["liked", "local", "ytartist:UCB", other]);
        assert_eq!(rows[3]["browseKind"], "artists");
        assert_eq!(rows[3]["remote"], true);
        assert_eq!(
            ids(&read(&core, &artists)["rows"]),
            ["local", "ytartist:UCB", other]
        );
        assert_eq!(read(&core, &filtered), empty);
        assert_eq!(read(&core, &playlist)["rows"], json!([]));
    }
    assert_eq!(server.routes().len(), 2);
}
