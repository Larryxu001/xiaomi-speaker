//! Keeping a briefing alive across a conversation.
//!
//! Announcements from the console are spoken by `deploy/say.sh`, not by the
//! agent, so the agent has no copy to replay. say.sh keeps what it has not
//! said yet in `RESUME_FILE` and deletes that file once it reaches the end,
//! so whatever is left there is exactly what the listener did not hear.
//!
//! Saying "小爱同学" in the middle of the morning sweep used to throw the
//! other 1600 characters away and mark the announcement as played: one
//! question cost the whole briefing. The agent's part is only to say when it
//! is listening, so the reading stops at a sentence boundary rather than
//! talking over the conversation, and to drop the rest when the listener
//! actually wants silence. `console-poller.sh` reads the rest out once the
//! hold is gone.

use std::fs;
use std::path::Path;

const HOLD: &str = "/tmp/xiaoai-briefing-hold";
const RESUME: &str = "/tmp/xiaoai-resume.txt";
const PAUSED: &str = "/tmp/xiaoai-resume-paused";

/// A conversation has started: stop reading at the next piece.
pub fn hold() {
    let _ = fs::write(HOLD, "");
}

/// The conversation is over: the poller may read the rest.
pub fn release() {
    let _ = fs::remove_file(HOLD);
}

/// The listener said to stop ("关闭", "别念了"): the rest is not wanted.
pub fn drop_rest() {
    let _ = fs::remove_file(RESUME);
    let _ = fs::remove_file(PAUSED);
}

fn has_rest() -> bool {
    fs::metadata(RESUME).map(|m| m.len() > 0).unwrap_or(false)
}

/// "暂停": keep the rest, but wait to be asked for it.
pub fn pause() {
    if has_rest() {
        let _ = fs::write(PAUSED, "");
    }
}

/// "继续": read the rest once this conversation ends.
pub fn unpause() {
    let _ = fs::remove_file(PAUSED);
}

/// Whether a briefing is waiting to be finished (for `get_music_status`, so
/// the model can say so instead of claiming nothing is going on).
pub fn is_waiting() -> bool {
    has_rest() && !Path::new(PAUSED).exists()
}
