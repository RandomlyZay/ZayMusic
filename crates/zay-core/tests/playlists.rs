use serde_json::{json, Value};
use std::{
    io::{BufRead, BufReader, Read, Write},
    net::TcpListener,
    sync::Arc,
};
use zay_core::NativeCore;
struct Call {
    method: &'static str,
    path: &'static str,
    body: Value,
    response: Value,
}
fn fixture(
    calls: Vec<Call>,
) -> (
    Arc<NativeCore>,
    std::path::PathBuf,
    std::thread::JoinHandle<()>,
) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let dir = std::env::temp_dir().join(format!("zay-playlists-{}", rand::random::<u64>()));
    let core = NativeCore::new(
        format!("http://{}", listener.local_addr().unwrap()),
        dir.to_string_lossy().into(),
    )
    .unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    let handle = std::thread::spawn(move || {
        for call in calls {
            let (mut stream, _) = listener.accept().unwrap();
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            let mut first = String::new();
            reader.read_line(&mut first).unwrap();
            let parts: Vec<_> = first.split_whitespace().collect();
            assert_eq!(parts[0], call.method);
            assert_eq!(parts[1], call.path);
            let mut length = 0;
            let mut content_type = String::new();
            let mut request_origin = String::new();
            loop {
                let mut line = String::new();
                reader.read_line(&mut line).unwrap();
                if line == "\r\n" {
                    break;
                }
                let lower = line.to_lowercase();
                if let Some(v) = lower.strip_prefix("content-length:") {
                    length = v.trim().parse().unwrap();
                }
                if let Some(v) = lower.strip_prefix("origin:") {
                    request_origin = v.trim().to_owned();
                }
                if let Some(v) = lower.strip_prefix("content-type:") {
                    content_type = v.trim().to_owned();
                }
            }
            let mut body = vec![0; length];
            reader.read_exact(&mut body).unwrap();
            if call.method == "POST" && call.path.starts_with("/rest/") {
                assert_eq!(content_type, "application/x-www-form-urlencoded");
                assert_eq!(request_origin, origin);
                let mut actual = json!({});
                for (k, v) in url::form_urlencoded::parse(&body) {
                    if actual[&*k].is_null() {
                        actual[&*k] = json!([]);
                    }
                    actual[&*k].as_array_mut().unwrap().push(json!(v));
                }
                assert_eq!(actual, call.body);
            } else if !body.is_empty() {
                assert_eq!(serde_json::from_slice::<Value>(&body).unwrap(), call.body);
            }
            let body = if call.path.starts_with("/rest/") {
                json!({"subsonic-response":{"status":"ok"}})
                    .as_object()
                    .map(|_| {
                        let mut v = call.response.clone();
                        v["status"] = json!("ok");
                        json!({"subsonic-response":v})
                    })
                    .unwrap()
            } else {
                call.response
            };
            let text = body.to_string();
            write!(stream,"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{text}",text.len()).unwrap();
        }
    });
    (core, dir, handle)
}
fn current() -> Value {
    json!({"playlist":{"id":"pl","name":"Fixture","entry":[{"id":"a","title":"A"},{"id":"b","title":"B"},{"id":"c","title":"C"}]}})
}
#[test]
fn create_preserves_repeated_song_ids_in_a_form_body() {
    let (core, dir, server) = fixture(vec![Call {
        method: "POST",
        path: "/rest/createPlaylist",
        body: json!({"name":["Fixture"],"songId":["a","b","c"]}),
        response: current(),
    }]);
    let v: Value = serde_json::from_str(
        &core
            .playlist_command(
                json!({"op":"create","name":" Fixture ","songIds":["a","b","c"]}).to_string(),
            )
            .unwrap(),
    )
    .unwrap();
    assert_eq!(v["playlist"]["id"], "pl");
    server.join().unwrap();
    drop(core);
    std::fs::remove_dir_all(dir).unwrap();
}
#[test]
fn reorder_rewrites_in_place_and_keeps_the_playlist_id() {
    let (core, dir, server) = fixture(vec![
        Call {
            method: "GET",
            path: "/rest/getPlaylist?id=pl",
            body: json!({}),
            response: current(),
        },
        Call {
            method: "POST",
            path: "/rest/createPlaylist",
            body: json!({"playlistId":["pl"],"songId":["c","a","b"]}),
            response: current(),
        },
    ]);
    core.playlist_command(json!({"op":"move","id":"pl","from":2,"to":0,"songId":"c"}).to_string())
        .unwrap();
    server.join().unwrap();
    drop(core);
    std::fs::remove_dir_all(dir).unwrap();
}
#[test]
fn stale_row_cannot_remove_a_different_recording() {
    let (core, dir, server) = fixture(vec![Call {
        method: "GET",
        path: "/rest/getPlaylist?id=pl",
        body: json!({}),
        response: current(),
    }]);
    assert!(core
        .playlist_command(json!({"op":"remove","id":"pl","index":1,"songId":"c"}).to_string())
        .is_err());
    server.join().unwrap();
    drop(core);
    std::fs::remove_dir_all(dir).unwrap();
}
#[test]
fn removal_uses_the_exact_playlist_index() {
    let (core, dir, server) = fixture(vec![
        Call {
            method: "GET",
            path: "/rest/getPlaylist?id=pl",
            body: json!({}),
            response: current(),
        },
        Call {
            method: "POST",
            path: "/rest/updatePlaylist",
            body: json!({"playlistId":["pl"],"songIndexToRemove":["1"]}),
            response: json!({}),
        },
    ]);
    core.playlist_command(json!({"op":"remove","id":"pl","index":1,"songId":"b"}).to_string())
        .unwrap();
    server.join().unwrap();
    drop(core);
    std::fs::remove_dir_all(dir).unwrap();
}
#[test]
fn adding_previews_queues_acquisition_into_the_selected_playlist() {
    let (core, dir, server) = fixture(vec![
        Call {
            method: "POST",
            path: "/api/fetch/jobs",
            body: json!({"videoId":"video","playlistIds":["pl"],"overrides":{"title":"Preview","artist":"Artist","album":"Album","track":2}}),
            response: json!({"job":{"id":"fake-job"}}),
        },
        Call {
            method: "POST",
            path: "/rest/updatePlaylist",
            body: json!({"playlistId":["pl"],"songIdToAdd":["a","b"]}),
            response: json!({}),
        },
    ]);
    let result:Value=serde_json::from_str(&core.playlist_command(json!({"op":"add","id":"pl","songs":[{"id":"yt:video","title":"Preview","artist":"Artist","album":"Album","track":2},{"id":"a","title":"A"},{"id":"b","title":"B"}]}).to_string()).unwrap()).unwrap();
    assert_eq!(result["queued"], 1);
    assert_eq!(result["added"], 2);
    server.join().unwrap();
    drop(core);
    std::fs::remove_dir_all(dir).unwrap();
}
#[test]
fn deleting_a_playlist_makes_no_import_cleanup_requests() {
    // Only the delete itself is queued: any import lookup/delete the old
    // cleanup made would have no fixture exchange to answer it.
    let (core, dir, server) = fixture(vec![Call {
        method: "POST",
        path: "/rest/deletePlaylist",
        body: json!({"id":["pl"]}),
        response: json!({}),
    }]);
    core.playlist_command(json!({"op":"delete","id":"pl"}).to_string())
        .unwrap();
    server.join().unwrap();
    drop(core);
    std::fs::remove_dir_all(dir).unwrap();
}
#[test]
fn rename_invalidates_cached_playlist_listing() {
    let (core, dir, server) = fixture(vec![
        Call {
            method: "GET",
            path: "/rest/getPlaylists",
            body: json!({}),
            response: json!({"playlists":{"playlist":[{"id":"pl","name":"Old"}]}}),
        },
        Call {
            method: "POST",
            path: "/rest/updatePlaylist",
            body: json!({"playlistId":["pl"],"name":["New"]}),
            response: json!({}),
        },
    ]);
    core.browse("Playlists".into(), "".into()).unwrap();
    core.playlist_command(json!({"op":"rename","id":"pl","name":"New"}).to_string())
        .unwrap();
    server.join().unwrap();
    assert!(core.browse("Playlists".into(), "".into()).is_err());
    drop(core);
    std::fs::remove_dir_all(dir).unwrap();
}
#[test]
fn label_add_dedupes_into_one_label_post_without_a_preread() {
    // No getPlaylist exchange is queued: any pre-read would consume (and
    // mismatch) the first fixture call. The second identical call proves
    // idempotence is reported from the server count, not the request size.
    let (core, dir, server) = fixture(vec![
        Call {
            method: "POST",
            path: "/api/fetch/library/label",
            body: json!({"op":"addMissing","id":"pl","songIds":["a","b","d"]}),
            response: json!({"added":2}),
        },
        Call {
            method: "POST",
            path: "/api/fetch/library/label",
            body: json!({"op":"addMissing","id":"pl","songIds":["a","b","d"]}),
            response: json!({"added":0}),
        },
    ]);
    let songs = || json!([{"id": "a"}, {"id": "b"}, {"id": "a"}, {"id": "d"}]);
    let first: Value = serde_json::from_str(
        &core
            .playlist_command(json!({"op": "labelAdd", "id": "pl", "songs": songs()}).to_string())
            .unwrap(),
    )
    .unwrap();
    assert_eq!(first, json!({"added": 2, "queued": 0}));
    let second: Value = serde_json::from_str(
        &core
            .playlist_command(json!({"op": "labelAdd", "id": "pl", "songs": songs()}).to_string())
            .unwrap(),
    )
    .unwrap();
    assert_eq!(second, json!({"added": 0, "queued": 0}));
    server.join().unwrap();
    drop(core);
    std::fs::remove_dir_all(dir).unwrap();
}
#[test]
fn label_add_preview_only_queues_one_job_and_no_library_request() {
    // A duplicated preview dedupes to one job (first metadata wins, and the
    // single deduped song keeps singleSave). No library/label exchange is
    // queued, so any library work would have nothing to answer it.
    let (core, dir, server) = fixture(vec![Call {
        method: "POST",
        path: "/api/fetch/jobs",
        body: json!({"videoId":"video","playlistIds":["pl"],"overrides":{"title":"Preview","artist":"Artist","album":"Album","track":2},"singleSave":true}),
        response: json!({"job":{"id":"fake-job"}}),
    }]);
    let result: Value = serde_json::from_str(
        &core
            .playlist_command(
                json!({"op":"labelAdd","id":"pl","songs":[{"id":"yt:video","title":"Preview","artist":"Artist","album":"Album","track":2},{"id":"yt:video","title":"Other"}]})
                    .to_string(),
            )
            .unwrap(),
    )
    .unwrap();
    assert_eq!(result, json!({"added": 0, "queued": 1}));
    server.join().unwrap();
    drop(core);
    std::fs::remove_dir_all(dir).unwrap();
}
#[test]
fn label_add_mixed_sends_one_post_including_all_previews() {
    let (core, dir, server) = fixture(vec![Call {
        method: "POST",
        path: "/api/fetch/library/label",
        body: json!({"op":"addMissing","id":"pl","songIds":["a","b"],"jobs":[
            {"videoId":"video001","playlistIds":["pl"],"overrides":{"title":"Preview","artist":"Artist"}},
            {"videoId":"video002","playlistIds":["pl"],"overrides":{"album":"Record","track":2}}
        ]}),
        response: json!({"added": 2, "queued": 2}),
    }]);
    let result: Value = serde_json::from_str(
        &core
            .playlist_command(
                json!({"op":"labelAdd","id":"pl","songs":[{"id":"yt:video001","title":"Preview","artist":"Artist"},{"id":"a"},{"id":"b"},{"id":"a"},{"id":"yt:video002","album":"Record","track":2}]})
                    .to_string(),
            )
            .unwrap(),
    )
    .unwrap();
    assert_eq!(result, json!({"added": 2, "queued": 2}));
    server.join().unwrap();
    drop(core);
    std::fs::remove_dir_all(dir).unwrap();
}
#[test]
fn label_remove_dedupes_into_one_detach_post_and_persists_removed_ids() {
    let (core, dir, server) = fixture(vec![Call {
        method: "POST",
        path: "/api/fetch/library/detach",
        body: json!({"op":"removeSongs","id":"pl","songIds":["b","a"]}),
        response: json!({"removed":[{"songId":"b","index":1},{"songId":"a","index":0}],"removedIds":["b","a"]}),
    }]);
    let result: Value = serde_json::from_str(
        &core
            .playlist_command(
                json!({"op":"labelRemove","id":"pl","songIds":["b","a","b"]}).to_string(),
            )
            .unwrap(),
    )
    .unwrap();
    assert_eq!(
        result,
        json!({"removed":[{"songId":"b","index":1},{"songId":"a","index":0}],"removedIds":["b","a"]})
    );
    server.join().unwrap();
    let persisted: Value =
        serde_json::from_str(&core.setting("library.removed".into(), None).unwrap()).unwrap();
    let persisted: Vec<&str> = persisted
        .as_array()
        .unwrap()
        .iter()
        .map(|id| id.as_str().unwrap())
        .collect();
    assert_eq!(persisted.len(), 2);
    assert!(persisted.contains(&"a") && persisted.contains(&"b"));
    drop(core);
    std::fs::remove_dir_all(dir).unwrap();
}
#[test]
fn label_ops_validate_ids_before_any_request() {
    let (core, dir, server) = fixture(vec![]);
    for command in [
        json!({"op":"labelAdd","id":"","songs":[{"id":"a"}]}),
        json!({"op":"labelAdd","id":"pl"}),
        json!({"op":"labelAdd","id":"pl","songs":[{"id":""}]}),
        json!({"op":"labelAdd","id":"pl","songs":[{"title":"No id"}]}),
        // Validation precedes queueing: the valid preview must not be queued
        // before the invalid song behind it is rejected.
        json!({"op":"labelAdd","id":"pl","songs":[{"id":"yt:video"},{"id":""}]}),
        json!({"op":"labelRemove","id":"","songIds":["a"]}),
        json!({"op":"labelRemove","id":"pl"}),
        json!({"op":"labelRemove","id":"pl","songIds":["a",""]}),
        json!({"op":"labelRemove","id":"pl","songIds":["a",1]}),
    ] {
        assert!(
            core.playlist_command(command.to_string()).is_err(),
            "{command}"
        );
    }
    // Empty selections are legacy-shaped no-ops with no round trip.
    let added: Value = serde_json::from_str(
        &core
            .playlist_command(json!({"op":"labelAdd","id":"pl","songs":[]}).to_string())
            .unwrap(),
    )
    .unwrap();
    assert_eq!(added, json!({"added": 0, "queued": 0}));
    let removed: Value = serde_json::from_str(
        &core
            .playlist_command(json!({"op":"labelRemove","id":"pl","songIds":[]}).to_string())
            .unwrap(),
    )
    .unwrap();
    assert_eq!(removed, json!({"removed": [], "removedIds": []}));
    server.join().unwrap();
    drop(core);
    std::fs::remove_dir_all(dir).unwrap();
}
#[test]
fn label_add_rejects_a_response_without_an_added_count() {
    let (core, dir, server) = fixture(vec![Call {
        method: "POST",
        path: "/api/fetch/library/label",
        body: json!({"op":"addMissing","id":"pl","songIds":["a"]}),
        response: json!({"unexpected": true}),
    }]);
    assert!(core
        .playlist_command(json!({"op":"labelAdd","id":"pl","songs":[{"id":"a"}]}).to_string())
        .is_err());
    server.join().unwrap();
    drop(core);
    std::fs::remove_dir_all(dir).unwrap();
}
#[test]
fn label_remove_rejects_a_response_without_removed_positions() {
    let (core, dir, server) = fixture(vec![Call {
        method: "POST",
        path: "/api/fetch/library/detach",
        body: json!({"op":"removeSongs","id":"pl","songIds":["a"]}),
        response: json!({"removedIds":["a"]}),
    }]);
    assert!(core
        .playlist_command(json!({"op":"labelRemove","id":"pl","songIds":["a"]}).to_string())
        .is_err());
    server.join().unwrap();
    drop(core);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn failed_label_batch_remembers_each_target_and_retry_clears_attention() {
    let call = || Call {
        method: "POST",
        path: "/api/fetch/library/label",
        body: json!({"op":"addMissing","id":"pl","songIds":[],"jobs":[
            {"videoId":"video001","playlistIds":["earlier","pl"],"overrides":{"title":"First"}},
            {"videoId":"video002","playlistIds":["pl"],"overrides":{}}
        ]}),
        response: json!({"added":0,"queued":2}),
    };
    let (core, dir, server) = fixture(vec![
        Call {
            response: json!({"added":0}),
            ..call()
        },
        call(),
    ]);
    let first = "acquisition:queue:yt:video001".to_string();
    let second = "acquisition:queue:yt:video002".to_string();
    core.setting(
        first.clone(),
        Some(json!({"request":{"playlistIds":["earlier"]}}).to_string()),
    )
    .unwrap();
    let command = json!({"op":"labelAdd","id":"pl","songs":[{"id":"yt:video001","title":"First"},{"id":"yt:video002"}]}).to_string();
    assert!(core.playlist_command(command.clone()).is_err());
    for key in [&first, &second] {
        assert_ne!(core.setting(key.clone(), None).unwrap(), "null");
    }
    let result: Value = serde_json::from_str(&core.playlist_command(command).unwrap()).unwrap();
    assert_eq!(result, json!({"added":0,"queued":2}));
    for key in [first, second] {
        assert_eq!(core.setting(key, None).unwrap(), "null");
    }
    server.join().unwrap();
    drop(core);
    std::fs::remove_dir_all(dir).unwrap();
}
