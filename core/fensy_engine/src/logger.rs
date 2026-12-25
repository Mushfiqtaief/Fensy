use serde::{Deserialize, Serialize};
use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{SystemTime, UNIX_EPOCH};

pub const MAX_LOG_ENTRIES: usize = 500;
pub const DEFAULT_TAG: &str = "RustEngine";

static STDERR_LOGGING: AtomicBool = AtomicBool::new(false);
static LOG_BUFFER: OnceLock<Mutex<VecDeque<LogEntry>>> = OnceLock::new();

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LogEntry {
    pub timestamp_ms: u64,
    pub level: String,
    pub tag: String,
    pub message: String,
}

fn buffer() -> &'static Mutex<VecDeque<LogEntry>> {
    LOG_BUFFER.get_or_init(|| Mutex::new(VecDeque::with_capacity(MAX_LOG_ENTRIES)))
}

fn now_timestamp_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
}

pub fn set_stderr_logging(enabled: bool) {
    STDERR_LOGGING.store(enabled, Ordering::Relaxed);
}

pub fn is_stderr_logging() -> bool {
    STDERR_LOGGING.load(Ordering::Relaxed)
}

pub fn log_with_tag(level: &str, tag: &str, msg: impl Into<String>) {
    let message = msg.into();
    let entry = LogEntry {
        timestamp_ms: now_timestamp_ms(),
        level: level.to_owned(),
        tag: tag.to_owned(),
        message,
    };

    if is_stderr_logging() {
        eprintln!(
            "[{}][{}][{}] {}",
            entry.timestamp_ms, entry.level, entry.tag, entry.message
        );
    }

    let mut guard = match buffer().lock() {
        Ok(g) => g,
        Err(poisoned) => poisoned.into_inner(),
    };
    while guard.len() >= MAX_LOG_ENTRIES {
        guard.pop_front();
    }
    guard.push_back(entry);
}

pub fn log_info(msg: impl Into<String>) {
    log_with_tag("INFO", DEFAULT_TAG, msg);
}

pub fn log_warn(msg: impl Into<String>) {
    log_with_tag("WARN", DEFAULT_TAG, msg);
}

pub fn log_error(msg: impl Into<String>) {
    log_with_tag("ERROR", DEFAULT_TAG, msg);
}

pub fn drain_logs() -> Vec<LogEntry> {
    let mut guard = match buffer().lock() {
        Ok(g) => g,
        Err(poisoned) => poisoned.into_inner(),
    };
    guard.drain(..).collect()
}
