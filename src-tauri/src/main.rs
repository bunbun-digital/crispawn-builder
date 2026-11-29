// Copyright (c) 2026 bunbun-digital and contributors. SPDX-License-Identifier: Apache-2.0
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use std::path::{Path, PathBuf};
use std::sync::Mutex;

use crispawn_builder_core::efi::{self, LocalIso};
use crispawn_builder_core::image::{self, ReleaseSupport, Writer};
use crispawn_builder_core::release;
use crispawn_builder_core::usb::{self, DataSummary, EjectOutcome, InternalDisk, UsbDisk};
use crispawn_builder_core::{Completion, Language, Project, RuntimeOptions, validate_project};
use serde::{Deserialize, Serialize};
use tauri::{Emitter, Manager};
use tauri_plugin_dialog::DialogExt;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Settings {
    source_ids: Vec<String>,
    language: SettingsLanguage,
    start_seconds: u32,
    poweroff_seconds: Option<u32>,
    options: RuntimeOptions,
}

#[derive(Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
enum SettingsLanguage {
    Ja,
    En,
}

impl Settings {
    fn project(self) -> Project {
        Project {
            source_ids: self.source_ids,
            language: match self.language {
                SettingsLanguage::Ja => Language::Japanese,
                SettingsLanguage::En => Language::English,
            },
            start_seconds: self.start_seconds,
            completion: self
                .poweroff_seconds
                .map_or(Completion::Stay, |seconds| Completion::PowerOff { seconds }),
            options: self.options,
        }
    }
}

/// A local ISO the user chose and the GUI already verified; it is verified again before use.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct LocalIsoChoice {
    path: PathBuf,
    sha256: String,
}

/// The base ISO for this run: the latest GitHub release, or a verified local file.
struct BaseIso {
    path: PathBuf,
    sha256: String,
    version: String,
    local: bool,
}

fn base_iso(
    app: &tauri::AppHandle,
    local: Option<LocalIsoChoice>,
    last_percent: u8,
) -> Result<BaseIso, String> {
    usb_progress(app, "checkingRelease", 0);
    if let Some(choice) = local {
        let verified = efi::verify_local_iso(&choice.path)?;
        if !verified.sha256.eq_ignore_ascii_case(&choice.sha256) {
            return Err("The local ISO changed after it was selected. Select it again.".into());
        }
        return Ok(BaseIso {
            path: verified.path,
            sha256: verified.sha256,
            version: verified.support.tag,
            local: true,
        });
    }
    let latest = release::latest_iso(|percent| {
        usb_progress(
            app,
            "downloadingIso",
            2 + (u16::from(percent) * u16::from(last_percent - 2) / 100) as u8,
        )
    })?;
    eprintln!(
        "Using CRISPAWN release {} ({})",
        latest.tag,
        if latest.downloaded {
            "downloaded"
        } else {
            "cached"
        }
    );
    Ok(BaseIso {
        path: latest.path,
        sha256: latest.sha256,
        version: latest.tag,
        local: false,
    })
}

#[tauri::command]
fn plan_settings(settings: Settings) -> Result<String, String> {
    crispawn_builder_core::runtime::preview(&settings.project())
}

#[tauri::command]
async fn usb_disks() -> Result<Vec<UsbDisk>, String> {
    tauri::async_runtime::spawn_blocking(usb::list_usb)
        .await
        .map_err(|error| error.to_string())?
}

#[tauri::command]
async fn internal_disks() -> Result<Vec<InternalDisk>, String> {
    tauri::async_runtime::spawn_blocking(usb::list_internal)
        .await
        .map_err(|error| error.to_string())?
}

#[tauri::command]
async fn release_support() -> Result<ReleaseSupport, String> {
    tauri::async_runtime::spawn_blocking(|| {
        let latest = release::latest_iso(|_| {})?;
        image::release_support(&latest.path, latest.tag)
    })
    .await
    .map_err(|error| error.to_string())?
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct UsbWritten {
    release_version: String,
    /// ESP settings files from an earlier setup that would have overridden the
    /// settings embedded in the ISO; the writer removed them.
    removed_esp_settings: Vec<String>,
    /// The data volume was marked dirty; only the boot partition was written.
    ntfs_dirty: bool,
}

/// Pick an ISO file on this PC and verify it like `efi-extract`. None when cancelled.
#[tauri::command]
async fn choose_local_iso(app: tauri::AppHandle) -> Result<Option<LocalIso>, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let Some(file) = app
            .dialog()
            .file()
            .add_filter("CRISPAWN ISO", &["iso"])
            .blocking_pick_file()
        else {
            return Ok(None);
        };
        let path = file.into_path().map_err(|error| error.to_string())?;
        efi::verify_local_iso(&path).map(Some)
    })
    .await
    .map_err(|error| error.to_string())?
}

/// A USB write that is staged and waits for the user's confirmation in the GUI.
struct PreparedUsb {
    _staging: tempfile::TempDir,
    staged_iso: PathBuf,
    efi_dir: PathBuf,
    expected: String,
    disk: UsbDisk,
    reinitialize: bool,
    version: String,
}

#[derive(Default)]
struct PendingUsb(Mutex<Option<PreparedUsb>>);

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct UsbPlan {
    /// "update" keeps the NTFS data area; "initialize" and "reinitialize" erase the disk.
    mode: &'static str,
    release_version: String,
    local_iso: bool,
    disk_name: String,
    disk_number: u32,
    size_bytes: u64,
    serial_number: String,
    label_changed: bool,
    data: Option<DataSummary>,
    data_error: Option<String>,
}

fn usb_mode(disk: &UsbDisk, reinitialize: bool) -> Result<&'static str, String> {
    if disk.prepared && !reinitialize {
        return Ok("update");
    }
    if disk.crispawn_data && !reinitialize {
        return Err("USB_CRISPAWN_DATA_PRESENT".into());
    }
    Ok(if disk.crispawn_data {
        "reinitialize"
    } else {
        "initialize"
    })
}

#[tauri::command]
async fn prepare_usb(
    app: tauri::AppHandle,
    disk: UsbDisk,
    reinitialize_usb: bool,
    settings: Settings,
    pc_mode: String,
    selected_disk_numbers: Vec<u32>,
    local_iso: Option<LocalIsoChoice>,
) -> Result<UsbPlan, String> {
    tauri::async_runtime::spawn_blocking(move || {
        app.state::<PendingUsb>().0.lock().map_err(|error| error.to_string())?.take();
        let project = settings.project();
        validate_project(&project)?;
        match pc_mode.as_str() {
            "local" => {
                let internal = usb::list_internal()?;
                let mut all: Vec<_> = internal.iter().map(|disk| disk.disk_number).collect();
                let mut selected = selected_disk_numbers;
                all.sort_unstable();
                selected.sort_unstable();
                selected.dedup();
                if all.is_empty() || selected != all {
                    return Err("This ISO selects all internal disks. Choose all disks or use a release with verified Linux disk IDs.".into());
                }
            }
            "other" => {}
            _ => return Err("Invalid PC selection".into()),
        }
        let mode = usb_mode(&disk, reinitialize_usb)?;
        let base = base_iso(&app, local_iso, 10)?;
        let staging = tempfile::tempdir().map_err(|error| error.to_string())?;
        usb_progress(&app, "checkingIso", 11);
        let size = std::fs::metadata(&base.path).map_err(|error| error.to_string())?.len();
        if size == 0 || size >= 100_000_000 {
            return Err("The ISO must be smaller than 100 MB.".into());
        }
        let base_copy = staging.path().join("base.iso");
        std::fs::copy(&base.path, &base_copy).map_err(|error| error.to_string())?;
        if !Writer::base_digest(&base_copy)?.eq_ignore_ascii_case(&base.sha256) {
            return Err("The ISO changed while preparing the USB".into());
        }
        usb_progress(&app, "configuringIso", 12);
        let staged_iso = staging.path().join("configured.iso");
        Writer::new().configure(&project, &base_copy, &staged_iso, &base.sha256)?;
        let efi_dir = staging.path().join("efi");
        let progress = |percent: u8| usb_progress(&app, "extractingEfi", 13 + percent / 4);
        // A local ISO keeps the pinned-boot-file check of `efi-extract`.
        let expected = if base.local {
            efi::extract_for_iso(&staged_iso, &efi_dir, progress)?
        } else {
            efi::extract_for_github_iso(&staged_iso, &efi_dir, progress)?
        };
        usb_progress(&app, "awaitingConfirmation", 16);
        let (data, data_error) = if disk.crispawn_data {
            match usb::data_summary(&disk) {
                Ok(summary) => (Some(summary), None),
                Err(error) => (None, Some(error)),
            }
        } else {
            (None, None)
        };
        let plan = UsbPlan {
            mode,
            release_version: base.version.clone(),
            local_iso: base.local,
            disk_name: disk.friendly_name.clone(),
            disk_number: disk.disk_number,
            size_bytes: disk.size_bytes,
            serial_number: disk.serial_number.clone(),
            label_changed: disk.label_changed,
            data,
            data_error,
        };
        *app.state::<PendingUsb>().0.lock().map_err(|error| error.to_string())? = Some(PreparedUsb {
            _staging: staging,
            staged_iso,
            efi_dir,
            expected,
            disk,
            reinitialize: reinitialize_usb,
            version: base.version,
        });
        Ok(plan)
    })
    .await
    .map_err(|error| error.to_string())?
}

/// Write the staged USB after the user chose to write it in the confirmation dialog.
/// The writer still re-checks the disk identity before it changes anything.
#[tauri::command]
async fn write_usb(app: tauri::AppHandle) -> Result<UsbWritten, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let prepared = app
            .state::<PendingUsb>()
            .0
            .lock()
            .map_err(|error| error.to_string())?
            .take()
            .ok_or("No USB write is waiting for confirmation.")?;
        let nonce = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_err(|error| error.to_string())?
            .as_nanos();
        let report = std::env::temp_dir().join(format!("crispawn-usb-{nonce}"));
        let installed = usb::install_selected(
            &prepared.staged_iso,
            &prepared.efi_dir,
            &prepared.expected,
            &prepared.disk,
            prepared.reinitialize,
            &report,
            |progress| {
                let _ = app.emit("usb-write-progress", progress);
            },
        )?;
        Ok(UsbWritten {
            release_version: prepared.version,
            removed_esp_settings: installed.removed_esp_settings,
            ntfs_dirty: installed.ntfs_dirty,
        })
    })
    .await
    .map_err(|error| error.to_string())?
}

#[tauri::command]
fn cancel_usb(app: tauri::AppHandle) -> Result<(), String> {
    app.state::<PendingUsb>()
        .0
        .lock()
        .map_err(|error| error.to_string())?
        .take();
    Ok(())
}

/// Ejects the USB disk the GUI wrote, like Safely Remove Hardware.
#[tauri::command]
async fn eject_usb(disk: UsbDisk) -> Result<EjectOutcome, String> {
    tauri::async_runtime::spawn_blocking(move || usb::eject_usb(&disk))
        .await
        .map_err(|error| error.to_string())?
}

fn usb_progress(app: &tauri::AppHandle, phase: &str, percent: u8) {
    let _ = app.emit(
        "usb-write-progress",
        usb::UsbProgress {
            phase: phase.to_owned(),
            percent,
        },
    );
}

#[tauri::command]
async fn save_iso(
    app: tauri::AppHandle,
    settings: Settings,
    local_iso: Option<LocalIsoChoice>,
) -> Result<bool, String> {
    let writer = Writer::new();
    let project = settings.project();
    validate_project(&project)?;
    tauri::async_runtime::spawn_blocking(move || {
        let Some(output) = app
            .dialog()
            .file()
            .add_filter("Configured ISO", &["iso"])
            .set_file_name("crispawn.iso")
            .blocking_save_file()
        else {
            return Ok(false);
        };
        let output = output.into_path().map_err(|error| error.to_string())?;
        let base = base_iso(&app, local_iso, 15)?;
        usb_progress(&app, "configuringIso", 20);
        writer.configure(&project, Path::new(&base.path), &output, &base.sha256)?;
        usb_progress(&app, "complete", 100);
        Ok(true)
    })
    .await
    .map_err(|error| error.to_string())?
}

#[tauri::command]
fn exit_builder(app: tauri::AppHandle) {
    app.exit(0);
}

fn main() {
    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .manage(PendingUsb::default())
        .invoke_handler(tauri::generate_handler![
            plan_settings,
            usb_disks,
            internal_disks,
            release_support,
            choose_local_iso,
            prepare_usb,
            write_usb,
            cancel_usb,
            eject_usb,
            save_iso,
            exit_builder
        ])
        .run(tauri::generate_context!())
        .expect("could not launch CRISPAWN Builder");
}

#[cfg(test)]
mod tests {
    use super::*;

    fn disk(prepared: bool, crispawn_data: bool) -> UsbDisk {
        UsbDisk {
            disk_number: 5,
            friendly_name: "USB HDD".into(),
            unique_id: "ID".into(),
            disk_path: "PATH".into(),
            serial_number: "SERIAL".into(),
            size_bytes: 3_000_592_982_016,
            drive_letter: None,
            layout_stamp: "GPT|".into(),
            prepared,
            label_changed: false,
            crispawn_data,
            untrusted_backups: 0,
            marker_warnings: 0,
            eligible: true,
            issue: None,
        }
    }

    #[test]
    fn prepared_disk_is_updated_unless_reinitialization_is_chosen() {
        assert_eq!(usb_mode(&disk(true, true), false).unwrap(), "update");
        assert_eq!(usb_mode(&disk(true, true), true).unwrap(), "reinitialize");
        assert_eq!(usb_mode(&disk(false, false), false).unwrap(), "initialize");
    }

    #[test]
    fn crispawn_data_outside_the_prepared_layout_needs_reinitialization() {
        assert!(usb_mode(&disk(false, true), false).is_err());
        assert_eq!(usb_mode(&disk(false, true), true).unwrap(), "reinitialize");
    }

    #[test]
    fn erasing_plan_names_the_disk_and_asks_for_no_typed_value() {
        let disk = disk(false, false);
        let plan = UsbPlan {
            mode: usb_mode(&disk, false).unwrap(),
            release_version: "v1".into(),
            local_iso: false,
            disk_name: disk.friendly_name.clone(),
            disk_number: disk.disk_number,
            size_bytes: disk.size_bytes,
            serial_number: disk.serial_number.clone(),
            label_changed: false,
            data: None,
            data_error: None,
        };
        let json = serde_json::to_value(&plan).unwrap();
        assert_eq!(json["mode"], "initialize");
        assert_eq!(json["diskName"], "USB HDD");
        assert_eq!(json["diskNumber"], 5);
        assert_eq!(json["sizeBytes"], 3_000_592_982_016u64);
        assert_eq!(json["serialNumber"], disk.serial_number.as_str());
        assert!(json.get("confirmationText").is_none());
    }
}
