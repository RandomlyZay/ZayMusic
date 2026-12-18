//! In-app "Report a problem" storage.
//!
//! ZayMusic allows every field in a report, including a key-window screenshot
//! and user-entered metadata such as the current track, queue, labels and
//! search text. The endpoint therefore stores the JSON unchanged apart from
//! moving the base64 PNG out of `screenshot` into a sibling `.png` file.
//! Reports live outside every service data directory and are pruned on write.

use std::{
    path::Path,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use axum::{
    body::to_bytes,
    extract::{Request, State},
    http::StatusCode,
    response::Response,
};
use serde_json::{json, Value};

use crate::{error, guard, json_response};

/// A report includes a base64 PNG screenshot of the phone's key window.
const MAX_REPORT_BODY: usize = 25 << 20;
const REPORT_RETENTION: Duration = Duration::from_secs(30 * 24 * 60 * 60);
const PNG_SIGNATURE: &[u8] = b"\x89PNG\r\n\x1a\n";

pub async fn create(State(gw): State<crate::State>, request: Request) -> Response {
    let (parts, body) = request.into_parts();
    if let Err(response) = guard::same_origin(&parts.headers) {
        return response;
    }
    let bytes = match to_bytes(body, MAX_REPORT_BODY).await {
        Ok(bytes) => bytes,
        Err(_) => {
            return error(
                StatusCode::PAYLOAD_TOO_LARGE,
                "Report body too large or unreadable",
            )
        }
    };
    let mut report = match serde_json::from_slice::<Value>(&bytes) {
        Ok(Value::Object(map)) => Value::Object(map),
        _ => return error(StatusCode::BAD_REQUEST, "Invalid report"),
    };
    let id = report
        .get("id")
        .and_then(Value::as_str)
        .filter(|id| valid_id(id))
        .map(str::to_owned);
    let Some(id) = id else {
        return error(StatusCode::BAD_REQUEST, "Invalid report id");
    };

    let screenshot = match take_screenshot(&mut report) {
        Ok(screenshot) => screenshot,
        Err(message) => return error(StatusCode::BAD_REQUEST, message),
    };

    let now = SystemTime::now();
    let stamp = utc_stamp(now);
    let directory = &gw.config.agent_reports_dir;
    if let Err(failure) = tokio::fs::create_dir_all(directory).await {
        eprintln!("zay-gateway: cannot create agent report directory: {}", failure.kind());
        return error(StatusCode::INTERNAL_SERVER_ERROR, "Cannot save report");
    }

    let json_name = format!("{stamp}-{id}.json");
    let png_name = format!("{stamp}-{id}.png");
    if let Some(png) = screenshot {
        if let Err(failure) = tokio::fs::write(directory.join(&png_name), png).await {
            eprintln!("zay-gateway: cannot write agent report screenshot: {}", failure.kind());
            return error(StatusCode::INTERNAL_SERVER_ERROR, "Cannot save report");
        }
        report["screenshot"] = json!(png_name);
    } else {
        report["screenshot"] = Value::Null;
    }
    let encoded = match serde_json::to_vec_pretty(&report) {
        Ok(encoded) => encoded,
        Err(_) => {
            if screenshot_was_written(&report) {
                let _ = tokio::fs::remove_file(directory.join(&png_name)).await;
            }
            return error(StatusCode::INTERNAL_SERVER_ERROR, "Cannot save report");
        }
    };
    if let Err(failure) = tokio::fs::write(directory.join(&json_name), encoded).await {
        eprintln!("zay-gateway: cannot write agent report: {}", failure.kind());
        if screenshot_was_written(&report) {
            let _ = tokio::fs::remove_file(directory.join(&png_name)).await;
        }
        return error(StatusCode::INTERNAL_SERVER_ERROR, "Cannot save report");
    }
    prune_old(directory, now);
    json_response(StatusCode::CREATED, json!({ "ok": true, "id": id }))
}

fn screenshot_was_written(report: &Value) -> bool {
    report["screenshot"].as_str().is_some_and(|name| !name.is_empty())
}

fn valid_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 64
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

fn take_screenshot(report: &mut Value) -> Result<Option<Vec<u8>>, &'static str> {
    let Some(value) = report.get("screenshot") else {
        return Ok(None);
    };
    match value {
        Value::Null => Ok(None),
        Value::String(encoded) => {
            let payload = encoded
                .strip_prefix("data:image/png;base64,")
                .unwrap_or(encoded);
            let bytes = decode_base64(payload).ok_or("Invalid screenshot encoding")?;
            if !bytes.starts_with(PNG_SIGNATURE) {
                return Err("Screenshot must be a PNG");
            }
            Ok(Some(bytes))
        }
        _ => Err("Invalid screenshot"),
    }
}

fn prune_old(directory: &Path, now: SystemTime) {
    let Some(cutoff) = now.checked_sub(REPORT_RETENTION) else {
        return;
    };
    let Ok(entries) = std::fs::read_dir(directory) else {
        return;
    };
    for entry in entries.flatten() {
        let Ok(name) = entry.file_name().into_string() else {
            continue;
        };
        if !is_report_file(&name) {
            continue;
        }
        let Ok(modified) = entry.metadata().and_then(|meta| meta.modified()) else {
            continue;
        };
        if modified < cutoff {
            let _ = std::fs::remove_file(entry.path());
        }
    }
}

/// Only files this endpoint creates are eligible for pruning.
fn is_report_file(name: &str) -> bool {
    let Some((stem, extension)) = name.rsplit_once('.') else {
        return false;
    };
    if extension != "json" && extension != "png" {
        return false;
    }
    let bytes = stem.as_bytes();
    if bytes.len() < 17
        || !bytes[..8].iter().all(u8::is_ascii_digit)
        || bytes[8] != b'-'
        || !bytes[9..15].iter().all(u8::is_ascii_digit)
        || bytes[15] != b'-'
    {
        return false;
    }
    let id = &stem[16..];
    valid_id(id)
}

fn utc_stamp(now: SystemTime) -> String {
    let seconds = now
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs() as i64;
    let days = seconds.div_euclid(86_400);
    let remainder = seconds.rem_euclid(86_400);
    let (year, month, day) = civil_from_days(days);
    format!(
        "{year:04}{month:02}{day:02}-{:02}{:02}{:02}",
        remainder / 3600,
        (remainder % 3600) / 60,
        remainder % 60
    )
}

/// Howard Hinnant's civil-from-days conversion, used without a date crate.
fn civil_from_days(days: i64) -> (i64, i64, i64) {
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let year = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = mp + if mp < 10 { 3 } else { -9 };
    (year + if month <= 2 { 1 } else { 0 }, month, day)
}

fn decode_base64(input: &str) -> Option<Vec<u8>> {
    let clean: Vec<u8> = input
        .bytes()
        .filter(|byte| !matches!(byte, b'\r' | b'\n'))
        .collect();
    if clean.is_empty() || !clean.len().is_multiple_of(4) {
        return None;
    }
    let mut output = Vec::with_capacity(clean.len() / 4 * 3);
    let chunks = clean.len() / 4;
    for (index, chunk) in clean.chunks(4).enumerate() {
        let last = index + 1 == chunks;
        let mut values = [0u8; 4];
        let mut padding = 0usize;
        for (slot, byte) in chunk.iter().copied().enumerate() {
            values[slot] = match byte {
                b'A'..=b'Z' => byte - b'A',
                b'a'..=b'z' => byte - b'a' + 26,
                b'0'..=b'9' => byte - b'0' + 52,
                b'+' => 62,
                b'/' => 63,
                b'=' if last && slot >= 2 => {
                    padding += 1;
                    if slot == 2 && chunk[3] != b'=' {
                        return None;
                    }
                    0
                }
                _ => return None,
            };
        }
        output.push((values[0] << 2) | (values[1] >> 4));
        if padding < 2 {
            output.push((values[1] << 4) | (values[2] >> 2));
        }
        if padding == 0 {
            output.push((values[2] << 6) | values[3]);
        }
    }
    Some(output)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn utc_stamp_matches_calendar_dates() {
        assert_eq!(utc_stamp(UNIX_EPOCH), "19700101-000000");
        assert_eq!(
            utc_stamp(UNIX_EPOCH + Duration::from_secs(1_767_225_600)),
            "20260101-000000"
        );
        assert_eq!(
            utc_stamp(UNIX_EPOCH + Duration::from_secs(1_767_225_600 + 86_400 + 3_661)),
            "20260102-010101"
        );
    }

    #[test]
    fn base64_round_trip_accepts_padded_and_unpadded_chunks() {
        assert_eq!(decode_base64("aGVsbG8=").unwrap(), b"hello");
        assert!(decode_base64("aGVsbG8").is_none());
        assert_eq!(decode_base64("iVBORw0KGgo=").unwrap(), PNG_SIGNATURE);
        assert_eq!(decode_base64("aGVsbG8=\n").unwrap(), b"hello");
        assert!(decode_base64("aGVs=bG8=").is_none());
        assert!(decode_base64("****").is_none());
    }
}
