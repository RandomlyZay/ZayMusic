use crate::NativeCore;
use std::{
    sync::Arc,
    time::{Duration, Instant},
};

/// Local change notifications. An observer may call back into the core.
#[uniffi::export(callback_interface)]
pub trait CoreObserver: Send + Sync {
    fn changed(&self, topic: String);
}

#[uniffi::export]
impl NativeCore {
    /// Replace or remove the observer for queue, playlists, library, downloads, connection and attention.
    pub fn set_observer(&self, observer: Option<Box<dyn CoreObserver>>) {
        let previous = self
            .observer
            .lock()
            .ok()
            .and_then(|mut slot| std::mem::replace(&mut *slot, observer.map(Arc::from)));
        drop(previous);
    }
}

impl NativeCore {
    pub(crate) fn notify(&self, topic: &str) {
        let observer = self.observer.lock().ok().and_then(|slot| slot.clone());
        if let Some(observer) = observer {
            observer.changed(topic.to_owned());
        }
    }

    pub(crate) fn notify_download_progress(&self) {
        let send = self.download_event_at.lock().is_ok_and(|mut last| {
            let now = Instant::now();
            if last.is_some_and(|at| now.duration_since(at) < Duration::from_millis(250)) {
                return false;
            }
            *last = Some(now);
            true
        });
        if send {
            self.notify("downloads");
        }
    }
}

/// Accumulate acquisition changes across a batch and notify once its caller releases its locks.
pub(crate) struct AttentionChange<'a> {
    core: &'a NativeCore,
    pub(crate) changed: bool,
}

impl<'a> AttentionChange<'a> {
    pub(crate) fn new(core: &'a NativeCore) -> Self {
        Self {
            core,
            changed: false,
        }
    }
}

impl Drop for AttentionChange<'_> {
    fn drop(&mut self) {
        if self.changed {
            self.core.notify("attention");
        }
    }
}
