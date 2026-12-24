#![allow(clippy::let_unit_value)] // unit-returning commands serialize to JSON `null`

//! Generated from the command surface: name + JSON object in, JSON out. Argument names are the
//! core function's own (snake_case), the contract kept from the pre-ADR-0016 IPC.

use clusterdeck_core::commands as core;
use serde::de::DeserializeOwned;
use serde::Serialize;
use serde_json::Value;

use crate::state::{lifecycle_guard, profile_guard};

/// Every FFI caller is the app's single primary window (ADR-0014 `require_main_caller`).
const MAIN_CALLER: &str = "main";

fn arg<T: DeserializeOwned>(args: &Value, key: &str) -> Result<T, String> {
    let v = args.get(key).cloned().unwrap_or(Value::Null);
    serde_json::from_value(v).map_err(|e| format!("invalid argument `{key}`: {e}"))
}

fn to_json<T: Serialize>(v: &T) -> Result<Value, String> {
    serde_json::to_value(v).map_err(|e| e.to_string())
}

pub async fn dispatch(command: &str, args: Value) -> Result<Value, String> {
    match command {
        "get_app_info" => {
            let out = core::app::get_app_info();
            to_json(&out)
        }
        "get_connect_progress" => {
            let profile_id = arg(&args, "profile_id")?;
            let since = arg(&args, "since")?;
            let out = core::connection::get_connect_progress(profile_id, since).await?;
            to_json(&out)
        }
        "diagnose_profile" => {
            let profile_id = arg(&args, "profile_id")?;
            let out = core::doctor::diagnose_profile(profile_id).await?;
            to_json(&out)
        }
        "discover_cluster_cas_cmd" => {
            let profile_id = arg(&args, "profile_id")?;
            let endpoints = arg(&args, "endpoints")?;
            let out = core::ca_trust::discover_cluster_cas_cmd(profile_id, endpoints).await?;
            to_json(&out)
        }
        "trust_ca_cmd" => {
            let profile_id = arg(&args, "profile_id")?;
            let secret_ref = arg(&args, "secret_ref")?;
            let out = core::ca_trust::trust_ca_cmd(profile_guard(), profile_id, secret_ref).await?;
            to_json(&out)
        }
        "replace_ca_cmd" => {
            let profile_id = arg(&args, "profile_id")?;
            let secret_ref = arg(&args, "secret_ref")?;
            let out =
                core::ca_trust::replace_ca_cmd(profile_guard(), profile_id, secret_ref).await?;
            to_json(&out)
        }
        "remove_ca_cmd" => {
            let profile_id = arg(&args, "profile_id")?;
            let secret_ref = arg(&args, "secret_ref")?;
            let out =
                core::ca_trust::remove_ca_cmd(profile_guard(), profile_id, secret_ref).await?;
            to_json(&out)
        }
        "clipboard_change_count" => {
            let out = core::clipboard::clipboard_change_count(MAIN_CALLER).await?;
            to_json(&out)
        }
        "clear_clipboard_if_change_count" => {
            let expected = arg(&args, "expected")?;
            let out =
                core::clipboard::clear_clipboard_if_change_count(MAIN_CALLER, expected).await?;
            to_json(&out)
        }
        "probe_profile_hosts" => {
            let profile_id = arg(&args, "profile_id")?;
            let password = arg(&args, "password")?;
            let out = core::connection::probe_profile_hosts(profile_id, password).await?;
            to_json(&out)
        }
        "bootstrap_profile" => {
            let profile_id = arg(&args, "profile_id")?;
            let password = arg(&args, "password")?;
            let out = core::connection::bootstrap_profile(profile_id, password).await?;
            to_json(&out)
        }
        "generate_aliases" => {
            let profile_id = arg(&args, "profile_id")?;
            let out = core::connection::generate_aliases(profile_id).await?;
            to_json(&out)
        }
        "fetch_kubeconfig" => {
            let profile_id = arg(&args, "profile_id")?;
            let password = arg(&args, "password")?;
            let out = core::connection::fetch_kubeconfig(profile_id, password).await?;
            to_json(&out)
        }
        "verify_profile" => {
            let profile_id = arg(&args, "profile_id")?;
            let out = core::connection::verify_profile(profile_id).await?;
            to_json(&out)
        }
        "get_profile_status" => {
            let profile_id = arg(&args, "profile_id")?;
            let out = core::connection::get_profile_status(profile_id).await?;
            to_json(&out)
        }
        "connect_profile" => {
            let profile_id = arg(&args, "profile_id")?;
            let bootstrap_password = arg(&args, "bootstrap_password")?;
            let password = arg(&args, "password")?;
            let out =
                core::connection::connect_profile(profile_id, bootstrap_password, password).await?;
            to_json(&out)
        }
        "discover_cluster_endpoints_cmd" => {
            let profile_id = arg(&args, "profile_id")?;
            let out = core::connection::discover_cluster_endpoints_cmd(profile_id).await?;
            to_json(&out)
        }
        "sync_hosts_file_cmd" => {
            let profile_id = arg(&args, "profile_id")?;
            let out = core::connection::sync_hosts_file_cmd(profile_id).await?;
            to_json(&out)
        }
        "get_hosts_file_status" => {
            let profile_id = arg(&args, "profile_id")?;
            let out = core::connection::get_hosts_file_status(profile_id).await?;
            to_json(&out)
        }
        "remove_hosts_file_cmd" => {
            let profile_id = arg(&args, "profile_id")?;
            let out = core::connection::remove_hosts_file_cmd(profile_id).await?;
            to_json(&out)
        }
        "open_ssh_session" => {
            let profile_id = arg(&args, "profile_id")?;
            let host_name = arg(&args, "host_name")?;
            let out = core::connection::open_ssh_session(profile_id, host_name).await?;
            to_json(&out)
        }
        "backup_kubeconfig" => {
            let move_file = arg(&args, "move_file")?;
            let out = core::connection::backup_kubeconfig(move_file).await?;
            to_json(&out)
        }
        "merge_kubeconfig_to_system" => {
            let profile_id = arg(&args, "profile_id")?;
            let backup_first = arg(&args, "backup_first")?;
            let out =
                core::connection::merge_kubeconfig_to_system(profile_id, backup_first).await?;
            to_json(&out)
        }
        "list_kubeconfig_backups" => {
            let out = core::connection::list_kubeconfig_backups().await?;
            to_json(&out)
        }
        "restore_kubeconfig_backup" => {
            let filename = arg(&args, "filename")?;
            let out = core::connection::restore_kubeconfig_backup(filename).await?;
            to_json(&out)
        }
        "delete_kubeconfig_backup" => {
            let filename = arg(&args, "filename")?;
            let out = core::connection::delete_kubeconfig_backup(filename).await?;
            to_json(&out)
        }
        "get_user_kubeconfig_details" => {
            let include_raw = arg(&args, "include_raw")?;
            let out = core::connection::get_user_kubeconfig_details(include_raw).await?;
            to_json(&out)
        }
        "set_current_context" => {
            let context_name = arg(&args, "context_name")?;
            let out = core::connection::set_current_context(context_name).await?;
            to_json(&out)
        }
        "delete_user_kube_context" => {
            let context_name = arg(&args, "context_name")?;
            let out = core::connection::delete_user_kube_context(context_name).await?;
            to_json(&out)
        }
        "list_managed_profile_kubeconfigs" => {
            let out = core::connection::list_managed_profile_kubeconfigs().await?;
            to_json(&out)
        }
        "open_path_in_finder" => {
            let path = arg(&args, "path")?;
            let out = core::connection::open_path_in_finder(path).await?;
            to_json(&out)
        }
        "open_url_in_browser" => {
            let url = arg(&args, "url")?;
            let out = core::connection::open_url_in_browser(url).await?;
            to_json(&out)
        }
        "discover_hosts" => {
            let input = arg(&args, "input")?;
            let port = arg(&args, "port")?;
            let out = core::discovery::discover_hosts(input, port).await?;
            to_json(&out)
        }
        "discover_inventory" => {
            let demo = arg(&args, "demo")?;
            let out = core::inventory::discover_inventory(demo).await;
            to_json(&out)
        }
        "create_profile_from_environment" => {
            let environment = arg(&args, "environment")?;
            let out =
                core::inventory::create_profile_from_environment(profile_guard(), environment)
                    .await?;
            to_json(&out)
        }
        "list_local_kube_contexts_cmd" => {
            let out = core::kube_import::list_local_kube_contexts_cmd()?;
            to_json(&out)
        }
        "approve_dns_zone" => {
            let profile_id = arg(&args, "profile_id")?;
            let zone = arg(&args, "zone")?;
            let out = core::local_dns::approve_dns_zone(profile_guard(), profile_id, zone).await?;
            to_json(&out)
        }
        "revoke_dns_zone" => {
            let profile_id = arg(&args, "profile_id")?;
            let zone = arg(&args, "zone")?;
            let out = core::local_dns::revoke_dns_zone(profile_guard(), profile_id, zone).await?;
            to_json(&out)
        }
        "switch_dns_zone_owner" => {
            let zone = arg(&args, "zone")?;
            let to_profile = arg(&args, "to_profile")?;
            let out =
                core::local_dns::switch_dns_zone_owner(profile_guard(), zone, to_profile).await?;
            to_json(&out)
        }
        "local_dns_status" => {
            let out = core::local_dns::local_dns_status().await?;
            to_json(&out)
        }
        "local_dns_disable" => {
            let out = core::local_dns::local_dns_disable().await?;
            to_json(&out)
        }
        "suggest_dns_zones" => {
            let hosts = arg(&args, "hosts")?;
            let out = core::local_dns::suggest_dns_zones(hosts);
            to_json(&out)
        }
        "detect_local_hosts" => {
            let out = core::local_runtime::detect_local_hosts().await?;
            to_json(&out)
        }
        "start_local_runtime" => {
            let provider = arg(&args, "provider")?;
            let instance_name = arg(&args, "instance_name")?;
            let out = core::local_runtime::start_local_runtime(
                lifecycle_guard(),
                provider,
                instance_name,
            )
            .await?;
            to_json(&out)
        }
        "stop_local_runtime" => {
            let provider = arg(&args, "provider")?;
            let instance_name = arg(&args, "instance_name")?;
            let out =
                core::local_runtime::stop_local_runtime(lifecycle_guard(), provider, instance_name)
                    .await?;
            to_json(&out)
        }
        "restart_local_runtime" => {
            let provider = arg(&args, "provider")?;
            let instance_name = arg(&args, "instance_name")?;
            let out = core::local_runtime::restart_local_runtime(
                lifecycle_guard(),
                provider,
                instance_name,
            )
            .await?;
            to_json(&out)
        }
        "open_local_runtime_shell" => {
            let provider = arg(&args, "provider")?;
            let instance_name = arg(&args, "instance_name")?;
            let out =
                core::local_runtime::open_local_runtime_shell(provider, instance_name).await?;
            to_json(&out)
        }
        "open_local_runtime_context" => {
            let provider = arg(&args, "provider")?;
            let instance_name = arg(&args, "instance_name")?;
            let out =
                core::local_runtime::open_local_runtime_context(provider, instance_name).await?;
            to_json(&out)
        }
        "plan_local_runtime_delete" => {
            let provider = arg(&args, "provider")?;
            let instance_name = arg(&args, "instance_name")?;
            let project_dir = arg(&args, "project_dir")?;
            let out = core::local_runtime::plan_local_runtime_delete(
                provider,
                instance_name,
                project_dir,
            )
            .await?;
            to_json(&out)
        }
        "plan_environment_delete" => {
            let environment = arg(&args, "environment")?;
            let out = core::local_runtime::plan_environment_delete(environment).await?;
            to_json(&out)
        }
        "delete_local_runtime" => {
            let plan = arg(&args, "plan")?;
            let out = core::local_runtime::delete_local_runtime(lifecycle_guard(), plan).await?;
            to_json(&out)
        }
        "delete_environment_group" => {
            let environment = arg(&args, "environment")?;
            let plan = arg(&args, "plan")?;
            let out =
                core::local_runtime::delete_environment_group(lifecycle_guard(), environment, plan)
                    .await?;
            to_json(&out)
        }
        "list_profiles" => {
            let out = core::profiles::list_profiles()?;
            to_json(&out)
        }
        "list_invalid_profiles_cmd" => {
            let out = core::profiles::list_invalid_profiles_cmd()?;
            to_json(&out)
        }
        "delete_invalid_profile_cmd" => {
            let key = arg(&args, "key")?;
            let expected_fingerprint = arg(&args, "expected_fingerprint")?;
            let out = core::profiles::delete_invalid_profile_cmd(
                profile_guard(),
                key,
                expected_fingerprint,
            )
            .await?;
            to_json(&out)
        }
        "get_profile_fingerprint_cmd" => {
            let profile_id = arg(&args, "profile_id")?;
            let out = core::profiles::get_profile_fingerprint_cmd(profile_id)?;
            to_json(&out)
        }
        "get_profile_cmd" => {
            let profile_id = arg(&args, "profile_id")?;
            let out = core::profiles::get_profile_cmd(profile_id)?;
            to_json(&out)
        }
        "save_profile" => {
            let profile = arg(&args, "profile")?;
            let base_fingerprint = arg(&args, "base_fingerprint")?;
            let out =
                core::profiles::save_profile(profile_guard(), profile, base_fingerprint).await?;
            to_json(&out)
        }
        "delete_profile_cmd" => {
            let profile_id = arg(&args, "profile_id")?;
            let out = core::profiles::delete_profile_cmd(profile_guard(), profile_id).await?;
            to_json(&out)
        }
        "endpoint_login_options" => {
            let profile_id = arg(&args, "profile_id")?;
            let out = core::service_login::endpoint_login_options(MAIN_CALLER, profile_id).await?;
            to_json(&out)
        }
        "check_endpoint_login" => {
            let profile_id = arg(&args, "profile_id")?;
            let endpoint_id = arg(&args, "endpoint_id")?;
            let out =
                core::service_login::check_endpoint_login(MAIN_CALLER, profile_id, endpoint_id)
                    .await?;
            to_json(&out)
        }
        "reveal_endpoint_login" => {
            let profile_id = arg(&args, "profile_id")?;
            let endpoint_id = arg(&args, "endpoint_id")?;
            let out =
                core::service_login::reveal_endpoint_login(MAIN_CALLER, profile_id, endpoint_id)
                    .await?;
            to_json(&out)
        }
        "get_app_settings" => {
            let out = core::settings::get_app_settings().await?;
            to_json(&out)
        }
        "set_app_settings" => {
            let settings = arg(&args, "settings")?;
            let out = core::settings::set_app_settings(settings).await?;
            to_json(&out)
        }
        "list_installed_apps" => {
            let out = core::settings::list_installed_apps().await?;
            to_json(&out)
        }
        "check_for_update" => {
            let out = core::app::check_for_update().await;
            to_json(&out)
        }
        "open_update_release" => {
            let url = arg(&args, "url")?;
            let out = core::app::open_update_release(url).await?;
            to_json(&out)
        }
        other => Err(format!("unknown command `{other}`")),
    }
}
