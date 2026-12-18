mod common;

use common::{parse, rest, Reply, Root, Server};
use serde_json::json;

#[test]
fn recent_requests_keep_the_last_thirty_with_status_duration_and_errors() {
    let server = Server::new(|request| match request.path.as_str() {
        "/rest/ping" => Some(rest(json!({}))),
        "/api/fetch/fail" => Some(Reply::Status(404)),
        _ => None,
    });
    let root = Root::new("report-requests");
    let core = root.core(&server.url);
    assert_eq!(parse(&core.recent_requests().unwrap()).as_array().unwrap().len(), 0);

    for index in 0..35 {
        core.api(
            "rest".into(),
            "ping".into(),
            "GET".into(),
            json!({"n": index}).to_string(),
        )
        .unwrap();
    }
    let entries = parse(&core.recent_requests().unwrap());
    let rows = entries.as_array().unwrap();
    assert_eq!(rows.len(), 30);
    assert_eq!(rows[0]["path"], "/rest/ping?n=5");
    assert_eq!(rows[0]["method"], "GET");
    assert_eq!(rows[0]["status"], 200);
    assert!(rows[0]["duration_ms"].is_u64());
    assert_eq!(rows[0]["error"], serde_json::Value::Null);
    assert_eq!(rows[29]["path"], "/rest/ping?n=34");

    assert!(core
        .api("fetch".into(), "fail".into(), "GET".into(), "{}".into())
        .is_err());
    let after_failure = parse(&core.recent_requests().unwrap());
    let rows = after_failure.as_array().unwrap();
    assert_eq!(rows.len(), 30);
    assert_eq!(rows[0]["path"], "/rest/ping?n=6");
    assert_eq!(rows[29]["method"], "GET");
    assert_eq!(rows[29]["path"], "/api/fetch/fail");
    assert_eq!(rows[29]["status"], 404);
    assert!(rows[29]["error"].as_str().unwrap().contains("404"));
}
