// One-line-per-event logging to stderr; the launcher redirects it to
// e1rs.log.  No timestamps from chrono (no deps): unix seconds are enough
// for correlating with /tmp/e1-state.json and the bridge log.

use std::time::{SystemTime, UNIX_EPOCH};

pub fn line(msg: &str) {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    eprintln!("{} {}", secs, msg);
}
