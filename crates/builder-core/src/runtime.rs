// Copyright (c) 2026 bunbun-digital and contributors.
// SPDX-License-Identifier: Apache-2.0

use serde_json::{Value, json};

use crate::{Completion, Language, Project, validate_project};

const DEFAULTS: &str = include_str!("../../../config/crispawn/examples/live-v2-usb.json");

/// The community Builder emits local USB settings only. Network delivery and
/// driver acquisition belong to a separate product.
pub(crate) fn image_settings(project: &Project) -> Result<Value, &'static str> {
    image_settings_over(None, project)
}

/// Builds the runtime settings on top of `embedded`, the base ISO's own live.json,
/// when it is a v2 CRISPAWN runtime; otherwise on top of the bundled defaults.
/// Only the fields the Builder manages are written. Every other key, nested
/// unknown keys included (`diagnostics.*`, `processing.*`), is kept as it was.
pub(crate) fn image_settings_over(
    embedded: Option<&Value>,
    project: &Project,
) -> Result<Value, &'static str> {
    validate_project(project)?;
    let defaults: Value =
        serde_json::from_str(DEFAULTS).map_err(|_| "Invalid runtime defaults.")?;
    let mut runtime = match embedded {
        Some(base)
            if base.is_object()
                && base["kind"] == "crispawn.live"
                && base["schema_version"] == 2 =>
        {
            base.clone()
        }
        _ => defaults.clone(),
    };
    for key in [
        "sources",
        "destination",
        "startup",
        "completion",
        "ui",
        "logging",
        "processing",
        "diagnostics",
    ] {
        if !runtime[key].is_object() {
            runtime[key] = defaults[key].clone();
        }
    }
    // The community Builder writes to a local USB disk only.
    if runtime["destination"]["kind"] != "usb_disk" {
        runtime["destination"] = defaults["destination"].clone();
    }
    if project.source_ids.is_empty() {
        runtime["sources"]["mode"] = json!("all_internal");
        remove(&mut runtime["sources"], "ids");
    } else {
        runtime["sources"]["mode"] = json!("selected_ids");
        runtime["sources"]["ids"] = json!(project.source_ids);
    }
    runtime["destination"]["backup_directory"] = json!(project.options.backup_directory);
    runtime["startup"]["mode"] = json!(project.options.startup_mode);
    if project.options.startup_mode == "auto_copy" {
        runtime["startup"]["delay_seconds"] = json!(project.start_seconds);
    } else {
        remove(&mut runtime["startup"], "delay_seconds");
    }
    runtime["ui"]["mode"] = json!(project.options.ui_mode);
    runtime["ui"]["language"] = match project.language {
        Language::Japanese => json!("ja"),
        Language::English => json!("en"),
    };
    match project.completion {
        Completion::Stay => {
            runtime["completion"]["action"] = json!("stay");
            remove(&mut runtime["completion"], "delay_seconds");
        }
        Completion::PowerOff { seconds } => {
            runtime["completion"]["action"] = json!("poweroff");
            runtime["completion"]["delay_seconds"] = json!(seconds);
        }
    }
    if project.options.failure_action == "stay" {
        if !runtime["failure"].is_object() {
            runtime["failure"] = json!({});
        }
        runtime["failure"]["action"] = json!("stay");
    } else {
        // The default failure action is chosen by leaving it out.
        remove(&mut runtime["failure"], "action");
        if runtime["failure"]
            .as_object()
            .is_none_or(serde_json::Map::is_empty)
        {
            remove(&mut runtime, "failure");
        }
    }
    runtime["logging"]["policy"] = json!(project.options.log_policy);
    runtime["logging"]["sync_interval_ms"] = json!(project.options.log_sync_interval_ms);
    runtime["processing"]["initial_profile"] = json!(project.options.initial_profile);
    if !runtime["processing"]["io_policy"].is_object() {
        runtime["processing"]["io_policy"] = json!({});
    }
    let io = &project.options.io_policy;
    let io_policy = &mut runtime["processing"]["io_policy"];
    io_policy["no_progress_seconds"] = json!(io.no_progress_seconds);
    io_policy["failure_grace_seconds"] = json!(io.failure_grace_seconds);
    io_policy["shutdown_grace_seconds"] = json!(io.shutdown_grace_seconds);
    io_policy["transient_retries"] = json!(io.transient_retries);
    io_policy["retry_delay_ms"] = json!(io.retry_delay_ms);
    if project.options.verify_after_write {
        remove(&mut runtime["processing"], "verify_after_write");
    } else {
        runtime["processing"]["verify_after_write"] = json!(false);
    }
    runtime["diagnostics"]["probe_interval_ms"] = json!(project.options.probe_interval_ms);
    runtime["network"] = json!({"mode": "none"});
    Ok(json!({"runtime": runtime, "credentials": null}))
}

fn remove(value: &mut Value, key: &str) {
    if let Some(object) = value.as_object_mut() {
        object.remove(key);
    }
}

pub fn preview(project: &Project) -> Result<String, String> {
    let settings = image_settings(project)?;
    serde_json::to_string_pretty(&settings["runtime"])
        .map_err(|_| "Could not serialize runtime settings.".into())
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    #[test]
    fn community_runtime_disables_network_and_credentials() {
        let settings = image_settings(&Project::default()).unwrap();
        assert_eq!(settings["runtime"]["network"]["mode"], "none");
        assert!(settings["credentials"].is_null());
        assert_eq!(settings["runtime"]["destination"]["kind"], "usb_disk");
        assert!(
            settings["runtime"]["processing"]
                .get("verify_after_write")
                .is_none()
        );
    }

    #[test]
    fn advanced_project_maps_to_runtime_without_legacy_fallback() {
        let mut project = Project::default();
        project.options.backup_directory = "crispawn/archive".into();
        project.options.startup_mode = "menu".into();
        project.options.failure_action = "stay".into();
        project.options.log_policy = "on_error".into();
        project.options.log_sync_interval_ms = 500;
        project.options.initial_profile = "high_compression".into();
        project.options.io_policy.transient_retries = 5;
        project.options.verify_after_write = false;
        project.options.probe_interval_ms = 1000;
        let runtime = image_settings(&project).unwrap()["runtime"].clone();
        assert!(crate::plan(&project).is_err());
        assert_eq!(
            runtime["destination"]["backup_directory"],
            "crispawn/archive"
        );
        assert_eq!(runtime["startup"], json!({"mode": "menu"}));
        assert_eq!(runtime["failure"]["action"], "stay");
        assert_eq!(runtime["logging"]["policy"], "on_error");
        assert_eq!(runtime["logging"]["sync_interval_ms"], 500);
        assert_eq!(runtime["processing"]["initial_profile"], "high_compression");
        assert_eq!(runtime["processing"]["io_policy"]["transient_retries"], 5);
        assert_eq!(runtime["processing"]["verify_after_write"], false);
        assert_eq!(runtime["diagnostics"]["probe_interval_ms"], 1000);
    }

    /// The live.json of a released ISO, with keys the Builder does not manage.
    pub(crate) fn embedded_with_unknown_keys() -> Value {
        json!({
            "kind": "crispawn.live",
            "schema_version": 2,
            "sources": {"mode": "all_internal"},
            "destination": {
                "kind": "usb_disk",
                "filesystem": "ntfs",
                "volume": {"mode": "boot_disk_data"},
                "backup_directory": "crispawn/backups",
            },
            "startup": {"mode": "auto_copy", "delay_seconds": 10},
            "completion": {"action": "poweroff", "delay_seconds": 5},
            "ui": {"mode": "gui", "language": "ja", "theme": "dark"},
            "logging": {"policy": "always", "sync_interval_ms": 0, "max_files": 9},
            "processing": {
                "mode": "auto",
                "initial_profile": "balanced",
                "io_policy": {
                    "no_progress_seconds": 180,
                    "failure_grace_seconds": 5,
                    "shutdown_grace_seconds": 20,
                    "transient_retries": 3,
                    "retry_delay_ms": 100,
                    "queue_depth": 4,
                },
                "slow_destination": {"threshold_mib_s": 20, "action": "warn"},
                "restore_device_io": {"direct": true, "block_bytes": 1_048_576},
            },
            "network": {"mode": "none"},
            "diagnostics": {"probe_interval_ms": 250, "console_shell": true},
            "experimental": {"flags": ["a", "b"]},
        })
    }

    #[test]
    fn gui_settings_overlay_the_embedded_runtime_and_keep_unknown_keys() {
        let embedded = embedded_with_unknown_keys();
        let mut project = Project {
            language: Language::English,
            start_seconds: 45,
            ..Project::default()
        };
        project.options.probe_interval_ms = 1000;
        project.options.io_policy.transient_retries = 5;
        let runtime = image_settings_over(Some(&embedded), &project).unwrap()["runtime"].clone();

        let mut expected = embedded.clone();
        expected["ui"]["language"] = json!("en");
        expected["startup"]["delay_seconds"] = json!(45);
        expected["diagnostics"]["probe_interval_ms"] = json!(1000);
        expected["processing"]["io_policy"]["transient_retries"] = json!(5);
        assert_eq!(runtime, expected);
        assert_eq!(runtime["diagnostics"]["console_shell"], true);
        assert_eq!(runtime["processing"]["slow_destination"]["action"], "warn");
        assert_eq!(runtime["processing"]["restore_device_io"]["direct"], true);
        assert_eq!(runtime["processing"]["io_policy"]["queue_depth"], 4);

        // Unchanged GUI defaults leave the embedded runtime exactly as it was,
        // apart from the start delay the GUI always sets.
        let unchanged = Project {
            start_seconds: 10,
            ..Project::default()
        };
        let runtime = image_settings_over(Some(&embedded), &unchanged).unwrap()["runtime"].clone();
        assert_eq!(runtime, embedded);
    }

    #[test]
    fn gui_choices_drop_only_the_fields_they_make_stale() {
        let mut embedded = embedded_with_unknown_keys();
        embedded["failure"] = json!({"action": "stay", "note": "kept"});
        embedded["processing"]["verify_after_write"] = json!(false);
        embedded["sources"] = json!({"mode": "selected_ids", "ids": ["x"], "hint": "kept"});
        embedded["network"] = json!({"mode": "wifi", "ssid": "lab"});
        let mut project = Project::default();
        project.options.startup_mode = "menu".into();
        project.completion = Completion::Stay;
        let runtime = image_settings_over(Some(&embedded), &project).unwrap()["runtime"].clone();
        assert_eq!(runtime["startup"], json!({"mode": "menu"}));
        assert_eq!(runtime["completion"], json!({"action": "stay"}));
        assert_eq!(runtime["failure"], json!({"note": "kept"}));
        assert!(runtime["processing"].get("verify_after_write").is_none());
        assert_eq!(
            runtime["sources"],
            json!({"mode": "all_internal", "hint": "kept"})
        );
        assert_eq!(runtime["network"], json!({"mode": "none"}));
        assert_eq!(runtime["diagnostics"]["console_shell"], true);

        // A failure object with nothing else in it goes away with its action.
        embedded["failure"] = json!({"action": "stay"});
        let runtime = image_settings_over(Some(&embedded), &project).unwrap()["runtime"].clone();
        assert!(runtime.get("failure").is_none());
    }

    #[test]
    fn foreign_or_non_usb_embedded_runtimes_fall_back_to_defaults() {
        let defaults = image_settings(&Project::default()).unwrap();
        for embedded in [
            json!({"schema_version": 1, "diagnostics": {"console_shell": true}}),
            json!({"kind": "crispawn.live", "schema_version": 3}),
            json!("not an object"),
        ] {
            assert_eq!(
                image_settings_over(Some(&embedded), &Project::default()).unwrap(),
                defaults
            );
        }
        let mut embedded = embedded_with_unknown_keys();
        embedded["destination"] = json!({"kind": "smb", "share": "//server/backups"});
        let runtime =
            image_settings_over(Some(&embedded), &Project::default()).unwrap()["runtime"].clone();
        assert_eq!(runtime["destination"], defaults["runtime"]["destination"]);
        assert_eq!(runtime["diagnostics"]["console_shell"], true);
    }
}
