mod common;
use common::{ids, parse, rest, Root, Server};
use serde_json::{json, Value};

fn songs() -> Value {
    json!([{"id":"a","title":"A"},{"id":"b","title":"B"},{"id":"c","title":"C"}])
}

#[test]
fn saved_position_survives_restart_rejects_stale_reports_and_clears_on_next() {
    let root = Root::new("position");
    let core = root.core("http://127.0.0.1:9");
    let state = parse(&core.play_rows(songs().to_string(), 1, "{}".into()).unwrap());
    let epoch = state["playbackEpoch"].as_u64().unwrap();
    core.save_playback_position(epoch, "b".into(), 42.25)
        .unwrap();
    core.save_playback_position(epoch + 1, "b".into(), 99.)
        .unwrap();
    core.save_playback_position(epoch, "a".into(), 99.).unwrap();
    core.save_playback_position(epoch, "b".into(), f64::NAN)
        .unwrap();
    drop(core);
    let core = root.core("http://127.0.0.1:9");
    let state = parse(&core.queue_command("{}".into()).unwrap());
    assert_eq!(state["current"]["id"], "b");
    assert_eq!(state["resumePosition"], 42.25);
    let next = parse(
        &core
            .queue_command(json!({"op":"next"}).to_string())
            .unwrap(),
    );
    assert_eq!(next["current"]["id"], "c");
    assert_eq!(next["resumePosition"], 0.);
    core.save_playback_position(epoch, "b".into(), 15.).unwrap();
    assert_eq!(parse(&core.playback_position().unwrap()), Value::Null);
}

#[test]
fn previous_restarts_after_three_seconds_and_goes_back_at_the_boundary() {
    let root = Root::new("previous");
    let core = root.core("http://127.0.0.1:9");
    let start = parse(&core.play_rows(songs().to_string(), 1, "{}".into()).unwrap());
    core.save_playback_position(start["playbackEpoch"].as_u64().unwrap(), "b".into(), 20.)
        .unwrap();
    let restart = parse(
        &core
            .queue_command(json!({"op":"previous","position":3.01}).to_string())
            .unwrap(),
    );
    assert_eq!(restart["restart"], true);
    assert_eq!(restart["current"]["id"], "b");
    assert_eq!(restart["playbackEpoch"], start["playbackEpoch"]);
    assert_eq!(restart["resumePosition"], 0.);
    let previous = parse(
        &core
            .queue_command(json!({"op":"previous","position":3.0}).to_string())
            .unwrap(),
    );
    assert_eq!(previous["restart"], false);
    assert_eq!(previous["current"]["id"], "a");
}

#[test]
fn collection_play_and_track_taps_share_the_web_shuffle_rules() {
    let root = Root::new("play-policy");
    let core = root.core("http://127.0.0.1:9");
    for context in [
        json!({"kind":"liked","id":"liked"}),
        json!({"kind":"playlists","id":"p"}),
    ] {
        let state = parse(
            &core
                .play_collection(songs().to_string(), context.to_string())
                .unwrap(),
        );
        assert_eq!(state["state"]["shuffle"], true);
        assert_eq!(state["state"]["queue"].as_array().unwrap().len(), 3);
    }
    let tap = parse(&core.play_rows(songs().to_string(), 1, "{}".into()).unwrap());
    assert_eq!(tap["state"]["shuffle"], true);
    assert_eq!(tap["current"]["id"], "b");
    for kind in ["albums", "newAlbums"] {
        let album = parse(
            &core
                .play_collection(
                    songs().to_string(),
                    json!({"kind":kind,"id":"album"}).to_string(),
                )
                .unwrap(),
        );
        assert_eq!(album["state"]["shuffle"], false);
        assert_eq!(album["current"]["id"], "a");
    }
}

#[test]
fn library_filters_sort_and_text_use_the_same_shared_rows() {
    let server = Server::new(|r| match r.path.as_str() {
        "/rest/getStarred2" => Some(rest(
            json!({"starred2":{"song":[{"id":"s"}],"album":[{"id":"al","name":"Zulu","starred":"2026-01-01T00:00:00Z"}],"artist":[{"id":"ar","name":"Artist","starred":"2026-02-01T00:00:00Z"}]}}),
        )),
        "/rest/getPlaylists" => Some(rest(
            json!({"playlists":{"playlist":[{"id":"p","name":"Playlist","created":"2026-03-01T00:00:00Z"}]}}),
        )),
        _ => None,
    });
    let root = Root::new("library-policy");
    let core = root.core(&server.url);
    let added = parse(
        &core
            .browse("Library".into(), json!({"sort":"added"}).to_string())
            .unwrap(),
    );
    assert_eq!(ids(&added["rows"]), ["liked", "p", "ar", "al"]);
    core.record_context(json!({"kind":"albums","id":"al","name":"Zulu"}).to_string())
        .unwrap();
    let recent = parse(&core.browse("Library".into(), "{}".into()).unwrap());
    assert_eq!(ids(&recent["rows"]), ["liked", "al", "p", "ar"]);
    let filtered = parse(
        &core
            .browse(
                "Library".into(),
                json!({"filter":"albums","text":"zul"}).to_string(),
            )
            .unwrap(),
    );
    assert_eq!(ids(&filtered["rows"]), ["al"]);
}

#[test]
fn tag_edits_preserve_explicit_clears_and_update_queue_and_offline_pages() {
    let server = Server::new(|r| match r.path.as_str() {
        "/api/fetch/music/a/tags" => Some(common::fetch(json!({"ok":true}))),
        _ => None,
    });
    let root = Root::new("tag-cache");
    let core = root.core(&server.url);
    core.play_rows(songs().to_string(), 0, "{}".into()).unwrap();
    let key = format!("browse:{}", json!(["Liked Songs", ""]));
    core.setting(
        key.clone(),
        Some(
            json!({"title":"Liked Songs","rows":[{"id":"a","title":"Old","track":3,"year":2020}]})
                .to_string(),
        ),
    )
    .unwrap();
    core.library_command(
        json!({"op":"editTags","item":{"id":"a"},"edits":{"title":"New","track":null,"year":null}})
            .to_string(),
    )
    .unwrap();
    assert_eq!(
        server.take()[0].json(),
        json!({"title":"New","track":null,"year":null})
    );
    let queue = parse(&core.queue_command("{}".into()).unwrap());
    assert_eq!(queue["current"]["title"], "New");
    assert_eq!(queue["current"]["track"], Value::Null);
    let cached = parse(&core.setting(key, None).unwrap());
    assert_eq!(cached["rows"][0]["title"], "New");
    assert_eq!(cached["rows"][0]["year"], Value::Null);
}

#[test]
fn native_offline_downloads_require_library_songs_and_skip_mixed_preview_rows() {
    let root = Root::new("preview-download");
    let core = root.core("http://127.0.0.1:9");
    assert!(core
        .queue_download(json!({"id":"yt:video","title":"Preview"}).to_string())
        .is_err());
    let outcome = parse(
        &core
            .download_many(
                json!([
                    {"id":"album","browseKind":"albums"},
                    {"id":"yt:video","previewUrl":"https://example.invalid/audio"}
                ])
                .to_string(),
            )
            .unwrap(),
    );
    assert_eq!(
        outcome,
        json!({"completed":0,"failed":0,"cancelled":0,"pending":0})
    );
    assert_eq!(parse(&core.downloads().unwrap()), json!([]));
}

#[test]
fn search_keeps_explicit_queue_and_drops_unrelated_results() {
    let root = Root::new("search-requests");
    let core = root.core("http://127.0.0.1:9");
    core.play_rows(songs().to_string(), 0, "{}".into()).unwrap();
    core.queue_command(json!({"op":"playLast","songs":[{"id":"request"}]}).to_string())
        .unwrap();
    let state = parse(
        &core
            .play_search(json!({"id":"chosen"}).to_string())
            .unwrap(),
    );
    assert_eq!(state["current"]["id"], "chosen");
    assert_eq!(ids(&state["upcoming"]), ["request"]);
}

#[test]
fn sync_warms_label_order_and_likes_without_opening_them() {
    let root = Root::new("offline-sync");
    let core = root.core("http://127.0.0.1:9");
    let value = json!({"songs":[{"id":"a","starred":"2026-01-01","albumId":"album","track":2},{"id":"b","albumId":"album","track":1},{"id":"unindexed","albumId":"album","track":0,"discNumber":0}],
        "labels":[{"id":"label","name":"A label","songIds":["a","b"]}],"albums":[{"id":"album","name":"An album"}],"removed":["c"]});
    core.cache_library(value.to_string()).unwrap();
    let label = parse(
        &core
            .cached_collection("playlists".into(), "label".into())
            .unwrap(),
    );
    assert_eq!(ids(&label["rows"]), ["a", "b"]);
    assert_eq!(label["rows"][1]["playlistIndex"], 1);
    let album = parse(
        &core
            .cached_collection("albums".into(), "album".into())
            .unwrap(),
    );
    assert_eq!(ids(&album["rows"]), ["b", "a", "unindexed"]);
    let likes = parse(
        &core
            .cached_page("Liked Songs".into(), String::new())
            .unwrap(),
    );
    assert_eq!(ids(&likes["rows"]), ["a"]);
    assert!(core.cache_library("{}".into()).is_err());
    assert_eq!(
        parse(
            &core
                .cached_collection("playlists".into(), "label".into())
                .unwrap()
        ),
        label
    );
}

#[test]
fn disabling_autoplay_removes_prefetched_radio_but_keeps_explicit_requests_after_restart() {
    let root = Root::new("autoplay-prefetch");
    let core = root.core("http://127.0.0.1:9");
    core.set_autoplay(true).unwrap();
    core.play_search(json!({"id":"seed","title":"Chosen"}).to_string())
        .unwrap();
    core.queue_command(json!({"op":"radio","songs":[{"id":"r1","title":"Playing"},{"id":"r2","title":"Suggested"}]}).to_string()).unwrap();
    core.queue_command(json!({"op":"next"}).to_string())
        .unwrap();
    let before = parse(&core.queue_command(json!({"op":"playLast","songs":[{"id":"request","title":"Explicit","viaRadio":true}]}).to_string()).unwrap());
    assert_eq!(ids(&before["upcoming"]), ["request", "r2"]);
    core.set_autoplay(false).unwrap();
    let after = parse(&core.queue_command("{}".into()).unwrap());
    assert_eq!(after["current"]["id"], "r1");
    assert_eq!(ids(&after["upcoming"]), ["request"]);
    drop(core);
    let core =
        zay_core::NativeCore::new("http://127.0.0.1:9".into(), root.0.to_string_lossy().into())
            .unwrap();
    let resumed = parse(&core.queue_command("{}".into()).unwrap());
    assert_eq!(resumed["autoplay"], false);
    assert_eq!(ids(&resumed["upcoming"]), ["request"]);
}

#[test]
fn preview_uses_exact_library_source_until_removed_or_forced_remote() {
    let root = Root::new("preview-library-source");
    let core = root.core("http://127.0.0.1:9");
    let preview =
        json!({"id":"yt:abcdefghijk","previewUrl":"/api/fetch/preview/abcdefghijk"}).to_string();
    let mut snapshot = json!({"songs":[{"id":"saved","suffix":"m4a","sourceVideoId":"abcdefghijk"}],
        "labels":[],"albums":[],"removed":[]});
    core.cache_library(snapshot.to_string()).unwrap();
    assert!(core
        .media_url(preview.clone(), false)
        .unwrap()
        .contains("stream?id=saved"));
    assert!(core
        .media_url(preview.clone(), true)
        .unwrap()
        .contains("/preview/abcdefghijk"));
    snapshot["songs"] = json!([]);
    core.cache_library(snapshot.to_string()).unwrap();
    assert!(core
        .media_url(preview, false)
        .unwrap()
        .contains("/preview/abcdefghijk"));
}

#[test]
fn complete_sync_drops_only_retired_label_pages_and_shortcuts() {
    let root = Root::new("retired-labels");
    let core = root.core("http://127.0.0.1:9");
    let mut snapshot = json!({"songs":[{"id":"stream"}],"albums":[],"removed":[],
        "labels":[{"id":"keep","name":"Main","songIds":[]},
                  {"id":"old","name":"Listen (M)","songIds":["stream"]}]});
    core.cache_library(snapshot.to_string()).unwrap();
    for (kind, id) in [
        ("playlists", "keep"),
        ("playlists", "old"),
        ("albums", "old"),
    ] {
        core.record_context(json!({"kind":kind,"id":id}).to_string())
            .unwrap();
    }
    snapshot["labels"].as_array_mut().unwrap().pop();
    snapshot["listenLater"] = json!({"streamOnlyIds":["stream"],"items":[{"id":"stream"}]});
    core.cache_library(snapshot.to_string()).unwrap();
    let recent = parse(&core.recent_contexts().unwrap());
    assert_eq!(ids(&recent), ["old", "keep"]);
    assert_eq!(recent[0]["kind"], "albums");
    assert_eq!(
        core.cached_collection("playlists".into(), "old".into())
            .unwrap(),
        "null"
    );
    assert_eq!(
        parse(
            &core
                .cached_collection("playlists".into(), "keep".into())
                .unwrap()
        )["title"],
        "Main"
    );
}

#[test]
fn tap_returns_only_current_song_then_plans_the_identical_durable_queue() {
    let root = Root::new("tap");
    let core = root.core("http://127.0.0.1:9");
    core.queue_command(json!({"op":"shuffle"}).to_string())
        .unwrap();
    let rows: Vec<_> = (0..1200)
        .map(|i| json!({"id":i.to_string(),"title":"Track","artist":"Artist","duration":123.0}))
        .collect();
    let context = json!({"kind":"albums","id":"album"});
    let start = parse(
        &core
            .queue_command(
                json!({"op":"tap","songs":rows,"index":712,"context":context}).to_string(),
            )
            .unwrap(),
    );
    assert_eq!(start["current"]["id"], "712");
    assert_eq!(start["context"], context);
    assert_eq!(start["state"], json!({"shuffle":false,"repeat":"off"}));
    assert_eq!(start["upcoming"], json!([]));
    let primed = parse(
        &core
            .queue_command(json!({"view":"playback"}).to_string())
            .unwrap(),
    );
    assert_eq!(primed["state"], start["state"]);
    assert_eq!(primed["playbackEpoch"], start["playbackEpoch"]);
    assert_eq!(primed["upcoming"][0]["id"], "713");
    drop(core);
    let core = root.core("http://127.0.0.1:9");
    let restored = parse(&core.queue_command("{}".into()).unwrap());
    assert_eq!(restored["current"], start["current"]);
    assert_eq!(restored["state"]["queue"].as_array().unwrap().len(), 1200);
    assert_eq!(restored["upcoming"], primed["upcoming"]);
}

#[test]
fn search_tap_preserves_priority_and_an_immediate_skip_works_without_priming() {
    let root = Root::new("search-tap");
    let core = root.core("http://127.0.0.1:9");
    core.play_rows(songs().to_string(), 0, "{}".into()).unwrap();
    core.queue_command(json!({"op":"playNext","songs":[{"id":"priority"}]}).to_string())
        .unwrap();
    let tap = parse(
        &core
            .queue_command(
                json!({"op":"tap","songs":[{"id":"song"}],"fromSearch":true}).to_string(),
            )
            .unwrap(),
    );
    assert_eq!(tap["current"]["id"], "song");
    assert!(tap["context"].is_null());
    let next = parse(
        &core
            .queue_command(json!({"op":"next"}).to_string())
            .unwrap(),
    );
    assert_eq!(next["current"]["id"], "priority");
    assert!(core
        .queue_command(json!({"op":"tap","songs":[{}]}).to_string())
        .is_err());
    assert_eq!(
        parse(&core.queue_command("{}".into()).unwrap())["current"]["id"],
        "priority"
    );
}

#[test]
fn gapless_handoff_rejects_reordered_items_and_replaced_selections() {
    let root = Root::new("handoff-guard");
    let core = root.core("http://127.0.0.1:9");
    let play = || parse(&core.play_rows(songs().to_string(), 0, "{}".into()).unwrap());
    let pending = |v: &Value| {
        json!({
            "op":"next","expectedPlaybackEpoch":v["playbackEpoch"],"expectedNextId":"b"
        })
        .to_string()
    };
    let first = play();
    let old = pending(&first);
    core.queue_command(json!({"op":"playNext","songs":[{"id":"new"}]}).to_string())
        .unwrap();
    assert!(core.queue_command(old.clone()).is_err());
    let state = parse(&core.queue_command("{}".into()).unwrap());
    assert_eq!(state["current"]["id"], "a");
    assert_eq!(state["upcoming"][0]["id"], "new");
    assert_eq!(state["canGoPrevious"], false);
    let replacement = play();
    assert!(core.queue_command(old).is_err());
    let state = parse(&core.queue_command(pending(&replacement)).unwrap());
    assert_eq!(state["current"]["id"], "b");
    assert_eq!(state["canGoPrevious"], true);
}

#[test]
fn invalidation_while_indexing_rolls_back_library_and_derived_pages_together() {
    use std::cell::Cell;
    let root = Root::new("superseded-sync");
    let core = root.core("http://127.0.0.1:9");
    let snapshot = |id: &str| {
        json!({
            "revision":id, "songs":[{"id":id,"title":id}],
            "labels":[{"id":"label","name":"Label","songIds":[id]}], "albums":[], "removed":[]
        })
        .to_string()
    };
    let key = "fixture.library";
    core.cache_library_if_current(snapshot("current"), Some(key), || true)
        .unwrap();
    let started = Cell::new(false);
    core.cache_library_if_current(snapshot("old"), Some(key), || !started.replace(true))
        .unwrap();
    assert!(started.get());
    assert_eq!(core.setting(key.into(), None).unwrap(), snapshot("current"));
    let page = parse(
        &core
            .cached_collection("playlists".into(), "label".into())
            .unwrap(),
    );
    assert_eq!(ids(&page["rows"]), ["current"]);
}
