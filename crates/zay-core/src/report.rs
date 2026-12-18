//! In-memory API request history for in-app problem reports.
//!
//! ZayMusic allows the request path and query values (including search text)
//! in its reports, so entries keep the full path and query. The buffer is
//! bounded and lives only for the process lifetime.

use std::time::Instant;

use serde_json::{json, Value};

use crate::{NativeCore, Result};

pub(crate) const RECENT_REQUEST_LIMIT: usize = 30;

impl NativeCore {
    pub(crate) fn record_request(
        &self,
        method: &str,
        path: String,
        status: Option<u16>,
        started: Instant,
        error: Option<String>,
    ) {
        let entry = json!({
            "method": method,
            "path": path,
            "status": status,
            "duration_ms": started.elapsed().as_millis() as u64,
            "error": error,
        });
        if let Ok(mut queue) = self.requests.lock() {
            if queue.len() >= RECENT_REQUEST_LIMIT {
                queue.pop_front();
            }
            queue.push_back(entry);
        }
    }
}

#[uniffi::export]
impl NativeCore {
    /// Last 30 gateway requests, oldest first, as a JSON array.
    pub fn recent_requests(&self) -> Result<String> {
        let entries: Vec<Value> = self
            .requests
            .lock()
            .map_err(|_| crate::err("Request history unavailable"))?
            .iter()
            .cloned()
            .collect();
        Ok(json!(entries).to_string())
    }
}
