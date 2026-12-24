//! UniFFI surface for the SwiftUI shell.
//!
//! One JSON-in/JSON-out entry point (`invoke`) covers the whole command surface: the core types
//! already carry the serde contract the UI has used since before ADR-0016, so Swift decodes them with `Codable`
//! instead of every record being re-declared for UniFFI. Lifecycle hooks are separate calls.

mod dispatch;
mod state;

uniffi::setup_scaffolding!();

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum FfiError {
    /// A command's own error string (may be a stable code such as `forbidden_caller`).
    #[error("{message}")]
    Command { message: String },
    #[error("invalid JSON: {message}")]
    InvalidJson { message: String },
}

/// Runs one command. `args_json` is a JSON object keyed by the core parameter names (`{}` when
/// there are none); the result is the command's JSON value (`null` for unit).
#[uniffi::export(async_runtime = "tokio")]
pub async fn invoke(command: String, args_json: String) -> Result<String, FfiError> {
    let args: serde_json::Value = if args_json.trim().is_empty() {
        serde_json::Value::Object(Default::default())
    } else {
        serde_json::from_str(&args_json).map_err(|e| FfiError::InvalidJson {
            message: e.to_string(),
        })?
    };
    // Run on its own task so a panic inside a command becomes an error the UI can show, not a
    // crash of the whole app.
    let out = tokio::spawn(async move { dispatch::dispatch(&command, args).await })
        .await
        .map_err(|e| FfiError::Command {
            message: format!("internal error: {e}"),
        })?
        .map_err(|message| FfiError::Command { message })?;
    serde_json::to_string(&out).map_err(|e| FfiError::InvalidJson {
        message: e.to_string(),
    })
}

/// Orphan-tunnel reap, tunnel restore and local-DNS startup check (call once at launch).
#[uniffi::export(async_runtime = "tokio")]
pub async fn startup() {
    // `startup` has no error channel: a panic here would reach Swift as an unexpected error and
    // abort the app, so contain it and keep the UI usable.
    if let Err(e) = tokio::spawn(clusterdeck_core::lifecycle::startup()).await {
        eprintln!("[ClusterDeck] startup task failed: {e}");
    }
}

/// Stops the SSH tunnels this process started (call on terminate).
#[uniffi::export(async_runtime = "tokio")]
pub async fn shutdown() {
    if let Err(e) = tokio::spawn(clusterdeck_core::lifecycle::shutdown()).await {
        eprintln!("[ClusterDeck] shutdown task failed: {e}");
    }
}

/// Exit code meaning "not a CLI mode: start the GUI".
pub const NOT_A_CLI_MODE: i32 = -1;

/// The app binary doubles as the local-DNS responder (ADR-0011): the `com.clusterdeck.dns`
/// LaunchAgent runs it with `--dns-responder ...`, and the core runs `--dns-responder-selftest`
/// against it before installing. The shell must call this with `argv[1...]` BEFORE creating any
/// UI. Returns `NOT_A_CLI_MODE` (-1) to continue with the GUI, otherwise the process exit code.
/// `--dns-responder` blocks for the life of the responder.
#[uniffi::export]
pub fn run_cli_mode(args: Vec<String>) -> i32 {
    use clusterdeck_core::services::local_dns::responder::{
        self, parse_cli_args, ResponderCliMode,
    };
    match parse_cli_args(args) {
        None => NOT_A_CLI_MODE,
        Some(Ok(ResponderCliMode::SelfTest)) => {
            println!("{}", responder::SELFTEST_TOKEN);
            0
        }
        Some(Ok(ResponderCliMode::Run(a))) => {
            match responder::run(&a.zones_path, &a.status_path, a.port) {
                Ok(()) => 0,
                Err(err) => {
                    eprintln!("clusterdeck --dns-responder error: {err}");
                    1
                }
            }
        }
        Some(Err(err)) => {
            eprintln!("clusterdeck --dns-responder argument error: {err}");
            1
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn unknown_command_is_an_error() {
        let err = invoke("nope".into(), "{}".into()).await.unwrap_err();
        assert!(matches!(err, FfiError::Command { .. }));
    }

    #[tokio::test]
    async fn suggest_dns_zones_roundtrips_json() {
        let out = invoke(
            "suggest_dns_zones".into(),
            r#"{"hosts":["a.local.beluga.internal"]}"#.into(),
        )
        .await
        .unwrap();
        assert!(serde_json::from_str::<serde_json::Value>(&out).is_ok());
    }

    #[tokio::test]
    async fn a_panicking_task_is_contained_as_an_error() {
        // Same containment `invoke` applies to every command.
        let r = tokio::spawn(async { panic!("boom") }).await;
        assert!(r.is_err());
    }

    #[tokio::test]
    async fn bad_argument_names_the_key() {
        let err = invoke("get_profile_cmd".into(), "{}".into())
            .await
            .unwrap_err();
        assert!(err.to_string().contains("profile_id"));
    }

    #[tokio::test]
    async fn clipboard_is_reachable_only_as_main_caller() {
        // The dispatcher always passes "main", so the guard is satisfied and the call proceeds
        // to the real pasteboard probe rather than failing with forbidden_caller.
        let r = invoke("clipboard_change_count".into(), "{}".into()).await;
        if let Err(e) = r {
            assert!(!e.to_string().contains("forbidden_caller"));
        }
    }

    /// Command names of the dispatcher's match arms, each with its first argument key (if any),
    /// read from the source so the table cannot rot.
    fn dispatch_table() -> Vec<(&'static str, Option<&'static str>)> {
        let source = include_str!("dispatch.rs");
        let table: Vec<_> = source
            .split("\n        \"")
            .skip(1)
            .filter_map(|arm| {
                let (name, body) = arm.split_once("\" => {")?;
                let key = body
                    .split_once("arg(&args, \"")
                    .and_then(|(_, rest)| rest.split_once('"'))
                    .map(|(key, _)| key);
                Some((name, key))
            })
            .collect();
        // Every arm ends in `to_json(&out)`; a mismatch means the parser missed one.
        assert_eq!(table.len(), source.matches("to_json(&out)").count());
        table
    }

    async fn error_of(command: &str, args: &str) -> String {
        invoke(command.into(), args.into())
            .await
            .unwrap_err()
            .to_string()
    }

    /// Commands without arguments are not invoked: several touch the real system.
    #[tokio::test]
    async fn every_command_with_arguments_is_routed_and_rejects_a_bad_first_one() {
        let table = dispatch_table();
        let names: std::collections::HashSet<_> = table.iter().map(|(n, _)| n).collect();
        assert_eq!(names.len(), table.len(), "duplicate command arm");
        assert!(table.iter().filter(|(_, key)| key.is_some()).count() > 40);
        for (name, key) in table {
            let Some(key) = key else { continue };
            // A fraction is no string, bool, integer, list or struct, so decoding fails before
            // the command runs. A future f64 or raw-JSON first argument would break that.
            let err = error_of(name, &format!(r#"{{"{key}":1.5}}"#)).await;
            assert!(
                err.starts_with(&format!("invalid argument `{key}`")),
                "{name}: {err}"
            );
        }
    }

    #[tokio::test]
    async fn argument_errors_name_the_missing_or_invalid_key() {
        for (command, args, key) in [
            ("get_profile_cmd", "{}", "profile_id"),
            ("get_profile_status", r#"{"profile_id":7}"#, "profile_id"),
            ("get_connect_progress", r#"{"profile_id":"x"}"#, "since"),
            (
                "get_connect_progress",
                r#"{"profile_id":"x","since":-1}"#,
                "since",
            ),
            ("suggest_dns_zones", r#"{"hosts":"a"}"#, "hosts"),
            (
                "get_user_kubeconfig_details",
                r#"{"include_raw":"yes"}"#,
                "include_raw",
            ),
            ("discover_hosts", r#"{"input":"x","port":70000}"#, "port"),
        ] {
            let err = error_of(command, args).await;
            assert!(
                err.contains(&format!("invalid argument `{key}`")),
                "{command} {args}: {err}"
            );
        }
        assert!(error_of("no_such_command", "{}")
            .await
            .contains("unknown command `no_such_command`"));
    }

    #[test]
    fn ordinary_launch_is_not_a_cli_mode() {
        assert_eq!(run_cli_mode(vec![]), NOT_A_CLI_MODE);
        assert_eq!(run_cli_mode(vec!["-psn_0_12345".into()]), NOT_A_CLI_MODE);
    }

    #[test]
    fn selftest_exits_zero_without_starting_anything() {
        assert_eq!(run_cli_mode(vec!["--dns-responder-selftest".into()]), 0);
    }

    #[test]
    fn malformed_cli_modes_fail_instead_of_opening_the_gui() {
        // The GUI must never start for a responder invocation, or the LaunchAgent would respawn it.
        assert_eq!(run_cli_mode(vec!["--dns-responder".into()]), 1);
        assert_eq!(
            run_cli_mode(vec!["--dns-responder-selftest".into(), "--x".into()]),
            1
        );
    }
}
