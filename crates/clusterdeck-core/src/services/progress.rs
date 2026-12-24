//! In-memory per-profile event log behind `get_connect_progress` (ADR-0017). Messages carry host
//! names, addresses, ports and probe error text only -- never passwords, keys, tokens or
//! kubeconfig contents (ADR-0017 D3).

use std::collections::{HashMap, VecDeque};
use std::sync::{Mutex, MutexGuard};

use serde::{Deserialize, Serialize};

const MAX_EVENTS: usize = 200;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Step {
    Resolve,
    Ssh,
    Kubeconfig,
    Verify,
    Dns,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum State {
    Running,
    Ok,
    Warn,
    Failed,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProgressEvent {
    pub seq: u32,
    pub ts_ms: i64,
    pub step: Step,
    pub state: State,
    pub message: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ConnectProgress {
    pub events: Vec<ProgressEvent>,
    pub next: u32,
    pub active: bool,
}

#[derive(Default)]
struct Log {
    events: VecDeque<ProgressEvent>,
    next: u32,
    active: bool,
    operation: u64,
}

#[derive(Default)]
struct Logs {
    by_profile: HashMap<String, Log>,
    last_operation: u64,
}

static LOGS: std::sync::LazyLock<Mutex<Logs>> = std::sync::LazyLock::new(Default::default);

fn logs() -> MutexGuard<'static, Logs> {
    // A panic while holding the lock leaves a usable log; progress must never fail a command.
    LOGS.lock().unwrap_or_else(|e| e.into_inner())
}

/// One operation's handle. Dropping it marks the log inactive, so every return path (including a
/// cancelled future) is covered. Once a newer operation has begun for the profile, this handle's
/// events and drop are ignored.
pub struct Operation {
    profile_id: String,
    id: u64,
}

/// Starts a new operation for `profile_id`, resetting its log.
pub fn begin(profile_id: &str) -> Operation {
    let mut logs = logs();
    logs.last_operation += 1;
    let id = logs.last_operation;
    logs.by_profile.insert(
        profile_id.to_string(),
        Log {
            active: true,
            operation: id,
            ..Log::default()
        },
    );
    Operation {
        profile_id: profile_id.to_string(),
        id,
    }
}

/// Drops a deleted profile's log so the map does not grow for the life of the app.
pub fn forget(profile_id: &str) {
    logs().by_profile.remove(profile_id);
}

impl Operation {
    pub fn emit(&self, step: Step, state: State, message: impl Into<String>) {
        let mut logs = logs();
        let Some(log) = logs.by_profile.get_mut(&self.profile_id) else {
            return;
        };
        if log.operation != self.id {
            return;
        }
        if log.events.len() == MAX_EVENTS {
            log.events.pop_front();
        }
        log.events.push_back(ProgressEvent {
            seq: log.next,
            ts_ms: chrono::Utc::now().timestamp_millis(),
            step,
            state,
            message: message.into(),
        });
        log.next += 1;
    }
}

impl Drop for Operation {
    fn drop(&mut self) {
        if let Some(log) = logs().by_profile.get_mut(&self.profile_id) {
            if log.operation == self.id {
                log.active = false;
            }
        }
    }
}

/// Events with `seq >= since`. A profile with no operation yet yields the empty default.
pub fn snapshot(profile_id: &str, since: u32) -> ConnectProgress {
    let logs = logs();
    let Some(log) = logs.by_profile.get(profile_id) else {
        return ConnectProgress::default();
    };
    ConnectProgress {
        events: log
            .events
            .iter()
            .filter(|e| e.seq >= since)
            .cloned()
            .collect(),
        next: log.next,
        active: log.active,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // The log is process-global, so every test uses its own profile id.

    #[test]
    fn unknown_profile_is_empty_and_inactive() {
        let p = snapshot("progress-unknown", 0);
        assert!(p.events.is_empty());
        assert_eq!((p.next, p.active), (0, false));
    }

    #[test]
    fn since_returns_only_new_events_and_drop_marks_inactive() {
        let op = begin("progress-since");
        op.emit(Step::Resolve, State::Running, "a");
        op.emit(Step::Ssh, State::Ok, "b");
        let first = snapshot("progress-since", 0);
        assert_eq!(first.events.len(), 2);
        assert_eq!((first.next, first.active), (2, true));
        op.emit(Step::Verify, State::Failed, "c");
        let rest = snapshot("progress-since", first.next);
        assert_eq!(rest.events.len(), 1);
        assert_eq!((rest.events[0].seq, rest.next), (2, 3));
        drop(op);
        assert!(!snapshot("progress-since", 0).active);
    }

    #[test]
    fn new_operation_resets_and_silences_the_old_one() {
        let old = begin("progress-reset");
        old.emit(Step::Ssh, State::Ok, "old");
        old.emit(Step::Ssh, State::Ok, "old");
        let new = begin("progress-reset");
        assert_eq!(snapshot("progress-reset", 0).next, 0);
        old.emit(Step::Ssh, State::Ok, "late");
        drop(old);
        let p = snapshot("progress-reset", 0);
        assert!(p.events.is_empty());
        assert!(p.active);
        drop(new);
        assert!(!snapshot("progress-reset", 0).active);
    }

    #[test]
    fn forget_removes_the_log_and_silences_a_running_operation() {
        let op = begin("progress-forget");
        forget("progress-forget");
        op.emit(Step::Ssh, State::Ok, "late");
        drop(op);
        assert!(!logs().by_profile.contains_key("progress-forget"));
    }

    #[test]
    fn log_is_capped_and_seq_keeps_increasing() {
        let op = begin("progress-cap");
        for i in 0..(MAX_EVENTS + 5) {
            op.emit(Step::Ssh, State::Running, i.to_string());
        }
        let p = snapshot("progress-cap", 0);
        assert_eq!(p.events.len(), MAX_EVENTS);
        assert_eq!(p.events[0].seq, 5);
        assert_eq!(p.next as usize, MAX_EVENTS + 5);
    }

    #[test]
    fn json_keys_match_the_contract() {
        let op = begin("progress-json");
        op.emit(Step::Kubeconfig, State::Warn, "m");
        let v = serde_json::to_value(snapshot("progress-json", 0)).unwrap();
        let keys = |o: &serde_json::Value| {
            let mut k: Vec<_> = o.as_object().unwrap().keys().cloned().collect();
            k.sort();
            k
        };
        assert_eq!(keys(&v), ["active", "events", "next"]);
        assert_eq!(
            keys(&v["events"][0]),
            ["message", "seq", "state", "step", "ts_ms"]
        );
        assert_eq!(v["events"][0]["step"], "kubeconfig");
        assert_eq!(v["events"][0]["state"], "warn");
        let back: ConnectProgress = serde_json::from_value(v).unwrap();
        assert_eq!(back.next, 1);
    }
}
