use serde::Serialize;

#[derive(Debug, Serialize)]
pub struct AppInfo {
    pub name: &'static str,
    pub version: &'static str,
    pub platform: &'static str,
}

pub fn get_app_info() -> AppInfo {
    AppInfo {
        name: "ClusterDeck",
        version: env!("CARGO_PKG_VERSION"),
        platform: "macOS",
    }
}

/// ADR-0013: asks GitHub for the latest release (never fails the caller; see `UpdateResult`).
pub async fn check_for_update() -> crate::services::update_check::UpdateResult {
    crate::services::update_check::check(&crate::services::process::SystemRunner).await
}

/// Opens a ClusterDeck release page in the default browser (URL is validated in the service).
pub async fn open_update_release(url: String) -> Result<(), String> {
    crate::services::update_check::open_release(&crate::services::process::SystemRunner, &url).await
}
