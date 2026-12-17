//! Process-wide guards the Tauri shell used to hold in managed state.

use std::sync::OnceLock;

use clusterdeck_core::services::local_runtime_lifecycle::LifecycleGuard;
use clusterdeck_core::services::store::ProfileWriteGuard;

pub fn profile_guard() -> &'static ProfileWriteGuard {
    static G: OnceLock<ProfileWriteGuard> = OnceLock::new();
    G.get_or_init(ProfileWriteGuard::default)
}

pub fn lifecycle_guard() -> &'static LifecycleGuard {
    static G: OnceLock<LifecycleGuard> = OnceLock::new();
    G.get_or_init(LifecycleGuard::default)
}
