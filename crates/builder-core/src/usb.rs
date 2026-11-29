// Copyright (c) 2026 bunbun-digital and contributors. SPDX-License-Identifier: Apache-2.0
//! Inventory USB bus disks and install a verified ISO on the selected device.

use std::fs;
use std::path::Path;
use std::process::Command;
use std::thread;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::image::Writer;

const HELPER: &str = include_str!("usb_writer.ps1");
const MIN_USB_BYTES: u64 = 512 * 1024 * 1024;
/// CRISPAWN's grub.cfg with boot fallbacks (contract grub-fallback v1): find the ESP by FAT
/// serial, then by the media marker, then by GRUB's own root, and show a failure menu.
/// Byte-exact copy of the published grub.cfg.template; the writer fills in both UUIDs.
const GRUB_FALLBACK_TEMPLATE: &str = include_str!("../assets/grub-fallback-v1.cfg.template");
/// The release capability that declares the fallback layout.
/// Named by CRISPAWN (contract grub-fallback v1); listed in `capabilities` of release-capabilities.json.
pub const GRUB_FALLBACK_CAPABILITY: &str = "boot.grub_fallback_v1";

/// The grub.cfg template to send to the writer: the fallback layout when the ISO declares
/// it, otherwise none, and the writer keeps the legacy grub.cfg.
fn grub_template(capabilities: &[String]) -> Option<&'static str> {
    capabilities
        .iter()
        .any(|capability| capability == GRUB_FALLBACK_CAPABILITY)
        .then_some(GRUB_FALLBACK_TEMPLATE)
}

/// The warning a boot ISO update records when the data volume was already marked dirty.
pub const NTFS_DIRTY_WARNING: &str = "USB_NTFS_DIRTY_CONTINUED";

/// A finished USB write.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct UsbInstalled {
    /// ESP settings files the writer removed because they would override the ISO settings.
    pub removed_esp_settings: Vec<String>,
    /// The boot ISO update found the data volume marked dirty, wrote only the ESP and left
    /// the mark for CRISPAWN's startup check.
    pub ntfs_dirty: bool,
}

/// A dirty data volume is accepted only for a boot ISO update, with its warning; otherwise
/// result.json must report a clean volume before and after the write.
fn check_ntfs_dirty(result: &Value, preserving: bool) -> Result<bool, String> {
    let warnings = result["warnings"]
        .as_array()
        .ok_or("USB result verification failed")?;
    match (&result["ntfs_dirty"], &result["ntfs_dirty_after"]) {
        (Value::Bool(false), Value::Bool(false)) if warnings.is_empty() => Ok(false),
        (Value::Bool(true), Value::Bool(_))
            if preserving && warnings.as_slice() == [json!(NTFS_DIRTY_WARNING)] =>
        {
            Ok(true)
        }
        _ => Err("USB result verification failed".into()),
    }
}

/// result.json must report the layout that was requested, and for the fallback layout the
/// marker named after this disk's NTFS serial.
fn check_grub_layout(result: &Value, fallback: bool) -> Result<(), String> {
    let data_uuid = result["data_uuid"].as_str().unwrap_or_default();
    let ok = if fallback {
        result["grub_layout"] == "fallback_v1"
            && data_uuid.len() == 16
            && data_uuid
                .bytes()
                .all(|byte| byte.is_ascii_digit() || (b'A'..=b'F').contains(&byte))
            && result["media_marker"] == format!("crispawn-media-{data_uuid}.id").as_str()
    } else {
        result["grub_layout"] == "legacy" && result["media_marker"].is_null()
    };
    if ok {
        Ok(())
    } else {
        Err("USB result does not record the expected GRUB layout".into())
    }
}

/// Read-only PowerShell helpers shared by the USB inventory and the data summary.
/// A volume is recognized as CRISPAWN by its label or by a crispawn\ or
/// perfect-backup\ directory at its root. A data volume that cannot be read, after
/// retries, is reported as undetermined rather than as free to initialize.
const INSPECT: &str = r#"
$ErrorActionPreference = 'Stop'
$MsrType = '{e3c9e316-0b5c-4db8-817d-f92df00215ae}'
$EspType = '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
$DataType = '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'
# Standard output uses the console code page; escape the rest so the JSON stays ASCII.
# Names and localized error messages can hold any character.
function ConvertTo-AsciiJson([Parameter(ValueFromPipeline)][string]$json) {
    process { [regex]::Replace($json, '[^\x00-\x7F]', { param($m) '\u{0:x4}' -f [int][char]$m.Value }) }
}
function Get-LayoutStamp($disk, $parts) {
    return [string]$disk.PartitionStyle + '|' + (($parts | ForEach-Object {
        [string]$_.PartitionNumber + ':' + [string]$_.Offset + ':' + [string]$_.Size + ':' + [string]$_.GptType + ':' + [string]$_.MbrType
    }) -join '|')
}
function Get-VolumeWithRetry($partition) {
    for ($attempt = 0; $attempt -lt 3; $attempt++) {
        $volume = Get-Volume -Partition $partition -ErrorAction SilentlyContinue
        if ($volume) { return $volume }
        Start-Sleep -Milliseconds 400
    }
    return $null
}
# 'label', 'directory', 'none', or 'unknown' when an NTFS root cannot be read.
function Get-CrispawnVolumeState($volume) {
    if ([string]$volume.FileSystem -ne 'NTFS') { return 'none' }
    if ([string]$volume.FileSystemLabel -in @('CRISPAWN','PERFECTBACKUP')) { return 'label' }
    try {
        if (!$volume.Path) { return 'unknown' }
        $names = @([IO.Directory]::GetFileSystemEntries([string]$volume.Path) | ForEach-Object { [IO.Path]::GetFileName($_) })
    } catch { return 'unknown' }
    if (@($names | Where-Object { $_ -in @('crispawn','perfect-backup') }).Count -gt 0) { return 'directory' }
    return 'none'
}
# Fixed USB disks initialized by Windows carry a Microsoft Reserved partition first.
function Get-LayoutParts($disk, $parts) {
    $layoutParts = @($parts)
    if ($layoutParts.Count -eq 3 -and $layoutParts[0].GptType -ieq $MsrType -and $layoutParts[0].Size -le 128MB) {
        $layoutParts = @($layoutParts[1], $layoutParts[2])
    }
    if ($disk.PartitionStyle -eq 'GPT' -and $layoutParts.Count -eq 2 -and
        $layoutParts[0].GptType -ieq $EspType -and $layoutParts[0].Size -eq 256MB -and
        $layoutParts[1].GptType -ieq $DataType) {
        return $layoutParts
    }
    return $null
}
function Test-DataPartition($part) {
    return [string]$part.GptType -ieq $DataType -or [string]$part.MbrType -eq '7'
}
function Get-CrispawnDiskState($disk, $parts) {
    $state = [ordered]@{ prepared = $false; labelChanged = $false; crispawnData = $false; undetermined = $false; volume = $null; partition = $null }
    $layoutParts = Get-LayoutParts $disk $parts
    foreach ($part in @($parts | Where-Object { Test-DataPartition $_ })) {
        $volume = Get-VolumeWithRetry $part
        $kind = if ($volume) { Get-CrispawnVolumeState $volume } else { 'unknown' }
        if ($kind -eq 'unknown') { $state.undetermined = $true; continue }
        if ($kind -eq 'none') { continue }
        $state.crispawnData = $true
        if (!$state.volume) { $state.volume = $volume; $state.partition = $part }
        if ($layoutParts -and $part.PartitionNumber -eq $layoutParts[1].PartitionNumber) {
            $state.prepared = $true
            $state.labelChanged = $kind -eq 'directory'
            $state.volume = $volume
            $state.partition = $part
        }
    }
    return $state
}
"#;

/// The writer's backup inventory section: backup sets, CRISPAWN's untrusted-backup
/// markers, and the listing an ISO-only update keeps. Reused here so the USB list, the
/// confirmation and the writer judge markers alike.
fn inventory_section() -> &'static str {
    const BEGIN: &str = "# BEGIN backup-inventory";
    const END: &str = "# END backup-inventory";
    let start = HELPER.find(BEGIN).expect("writer backup inventory section");
    let end = HELPER[start..]
        .find(END)
        .expect("writer backup inventory section end")
        + start;
    &HELPER[start..end + END.len()]
}

fn inspect_script(body: &str) -> String {
    format!("{INSPECT}\n{}\n{body}", inventory_section())
}

/// Converts the inventory of a CRISPAWN volume to `DataSummary` JSON.
const SUMMARY: &str = r#"
function ConvertTo-DataSummaryJson($volume) {
    $inventory = Get-BackupInventory ([string]$volume.Path)
    return [pscustomobject]@{
        volumeLabel = [string]$volume.FileSystemLabel
        volumeBytes = [UInt64]$volume.Size
        freeBytes = [UInt64]$volume.SizeRemaining
        backupCount = [UInt64]$inventory.backup_count
        backupBytes = [UInt64]$inventory.backup_bytes
        backupSets = @($inventory.backup_sets | ForEach-Object {
            [pscustomobject]@{ name = [string]$_.name; untrusted = [bool]$_.untrusted; markers = @($_.markers) }
        })
        untrustedBackupCount = [UInt64]$inventory.untrusted_backup_count
        markerWarnings = @($inventory.marker_warnings)
    } | ConvertTo-Json -Depth 5 -Compress | ConvertTo-AsciiJson
}
"#;

#[derive(Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PreparedUsbDisk {
    pub disk_number: u32,
    pub friendly_name: String,
    pub unique_id: String,
    pub size_bytes: u64,
    pub drive_letter: Option<String>,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UsbDisk {
    pub disk_number: u32,
    pub friendly_name: String,
    pub unique_id: String,
    pub disk_path: String,
    pub serial_number: String,
    pub size_bytes: u64,
    pub drive_letter: Option<String>,
    pub layout_stamp: String,
    /// The CRISPAWN layout: only the boot ISO is replaced and the NTFS data area is kept.
    pub prepared: bool,
    /// Prepared, but the NTFS label was renamed; recognized by its data directory.
    pub label_changed: bool,
    /// Some NTFS volume on this disk carries a CRISPAWN label or data directory.
    /// Erasing such a disk needs explicit reinitialization.
    pub crispawn_data: bool,
    /// Backup sets named by a CRISPAWN untrusted-backup marker (readback mismatch).
    #[serde(default)]
    pub untrusted_backups: u64,
    /// Markers that could not be read; their sets are counted as untrusted.
    #[serde(default)]
    pub marker_warnings: u64,
    pub eligible: bool,
    pub issue: Option<String>,
}

/// The NTFS data area as read at confirmation time, without mounting or writing.
#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DataSummary {
    pub volume_label: String,
    pub volume_bytes: u64,
    pub free_bytes: u64,
    pub backup_count: u64,
    pub backup_bytes: u64,
    pub backup_sets: Vec<BackupSet>,
    /// Sets named by a marker in crispawn\untrusted\: CRISPAWN's readback after an RO
    /// remount did not match what it wrote, so their data must not be relied on.
    pub untrusted_backup_count: u64,
    /// One entry per marker that could not be read or is inconsistent.
    pub marker_warnings: Vec<String>,
}

/// One entry of crispawn\backups\ and the untrusted-backup markers that name it.
#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BackupSet {
    pub name: String,
    pub untrusted: bool,
    pub markers: Vec<String>,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct InternalDisk {
    pub disk_number: u32,
    pub friendly_name: String,
    pub size_bytes: u64,
    pub bus_type: String,
}

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
pub struct UsbProgress {
    pub phase: String,
    pub percent: u8,
}

pub fn list_internal() -> Result<Vec<InternalDisk>, String> {
    if !cfg!(windows) {
        return Err("Disk enumeration requires Windows".into());
    }
    let script = r#"$items = @(Get-Disk | Where-Object { $_.BusType -in @('NVMe','SATA','SAS','RAID','ATA','SCSI') -and -not $_.IsOffline } | ForEach-Object { [pscustomobject]@{ diskNumber = [int]$_.Number; friendlyName = [string]$_.FriendlyName; sizeBytes = [UInt64]$_.Size; busType = [string]$_.BusType } }); ConvertTo-Json -InputObject $items -Compress"#;
    let result = Command::new(r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe")
        .args(["-NoProfile", "-NonInteractive", "-Command", script])
        .output()
        .map_err(|e| e.to_string())?;
    if !result.status.success() {
        return Err("Could not enumerate internal disks".into());
    }
    serde_json::from_slice(&result.stdout).map_err(|_| "Invalid internal disk inventory".into())
}

pub fn list_prepared() -> Result<Vec<PreparedUsbDisk>, String> {
    Ok(list_usb()?
        .into_iter()
        .filter(|disk| disk.prepared && disk.eligible)
        .map(|disk| PreparedUsbDisk {
            disk_number: disk.disk_number,
            friendly_name: disk.friendly_name,
            unique_id: disk.unique_id,
            size_bytes: disk.size_bytes,
            drive_letter: disk.drive_letter,
        })
        .collect())
}

pub fn list_usb() -> Result<Vec<UsbDisk>, String> {
    if !cfg!(windows) {
        return Err("USB enumeration requires Windows".into());
    }
    // Read-only inventory. BusType USB includes USB HDDs and SSDs as well as flash media.
    // The elevated helper rechecks identity, layout and safety state before mutation.
    let script = inspect_script(
        r#"
$items = @(Get-Disk | Where-Object { $_.BusType -eq 'USB' } | ForEach-Object {
    $disk = $_
    $parts = @(Get-Partition -DiskNumber $disk.Number -ErrorAction SilentlyContinue | Sort-Object PartitionNumber)
    $letters = @($parts | ForEach-Object { Get-Volume -Partition $_ -ErrorAction SilentlyContinue } | Where-Object DriveLetter | ForEach-Object { [string]$_.DriveLetter + ':' })
    $state = Get-CrispawnDiskState $disk $parts
    $issue = $null
    if ($disk.IsBoot -or $disk.IsSystem) { $issue = 'system' }
    elseif ($disk.IsOffline) { $issue = 'offline' }
    elseif ($disk.IsReadOnly) { $issue = 'readOnly' }
    elseif ($disk.Size -lt 536870912) { $issue = 'tooSmall' }
    elseif (!$disk.Path -and !$disk.UniqueId -and !$disk.SerialNumber) { $issue = 'noIdentity' }
    elseif ($state.undetermined) { $issue = 'undetermined' }
    $untrustedBackups = 0
    $markerWarnings = 0
    if ($state.volume -and $state.volume.Path) {
        try {
            $trust = Get-BackupTrust ([string]$state.volume.Path)
            $untrustedBackups = [int]$trust.untrusted_backup_count
            $markerWarnings = @($trust.marker_warnings).Count
        } catch { $markerWarnings = 1 }
    }
    [pscustomobject]@{
        diskNumber = [int]$disk.Number; friendlyName = [string]$disk.FriendlyName
        uniqueId = [string]$disk.UniqueId; diskPath = [string]$disk.Path
        serialNumber = [string]$disk.SerialNumber; sizeBytes = [UInt64]$disk.Size
        driveLetter = if ($letters.Count) { $letters -join ', ' } else { $null }
        layoutStamp = (Get-LayoutStamp $disk $parts); prepared = [bool]$state.prepared
        labelChanged = [bool]$state.labelChanged; crispawnData = [bool]$state.crispawnData
        untrustedBackups = $untrustedBackups; markerWarnings = $markerWarnings
        eligible = !$issue; issue = $issue
    }
}); ConvertTo-Json -InputObject $items -Compress | ConvertTo-AsciiJson
"#,
    );
    let result = Command::new(r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe")
        .args(["-NoProfile", "-NonInteractive", "-Command", &script])
        .output()
        .map_err(|e| e.to_string())?;
    if !result.status.success() {
        return Err(format!(
            "Could not enumerate USB disks: {}",
            String::from_utf8_lossy(&result.stderr)
        ));
    }
    serde_json::from_slice(&result.stdout).map_err(|_| "Invalid USB inventory".into())
}

/// Count the backups on a disk's CRISPAWN NTFS volume and read its usage, read-only.
/// Fails when the disk changed since it was listed or holds no CRISPAWN volume.
pub fn data_summary(disk: &UsbDisk) -> Result<DataSummary, String> {
    if !cfg!(windows) {
        return Err("USB inspection requires Windows".into());
    }
    let identity = serde_json::to_string(&json!({
        "number": disk.disk_number,
        "unique_id": disk.unique_id,
        "layout": disk.layout_stamp,
    }))
    .map_err(|e| e.to_string())?;
    let body = format!(
        "$target = '{}' | ConvertFrom-Json\n{SUMMARY}{}",
        identity.replace('\'', "''"),
        r#"
$disk = Get-Disk -Number ([int]$target.number)
$parts = @(Get-Partition -DiskNumber $disk.Number -ErrorAction SilentlyContinue | Sort-Object PartitionNumber)
if ([string]$disk.UniqueId -cne [string]$target.unique_id -or (Get-LayoutStamp $disk $parts) -cne [string]$target.layout) {
    throw 'Selected USB identity or layout changed. Refresh the USB list.'
}
$state = Get-CrispawnDiskState $disk $parts
if ($state.undetermined -or !$state.volume) { throw 'The CRISPAWN data volume could not be read.' }
ConvertTo-DataSummaryJson $state.volume
"#
    );
    let script = inspect_script(&body);
    let result = Command::new(r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe")
        .args(["-NoProfile", "-NonInteractive", "-Command", &script])
        .output()
        .map_err(|e| e.to_string())?;
    if !result.status.success() {
        return Err(format!(
            "Could not read the USB data area: {}",
            String::from_utf8_lossy(&result.stderr).trim()
        ));
    }
    serde_json::from_slice(&result.stdout).map_err(|_| "Invalid USB data summary".into())
}

/// The result of asking Windows to eject a USB disk, like Safely Remove Hardware.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct EjectOutcome {
    pub ejected: bool,
    /// The PNP_VETO_TYPE name when Windows refused, such as "OutstandingOpen".
    pub veto_type: Option<String>,
    /// What holds the disk, when Windows names it (a device or a program).
    pub veto_name: Option<String>,
}

/// Ejects the disk through the Configuration Manager (CM_Request_Device_Eject), from the
/// disk's device node up to the first removable ancestor. Needs no administrator rights.
/// Windows flushes and dismounts every volume first, and refuses while one is open.
const EJECT: &str = r#"
$disk = Get-Disk -Number ([int]$target.number) -ErrorAction Stop
if ($disk.BusType -ne 'USB' -or [string]$disk.UniqueId -cne [string]$target.unique_id -or
    [string]$disk.SerialNumber -cne [string]$target.serial_number -or [UInt64]$disk.Size -ne [UInt64]$target.size_bytes) {
    throw 'USB_EJECT_IDENTITY: The USB disk changed. Refresh the USB list.'
}
$drives = @(Get-CimInstance -ClassName Win32_DiskDrive -Filter ('Index=' + [int]$disk.Number) -ErrorAction Stop)
if ($drives.Count -ne 1 -or !$drives[0].PNPDeviceID) { throw 'USB_EJECT_DEVICE: The USB device could not be found.' }
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class CrispawnEject {
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    static extern int CM_Locate_DevNodeW(out uint devInst, string deviceId, uint flags);
    [DllImport("cfgmgr32.dll")]
    static extern int CM_Get_Parent(out uint parent, uint devInst, uint flags);
    [DllImport("cfgmgr32.dll")]
    static extern int CM_Get_DevNode_Registry_PropertyW(uint devInst, uint property, out uint type, out uint value, ref uint length, uint flags);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    static extern int CM_Request_Device_EjectW(uint devInst, out int vetoType, StringBuilder vetoName, uint nameLength, uint flags);
    const uint CM_DRP_CAPABILITIES = 0x10;
    const uint CM_DEVCAP_REMOVABLE = 0x4;
    static readonly string[] Vetoes = { "Unknown", "LegacyDevice", "PendingClose", "WindowsApp", "WindowsService",
        "OutstandingOpen", "Device", "Driver", "IllegalDeviceRequest", "InsufficientPower", "NonDisableable",
        "LegacyDriver", "InsufficientRights", "AlreadyRemoved" };
    // { ejected, vetoType, vetoName }
    public static string[] Eject(string deviceId) {
        uint node;
        int status = CM_Locate_DevNodeW(out node, deviceId, 0);
        if (status != 0) { throw new InvalidOperationException("USB_EJECT_DEVICE: CM_Locate_DevNode failed (" + status + ")."); }
        for (int depth = 0; depth < 4; depth++) {
            uint type, capabilities = 0, length = 4;
            if (CM_Get_DevNode_Registry_PropertyW(node, CM_DRP_CAPABILITIES, out type, out capabilities, ref length, 0) == 0 &&
                (capabilities & CM_DEVCAP_REMOVABLE) != 0) {
                int veto;
                StringBuilder name = new StringBuilder(512);
                status = CM_Request_Device_EjectW(node, out veto, name, (uint)name.Capacity, 0);
                if (status == 0 && veto == 0) { return new string[] { "true", null, null }; }
                string vetoType = veto >= 0 && veto < Vetoes.Length ? Vetoes[veto] : "Unknown";
                return new string[] { "false", vetoType, name.Length > 0 ? name.ToString() : null };
            }
            uint parent;
            if (CM_Get_Parent(out parent, node, 0) != 0) { break; }
            node = parent;
        }
        throw new InvalidOperationException("USB_EJECT_DEVICE: Windows does not report this USB disk as removable.");
    }
}
'@
$result = [CrispawnEject]::Eject([string]$drives[0].PNPDeviceID)
[pscustomobject]@{ ejected = $result[0] -eq 'true'; vetoType = $result[1]; vetoName = $result[2] } |
    ConvertTo-Json -Compress | ConvertTo-AsciiJson
"#;

/// Ejects the USB disk like Safely Remove Hardware. Fails when the disk changed since it
/// was listed; reports a refusal (an open file or Explorer window) as `ejected: false`.
pub fn eject_usb(disk: &UsbDisk) -> Result<EjectOutcome, String> {
    if !cfg!(windows) {
        return Err("USB ejection requires Windows".into());
    }
    let identity = serde_json::to_string(&json!({
        "number": disk.disk_number,
        "unique_id": disk.unique_id,
        "serial_number": disk.serial_number,
        "size_bytes": disk.size_bytes,
    }))
    .map_err(|e| e.to_string())?;
    let script = format!(
        "{INSPECT}\n$target = '{}' | ConvertFrom-Json\n{EJECT}",
        identity.replace('\'', "''")
    );
    let result = Command::new(r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe")
        .args(["-NoProfile", "-NonInteractive", "-Command", &script])
        .output()
        .map_err(|e| e.to_string())?;
    if !result.status.success() {
        return Err(format!(
            "Could not eject the USB disk: {}",
            String::from_utf8_lossy(&result.stderr).trim()
        ));
    }
    serde_json::from_slice(&result.stdout).map_err(|_| "Invalid USB eject result".into())
}

fn ordinary_windows_path(path: &Path) -> Result<std::path::PathBuf, String> {
    let text = path.to_string_lossy();
    if let Some(rest) = text.strip_prefix(r"\\?\") {
        if rest.starts_with("UNC\\") {
            return Err("Copy the ISO and EFI bundle to a local drive first".into());
        }
        return Ok(std::path::PathBuf::from(rest));
    }
    Ok(path.to_path_buf())
}

pub fn install_prepared(
    iso: &Path,
    efi_dir: &Path,
    expected_iso: &str,
    disk_number: u32,
    disk_unique_id: &str,
    disk_bytes: u64,
    report_dir: &Path,
    preflight: bool,
) -> Result<(), String> {
    install_prepared_with_progress(
        iso,
        efi_dir,
        expected_iso,
        disk_number,
        disk_unique_id,
        disk_bytes,
        report_dir,
        preflight,
        |_| {},
    )
}

pub fn install_prepared_with_progress(
    iso: &Path,
    efi_dir: &Path,
    expected_iso: &str,
    disk_number: u32,
    disk_unique_id: &str,
    disk_bytes: u64,
    report_dir: &Path,
    preflight: bool,
    mut on_progress: impl FnMut(UsbProgress),
) -> Result<(), String> {
    install_media(
        iso,
        efi_dir,
        expected_iso,
        disk_number,
        disk_unique_id,
        disk_bytes,
        report_dir,
        preflight,
        None,
        false,
        &mut on_progress,
    )
    .map(|_| ())
}

/// Install an ISO whose runtime settings are already embedded in its initramfs.
/// The LiveOS settings come only from the ISO: the writer removes an ESP
/// settings file that would otherwise override them, and this returns the
/// names it removed and whether the data volume was left marked dirty.
pub fn install_selected(
    iso: &Path,
    efi_dir: &Path,
    expected_iso: &str,
    disk: &UsbDisk,
    reinitialize: bool,
    report_dir: &Path,
    on_progress: impl FnMut(UsbProgress),
) -> Result<UsbInstalled, String> {
    if !disk.eligible
        || (disk.disk_path.is_empty() && disk.unique_id.is_empty() && disk.serial_number.is_empty())
    {
        return Err("Selected USB has no safe hardware identity or is unavailable".into());
    }
    let current = list_usb()?
        .into_iter()
        .find(|candidate| candidate.disk_number == disk.disk_number)
        .ok_or("Selected USB is no longer connected")?;
    if current.disk_path != disk.disk_path
        || current.unique_id != disk.unique_id
        || current.serial_number != disk.serial_number
        || current.size_bytes != disk.size_bytes
        || current.layout_stamp != disk.layout_stamp
        || current.prepared != disk.prepared
        || current.label_changed != disk.label_changed
        || current.crispawn_data != disk.crispawn_data
        || !current.eligible
    {
        return Err("Selected USB identity or layout changed. Refresh the USB list.".into());
    }
    install_media(
        iso,
        efi_dir,
        expected_iso,
        disk.disk_number,
        &disk.unique_id,
        disk.size_bytes,
        report_dir,
        false,
        Some(disk),
        reinitialize,
        on_progress,
    )
}

/// Checks that the EFI bundle was extracted from the ISO being written.
fn check_efi_bundle(boot: &Value, expected_iso: &str) -> Result<(), String> {
    if boot["kind"] != "crispawn.development_efi_files"
        && boot["kind"] != "crispawn.github_release_efi_files"
        || boot["network_driver_profile"] != "none"
        || boot["network_hardware_drivers"] != false
    {
        return Err("EFI_DIRECTORY is not a Wi-Fi-free CRISPAWN EFI bundle. \
                    Create it with `efi-extract BASE.iso EFI_DIRECTORY` or `release-efi-extract EFI_DIRECTORY`."
            .into());
    }
    let bundle_iso = boot["iso_sha256"].as_str().unwrap_or_default();
    if !bundle_iso.eq_ignore_ascii_case(expected_iso) {
        return Err(format!(
            "The EFI bundle was extracted from ISO {bundle_iso}, but ISO_SHA256 is {}. \
             Pass the base ISO used for `efi-extract` and its SHA-256. \
             A configured ISO created by `iso` cannot be written with `usb`.",
            expected_iso.to_ascii_lowercase()
        ));
    }
    Ok(())
}

/// The writer creates the report directory itself so reports never mix runs.
fn check_new_report_dir(report_dir: &Path) -> Result<(), String> {
    if report_dir.exists() {
        return Err(format!(
            "REPORT_DIR already exists: {}. Specify a path that does not exist yet; it is created for this run's report.",
            report_dir.display()
        ));
    }
    Ok(())
}

fn install_media(
    iso: &Path,
    efi_dir: &Path,
    expected_iso: &str,
    disk_number: u32,
    disk_unique_id: &str,
    disk_bytes: u64,
    report_dir: &Path,
    preflight: bool,
    selected: Option<&UsbDisk>,
    reinitialize: bool,
    mut on_progress: impl FnMut(UsbProgress),
) -> Result<UsbInstalled, String> {
    if !cfg!(windows) {
        return Err("USB installation requires Windows".into());
    }
    if (disk_unique_id.is_empty() && selected.is_none()) || disk_bytes < MIN_USB_BYTES {
        return Err("Specify the selected USB disk identity and size".into());
    }
    if expected_iso.len() != 64 || !expected_iso.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err("ISO SHA-256 must be 64 hexadecimal characters".into());
    }
    let iso = ordinary_windows_path(&iso.canonicalize().map_err(|e| e.to_string())?)?;
    let efi_dir = ordinary_windows_path(&efi_dir.canonicalize().map_err(|e| e.to_string())?)?;
    if !efi_dir.is_dir() || !Writer::base_digest(&iso)?.eq_ignore_ascii_case(expected_iso) {
        return Err("ISO or SHA-256 mismatch".into());
    }
    let boot: Value =
        serde_json::from_slice(&fs::read(efi_dir.join("boot.json")).map_err(|e| e.to_string())?)
            .map_err(|e| e.to_string())?;
    check_efi_bundle(&boot, expected_iso)?;
    let mut efi = serde_json::Map::new();
    for name in ["shimx64.efi", "grubx64.efi", "mmx64.efi"] {
        let expected = boot["files"][name]["sha256"]
            .as_str()
            .ok_or("EFI manifest is incomplete")?;
        let path = efi_dir.join(name);
        let actual = Writer::base_digest(&path)?;
        if !actual.eq_ignore_ascii_case(expected)
            || fs::metadata(&path).map_err(|e| e.to_string())?.len()
                != boot["files"][name]["bytes"]
                    .as_u64()
                    .ok_or("EFI file size missing")?
        {
            return Err(format!("EFI digest or size mismatch: {name}"));
        }
        efi.insert(name.into(), json!(actual));
    }
    check_new_report_dir(report_dir)?;
    fs::create_dir_all(report_dir).map_err(|e| e.to_string())?;
    let report_dir = ordinary_windows_path(&report_dir.canonicalize().map_err(|e| e.to_string())?)?;
    let mut request = json!({
        "iso": iso,
        "efi_dir": efi_dir,
        "iso_sha256": expected_iso.to_ascii_lowercase(),
        "efi_sha256": efi,
        "disk_number": disk_number,
        "disk_unique_id": disk_unique_id,
        "disk_bytes": disk_bytes,
        "report_dir": report_dir,
    });
    if let Some(disk) = selected {
        request["disk_path"] = json!(disk.disk_path);
        request["serial_number"] = json!(disk.serial_number);
        request["layout_stamp"] = json!(disk.layout_stamp);
        request["initialize"] = json!(!disk.prepared || reinitialize);
        // The writer refuses to clear CRISPAWN data unless reinitialization was chosen.
        request["erase_crispawn_data"] = json!(reinitialize);
    }
    let fallback =
        match grub_template(&crate::image::release_support(&iso, String::new())?.capabilities) {
            Some(template) => {
                request["grub_template"] = json!(template);
                true
            }
            None => false,
        };
    let request_path = report_dir.join("request.json");
    let helper_path = report_dir.join("usb_writer.ps1");
    fs::write(
        &request_path,
        serde_json::to_vec_pretty(&request).map_err(|e| e.to_string())?,
    )
    .map_err(|e| e.to_string())?;
    fs::write(&helper_path, HELPER).map_err(|e| e.to_string())?;
    let mut command = Command::new(r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe");
    command
        .args([
            "-NoProfile",
            "-NonInteractive",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
        ])
        .arg(helper_path)
        .arg("-RequestPath")
        .arg(request_path);
    if preflight {
        command.arg("-Preflight");
    }
    let progress_path = report_dir.join("progress.json");
    let mut child = command.spawn().map_err(|e| e.to_string())?;
    let mut latest = None;
    let status = loop {
        if let Some(progress) = read_progress(&progress_path) {
            if latest.as_ref() != Some(&progress) {
                on_progress(progress.clone());
                latest = Some(progress);
            }
        }
        if let Some(status) = child.try_wait().map_err(|e| e.to_string())? {
            break status;
        }
        thread::sleep(Duration::from_millis(150));
    };
    if let Some(progress) = read_progress(&progress_path) {
        if latest.as_ref() != Some(&progress) {
            on_progress(progress);
        }
    }
    if !status.success() {
        let details = fs::read_to_string(report_dir.join("failure.txt"))
            .ok()
            .map(|message| message.trim().to_owned())
            .filter(|message| !message.is_empty())
            .unwrap_or_else(|| format!("USB writer exited with {status}"));
        return Err(format!("{details}\nReport: {}", report_dir.display()));
    }
    if preflight {
        println!("USB preflight passed: {}", report_dir.display());
        return Ok(UsbInstalled::default());
    }
    let result = report_dir.join("result.json");
    let value: Value = serde_json::from_slice(&fs::read(&result).map_err(|e| e.to_string())?)
        .map_err(|e| e.to_string())?;
    if value["iso_sha256"] != expected_iso.to_ascii_lowercase()
        || value["iso_name"] != "crispawn.iso"
        || value["disk_unique_id"] != disk_unique_id
        || value["data_volume_label"] != "CRISPAWN"
        || value["data_directory"] != "crispawn"
        || value["readback_verified"] != true
        || value["ntfs_dirty_verified"] != true
    {
        return Err("USB result verification failed".into());
    }
    let preserving = request["initialize"] != true;
    check_ntfs_preservation(&value, preserving)?;
    check_grub_layout(&value, fallback)?;
    let ntfs_dirty = check_ntfs_dirty(&value, preserving)?;
    if ntfs_dirty {
        println!(
            "Warning ({NTFS_DIRTY_WARNING}): the backup volume was not safely removed last time. Only the boot partition was written; CRISPAWN checks the volume at startup. dirty after the write: {}",
            value["ntfs_dirty_after"]
        );
    }
    let removed = removed_esp_settings(&value)?;
    if !removed.is_empty() {
        println!(
            "Removed ESP settings that would override the ISO settings: {}",
            removed.join(", ")
        );
    }
    println!("USB installed and read back: {}", result.display());
    Ok(UsbInstalled {
        removed_esp_settings: removed,
        ntfs_dirty,
    })
}

/// ESP settings files the writer removed, as reported in result.json.
fn removed_esp_settings(result: &Value) -> Result<Vec<String>, String> {
    result["removed_esp_settings"]
        .as_array()
        .ok_or("USB result verification failed")?
        .iter()
        .map(|name| match name.as_str() {
            Some(name @ ("crispawn-config.json" | "perfect-backup.json")) => Ok(name.to_owned()),
            _ => Err("USB result verification failed".to_owned()),
        })
        .collect()
}

/// A boot ISO update must report the NTFS data area as unchanged.
fn check_ntfs_preservation(result: &Value, preserving: bool) -> Result<(), String> {
    let record = &result["ntfs_preservation"];
    if !preserving {
        return if result["ntfs_preserved"] == false && record.is_null() {
            Ok(())
        } else {
            Err("USB result verification failed".into())
        };
    }
    let backups = record["backups"].as_array();
    if result["ntfs_preserved"] != true
        || record["verified"] != true
        || record["partition_offset"].as_u64().is_none()
        || record["partition_bytes"].as_u64().is_none()
        || !record["volume_serial"].as_str().is_some_and(|serial| {
            serial.len() == 16 && serial.bytes().all(|b| b.is_ascii_hexdigit())
        })
        || backups.is_none_or(|list| Some(list.len() as u64) != record["backup_count"].as_u64())
        || !backup_sets_match(record)
    {
        return Err("USB result does not confirm that the NTFS data area was preserved".into());
    }
    Ok(())
}

/// The inventory lists each backup once, in order, with its untrusted-backup markers:
/// an untrusted set names at least one marker and a trusted set names none.
fn backup_sets_match(record: &Value) -> bool {
    let (Some(backups), Some(sets)) = (
        record["backups"].as_array(),
        record["backup_sets"].as_array(),
    ) else {
        return false;
    };
    let mut untrusted = 0u64;
    let consistent = backups.len() == sets.len()
        && backups.iter().zip(sets).all(|(name, set)| {
            let markers = set["markers"].as_array();
            let flagged = set["untrusted"].as_bool();
            if flagged == Some(true) {
                untrusted += 1;
            }
            name.is_string()
                && set["name"] == *name
                && markers.is_some_and(|list| list.iter().all(Value::is_string))
                && flagged.is_some_and(|flag| flag == markers.is_some_and(|list| !list.is_empty()))
        });
    consistent
        && record["untrusted_backup_count"].as_u64() == Some(untrusted)
        && record["untrusted_markers"].is_array()
        && record["marker_warnings"].is_array()
        && record["untrusted_listing_sha256"]
            .as_str()
            .is_some_and(|digest| digest.len() == 64)
}

fn read_progress(path: &Path) -> Option<UsbProgress> {
    let progress: UsbProgress = serde_json::from_slice(&fs::read(path).ok()?).ok()?;
    if progress.percent <= 100
        && matches!(
            progress.phase.as_str(),
            "preparing"
                | "awaitingApproval"
                | "initializing"
                | "writingIso"
                | "verifyingIso"
                | "writingBoot"
                | "verifyingFinal"
                | "closingVolumes"
                | "complete"
        )
    {
        Some(progress)
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const BASE: &str = "a9b7232580f468f5b052657a135d219b771a5017dd62503366a1270c69530d3e";
    const CONFIGURED: &str = "afc997d46970bb9c5d6a318f7dc8d771410e411551c886a6c3bc0b43193885ad";

    fn bundle() -> Value {
        json!({
            "kind": "crispawn.github_release_efi_files",
            "iso_sha256": BASE,
            "network_driver_profile": "none",
            "network_hardware_drivers": false
        })
    }

    #[test]
    fn efi_bundle_accepts_its_base_iso() {
        assert!(check_efi_bundle(&bundle(), &BASE.to_ascii_uppercase()).is_ok());
    }

    #[test]
    fn efi_bundle_mismatch_points_to_base_iso() {
        let error = check_efi_bundle(&bundle(), CONFIGURED).unwrap_err();
        assert!(error.contains(BASE) && error.contains(CONFIGURED));
        assert!(error.contains("Pass the base ISO used for `efi-extract`"));
    }

    #[test]
    fn efi_bundle_with_network_drivers_is_rejected() {
        let mut boot = bundle();
        boot["network_hardware_drivers"] = json!(true);
        let error = check_efi_bundle(&boot, BASE).unwrap_err();
        assert!(error.contains("efi-extract BASE.iso EFI_DIRECTORY"));
    }

    #[test]
    fn removed_esp_settings_accepts_only_known_names() {
        assert_eq!(
            removed_esp_settings(&json!({"removed_esp_settings": []})),
            Ok(vec![])
        );
        assert_eq!(
            removed_esp_settings(
                &json!({"removed_esp_settings": ["crispawn-config.json", "perfect-backup.json"]})
            ),
            Ok(vec![
                "crispawn-config.json".to_owned(),
                "perfect-backup.json".to_owned()
            ])
        );
        for bad in [
            json!({}),
            json!({"removed_esp_settings": null}),
            json!({"removed_esp_settings": "crispawn-config.json"}),
            json!({"removed_esp_settings": ["crispawn.iso"]}),
            json!({"removed_esp_settings": [1]}),
        ] {
            assert!(removed_esp_settings(&bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn existing_report_dir_is_named_in_error() {
        let existing = tempfile::tempdir().unwrap();
        let error = check_new_report_dir(existing.path()).unwrap_err();
        assert!(error.contains(&existing.path().display().to_string()));
        assert!(check_new_report_dir(&existing.path().join("new-report")).is_ok());
    }

    fn preserved_result() -> Value {
        json!({
            "ntfs_preserved": true,
            "ntfs_preservation": {
                "verified": true,
                "partition_offset": 269484032u64,
                "partition_bytes": 3000000000000u64,
                "volume_serial": "1122334455667788",
                "backups": ["2026-11-01-pc1", "2026-11-20-pc2"],
                "backup_count": 2,
                "backup_sets": [
                    {"name": "2026-11-01-pc1", "untrusted": false, "markers": []},
                    {"name": "2026-11-20-pc2", "untrusted": true, "markers": ["s2-NTFS_VERIFY_FAILED.json"]}
                ],
                "untrusted_backup_count": 1,
                "untrusted_markers": [{"file": "s2-NTFS_VERIFY_FAILED.json"}],
                "marker_warnings": [],
                "untrusted_listing_sha256": "0".repeat(64)
            }
        })
    }

    #[test]
    fn iso_update_requires_a_consistent_untrusted_inventory() {
        let broken: [fn(&mut Value); 5] = [
            |value| value["untrusted_backup_count"] = json!(0),
            |value| value["backup_sets"][1]["markers"] = json!([]),
            |value| value["backup_sets"][0]["markers"] = json!(["s2-NTFS_VERIFY_FAILED.json"]),
            |value| value["backup_sets"][1]["name"] = json!("other"),
            |value| {
                value.as_object_mut().unwrap().remove("backup_sets");
            },
        ];
        for change in broken {
            let mut result = preserved_result();
            change(&mut result["ntfs_preservation"]);
            assert!(check_ntfs_preservation(&result, true).is_err());
        }
    }

    /// Runs the summary the confirmation uses on mock media: a folder standing in for the
    /// NTFS volume root, with backup sets and CRISPAWN untrusted-backup markers.
    #[cfg(windows)]
    fn summarize_fixture(root: &Path) -> DataSummary {
        let volume = serde_json::to_string(&json!({
            "Path": root.display().to_string(), "FileSystemLabel": "CRISPAWN", "Size": 1000, "SizeRemaining": 400
        }))
        .unwrap();
        let script = inspect_script(&format!(
            "{SUMMARY}\nConvertTo-DataSummaryJson ('{}' | ConvertFrom-Json)",
            volume.replace('\'', "''")
        ));
        let output = Command::new(r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe")
            .args(["-NoProfile", "-NonInteractive", "-Command", &script])
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        serde_json::from_slice(&output.stdout).unwrap()
    }

    /// The marker the CRISPAWN engine's own serializer writes (contract schema 1), copied
    /// byte for byte from the ntfs3-vdl-marker-contract research folder.
    const ENGINE_MARKER: &[u8] = include_bytes!(
        "../../../tests/fixtures/ntfs-verify-marker/7f3c2a9e4b1d4c8f9a0e6b5d4c3b2a19-NTFS_VERIFY_FAILED.json"
    );
    const ENGINE_SESSION: &str = "7f3c2a9e4b1d4c8f9a0e6b5d4c3b2a19";
    /// A marker from a real QEMU guest backup session with an injected truncated archive
    /// part (inject_ntfs_verify_fault=truncate_archive_part), read back and copied off the
    /// volume with ntfscat; also from the research folder, byte for byte.
    const GUEST_MARKER: &[u8] = include_bytes!(
        "../../../tests/fixtures/ntfs-verify-marker/2dc40ae62ad646f0a23a1a0efdc1f43f-NTFS_VERIFY_FAILED.json"
    );
    const GUEST_SESSION: &str = "2dc40ae62ad646f0a23a1a0efdc1f43f";

    /// Mock media: a folder standing in for the NTFS volume root, with backup sets.
    fn mock_media(sets: &[&str]) -> tempfile::TempDir {
        let media = tempfile::tempdir().unwrap();
        let backups = media.path().join("crispawn").join("backups");
        for set in sets {
            let data = backups.join(set).join("data");
            fs::create_dir_all(&data).unwrap();
            fs::write(data.join("data-000000.pbk"), b"part").unwrap();
        }
        fs::create_dir_all(media.path().join("crispawn").join("untrusted")).unwrap();
        media
    }

    fn write_marker(media: &Path, session: &str, contents: &[u8]) {
        let name = format!("{session}-NTFS_VERIFY_FAILED.json");
        fs::write(
            media.join("crispawn").join("untrusted").join(name),
            contents,
        )
        .unwrap();
    }

    /// A schema 1 marker in the contract's form, with one field changed by `edit`.
    fn contract_marker(session: &str, archives: &[&str], edit: impl FnOnce(&mut Value)) -> Vec<u8> {
        let mut marker = json!({
            "archives": archives,
            "created_unix_ms": "1795800000000",
            "failures": ["crispawn/logs/x/events-000000.jsonl: last 4 KiB differ (zero tail?)"],
            "files_checked": 3,
            "kind": "crispawn.ntfs_verify_failed",
            "schema_version": 1,
            "session_id": session,
        });
        edit(&mut marker);
        let mut bytes = serde_json::to_vec(&marker).unwrap();
        bytes.push(b'\n');
        bytes
    }

    fn untrusted_sets(summary: &DataSummary) -> Vec<(&str, Vec<&str>)> {
        summary
            .backup_sets
            .iter()
            .filter(|set| set.untrusted)
            .map(|set| {
                (
                    set.name.as_str(),
                    set.markers.iter().map(String::as_str).collect(),
                )
            })
            .collect()
    }

    const SAMPLE_GRUB: &[u8] =
        include_bytes!("../../../tests/fixtures/grub-fallback/sample-grub.cfg");
    const SAMPLE_MARKER: &[u8] = include_bytes!(
        "../../../tests/fixtures/grub-fallback/sample-crispawn-media-0823EF177FA29146.id"
    );

    /// The template and samples are the published contract files, and filling in the sample
    /// UUIDs the way the writer does gives the sample grub.cfg byte for byte.
    #[test]
    fn grub_template_renders_the_published_sample() {
        use sha2::{Digest, Sha256};
        let digest = |bytes: &[u8]| -> String {
            Sha256::digest(bytes)
                .iter()
                .map(|byte| format!("{byte:02x}"))
                .collect()
        };
        assert_eq!(
            digest(GRUB_FALLBACK_TEMPLATE.as_bytes()),
            "c8be10858063208fb3b165a5353dd68b5c7595a6bccc25c14cdebb1fec2dccd3"
        );
        assert_eq!(
            digest(SAMPLE_GRUB),
            "4015daa1c12acef16ac45e3324e84981ba46fe947f1f60400fa223b553c52ab1"
        );
        assert_eq!(
            digest(SAMPLE_MARKER),
            "85dd5c1e3aea078ade76d661da2ccb3d89eb81ecc63a753906061c90db0bc7e6"
        );
        let rendered = GRUB_FALLBACK_TEMPLATE
            .replace("{BOOT_UUID}", "727D-50FB")
            .replace("{DATA_UUID}", "0823EF177FA29146");
        assert_eq!(rendered.as_bytes(), SAMPLE_GRUB);
        // The writer's marker text, for the sample data UUID.
        let writer_marker = HELPER
            .lines()
            .find(|line| line.contains("crispawn.usb_media"))
            .unwrap();
        assert!(writer_marker.contains(
            r#"'{"kind": "crispawn.usb_media", "data_uuid": "' + $dataUuid + '"}' + "`n""#
        ));
        assert_eq!(
            format!(
                r#"{{"kind": "crispawn.usb_media", "data_uuid": "{}"}}"#,
                "0823EF177FA29146"
            ) + "\n",
            String::from_utf8(SAMPLE_MARKER.to_vec()).unwrap()
        );
    }

    #[test]
    fn only_an_iso_declaring_the_capability_gets_the_fallback_layout() {
        assert_eq!(grub_template(&[]), None);
        let others = vec!["processing.auto".to_owned(), "ui.gui".to_owned()];
        assert_eq!(grub_template(&others), None);
        let mut declared = others.clone();
        declared.push(GRUB_FALLBACK_CAPABILITY.to_owned());
        assert_eq!(grub_template(&declared), Some(GRUB_FALLBACK_TEMPLATE));
    }

    #[test]
    fn iso_only_update_on_a_dirty_volume_proceeds_with_the_warning() {
        let clean = json!({"ntfs_dirty": false, "ntfs_dirty_after": false, "warnings": []});
        let dirty =
            json!({"ntfs_dirty": true, "ntfs_dirty_after": true, "warnings": [NTFS_DIRTY_WARNING]});
        assert_eq!(check_ntfs_dirty(&clean, true), Ok(false));
        assert_eq!(check_ntfs_dirty(&clean, false), Ok(false));
        assert_eq!(check_ntfs_dirty(&dirty, true), Ok(true));
        let mut cleared = dirty.clone();
        cleared["ntfs_dirty_after"] = json!(false);
        assert_eq!(check_ntfs_dirty(&cleared, true), Ok(true));
        // An erase never reports a dirty volume, and the warning must match the state.
        assert!(check_ntfs_dirty(&dirty, false).is_err());
        for (key, value) in [
            ("warnings", json!([])),
            ("warnings", Value::Null),
            ("warnings", json!(NTFS_DIRTY_WARNING)),
            ("warnings", json!([NTFS_DIRTY_WARNING, "OTHER"])),
            ("ntfs_dirty", Value::Null),
            ("ntfs_dirty_after", Value::Null),
        ] {
            let mut broken = dirty.clone();
            broken[key] = value;
            assert!(check_ntfs_dirty(&broken, true).is_err(), "{key}");
        }
        for (key, value) in [
            ("warnings", json!([NTFS_DIRTY_WARNING])),
            ("ntfs_dirty_after", json!(true)),
            ("ntfs_dirty", Value::Null),
        ] {
            let mut broken = clean.clone();
            broken[key] = value;
            assert!(check_ntfs_dirty(&broken, true).is_err(), "{key}");
        }
    }

    #[test]
    fn result_must_record_the_requested_grub_layout() {
        let fallback = json!({
            "data_uuid": "0823EF177FA29146",
            "grub_layout": "fallback_v1",
            "media_marker": "crispawn-media-0823EF177FA29146.id",
        });
        let legacy =
            json!({"data_uuid": "0823EF177FA29146", "grub_layout": "legacy", "media_marker": null});
        assert!(check_grub_layout(&fallback, true).is_ok());
        assert!(check_grub_layout(&legacy, false).is_ok());
        assert!(check_grub_layout(&legacy, true).is_err());
        assert!(check_grub_layout(&fallback, false).is_err());
        for (key, value) in [
            ("media_marker", json!("crispawn-media-1111111111111111.id")),
            ("media_marker", json!("crispawn-media-0823ef177fa29146.id")),
            ("data_uuid", json!("0823ef177fa29146")),
            ("media_marker", Value::Null),
        ] {
            let mut broken = fallback.clone();
            broken[key] = value;
            assert!(check_grub_layout(&broken, true).is_err(), "{key}");
        }
    }

    #[test]
    fn marker_fixtures_are_the_published_copies() {
        use sha2::{Digest, Sha256};
        let digest = |bytes: &[u8]| -> String {
            Sha256::digest(bytes)
                .iter()
                .map(|byte| format!("{byte:02x}"))
                .collect()
        };
        assert_eq!(
            digest(ENGINE_MARKER),
            "7d602e35e50702f0f930d0fc77f85a8a7dca49d931808ec55f1483ea39b221c9"
        );
        assert_eq!(
            digest(GUEST_MARKER),
            "e05fa435b13b242b499e6fe8f32404bfe073a2832adfb5a974c20a546d1f2829"
        );
    }

    #[cfg(windows)]
    #[test]
    fn guest_marker_flags_only_its_archive() {
        let archive = format!("{GUEST_SESSION}-00");
        let unrelated = "0123456789abcdef0123456789abcdef-00";
        let media = mock_media(&[&archive, unrelated]);
        write_marker(media.path(), GUEST_SESSION, GUEST_MARKER);
        let summary = summarize_fixture(media.path());
        let marker = format!("{GUEST_SESSION}-NTFS_VERIFY_FAILED.json");
        assert_eq!(
            untrusted_sets(&summary),
            [(archive.as_str(), vec![marker.as_str()])]
        );
        assert_eq!(summary.backup_count, 2);
        assert_eq!(summary.untrusted_backup_count, 1);
        assert!(
            summary.marker_warnings.is_empty(),
            "{:?}",
            summary.marker_warnings
        );
    }

    /// Markers are always in crispawn\untrusted, also when the backups are still in a
    /// legacy perfect-backup\backups tree.
    #[cfg(windows)]
    #[test]
    fn markers_beside_a_legacy_tree_are_read_from_crispawn_untrusted() {
        let media = tempfile::tempdir().unwrap();
        let backups = media.path().join("perfect-backup").join("backups");
        for set in [
            format!("{GUEST_SESSION}-00"),
            "0123456789abcdef0123456789abcdef-00".into(),
        ] {
            fs::create_dir_all(backups.join(set)).unwrap();
        }
        fs::create_dir_all(media.path().join("crispawn").join("untrusted")).unwrap();
        write_marker(media.path(), GUEST_SESSION, GUEST_MARKER);
        let summary = summarize_fixture(media.path());
        let flagged: Vec<_> = untrusted_sets(&summary)
            .into_iter()
            .map(|(name, _)| name.to_owned())
            .collect();
        assert_eq!(flagged, [format!("{GUEST_SESSION}-00")]);
        assert_eq!(summary.backup_count, 2);
    }

    fn sorted(names: impl IntoIterator<Item = String>) -> Vec<String> {
        let mut names: Vec<String> = names.into_iter().collect();
        names.sort();
        names
    }

    #[cfg(windows)]
    #[test]
    fn engine_marker_flags_exactly_its_session_folders() {
        // Disk indexes of two or more digits, and a folder whose case a user renamed.
        let flagged = [
            format!("{ENGINE_SESSION}-00"),
            format!("{ENGINE_SESSION}-01"),
            format!("{ENGINE_SESSION}-001"),
            format!("{ENGINE_SESSION}-100"),
            format!("{}-02", ENGINE_SESSION.to_ascii_uppercase()),
        ];
        let trusted = [
            "0123456789abcdef0123456789abcdef-00".to_owned(),
            format!("{ENGINE_SESSION}-00-copy"),
            format!("{ENGINE_SESSION}-1"),
            format!("{ENGINE_SESSION}-"),
            format!("x{ENGINE_SESSION}-00"),
        ];
        let sets: Vec<&str> = flagged.iter().chain(&trusted).map(String::as_str).collect();
        let media = mock_media(&sets);
        write_marker(media.path(), ENGINE_SESSION, ENGINE_MARKER);
        let summary = summarize_fixture(media.path());
        let marker = format!("{ENGINE_SESSION}-NTFS_VERIFY_FAILED.json");
        let untrusted = untrusted_sets(&summary);
        assert!(
            untrusted
                .iter()
                .all(|(_, markers)| *markers == [marker.as_str()])
        );
        assert_eq!(
            sorted(untrusted.iter().map(|(name, _)| name.to_string())),
            sorted(flagged.iter().cloned())
        );
        assert_eq!(summary.backup_count, 10);
        assert_eq!(summary.untrusted_backup_count, 5);
        assert!(
            summary.marker_warnings.is_empty(),
            "{:?}",
            summary.marker_warnings
        );
        // Reading never changes the marker.
        assert_eq!(
            fs::read(
                media
                    .path()
                    .join("crispawn")
                    .join("untrusted")
                    .join(&marker)
            )
            .unwrap(),
            ENGINE_MARKER
        );
    }

    #[cfg(windows)]
    #[test]
    fn contract_matching_rules() {
        let restored = "0123456789abcdef0123456789abcdef";
        let writer = "aaaabbbbccccddddeeeeffff00001111";
        let listed = "abcdef0123456789abcdef0123456789";
        let loose_writer = "44445555666677778888999900001111";
        let loose = "22223333444455556666777788889999";
        let broken = "99990000aaaabbbbccccddddeeeeffff";
        let other_kind = "3333444455556666777788889999aaaa";
        let trusted = "fedcba9876543210fedcba9876543210";
        let renamed_marker = "5555666677778888999900001111aaaa";
        let mut sets: Vec<String> = [restored, loose, broken, other_kind, trusted, renamed_marker]
            .iter()
            .flat_map(|session| [format!("{session}-00"), format!("{session}-01")])
            .collect();
        // The listed folder was renamed to uppercase on Windows; its sibling keeps its case.
        let renamed = format!("{}-01", listed.to_ascii_uppercase());
        sets.extend([
            format!("{listed}-00"),
            renamed.clone(),
            format!("{loose}-02"),
        ]);
        let media = mock_media(&sets.iter().map(String::as_str).collect::<Vec<_>>());
        // A restore-style marker (empty archives) whose session id is a backup set's id:
        // the session_id rule flags that set.
        write_marker(
            media.path(),
            restored,
            &contract_marker(restored, &[], |_| {}),
        );
        // A marker naming only another session's archive folder flags exactly that folder,
        // compared without ASCII case.
        let archive = format!("crispawn/backups/{listed}-01");
        write_marker(
            media.path(),
            writer,
            &contract_marker(writer, &[&archive], |_| {}),
        );
        // Entries with another prefix (another backup_directory, a bare folder name, or
        // "backups/<folder>") still flag a folder of that name, with a warning.
        let custom = format!("data/crispawn-backups/{loose}-00");
        let bare = format!("{loose}-01");
        let partial = format!("backups/{loose}-02");
        write_marker(
            media.path(),
            loose_writer,
            &contract_marker(loose_writer, &[&custom, &bare, &partial], |_| {}),
        );
        // An unparseable marker still makes its file-name session untrusted.
        write_marker(
            media.path(),
            broken,
            br#"{"schema_version":1,"session_id":"#,
        );
        // A wrong kind or schema_version is a warning, and the marker still counts.
        write_marker(
            media.path(),
            other_kind,
            &contract_marker(other_kind, &[], |marker| {
                marker["kind"] = json!("crispawn.other");
                marker["schema_version"] = json!(2);
            }),
        );
        // A marker file whose name was renamed in case is still read.
        fs::write(
            media
                .path()
                .join("crispawn")
                .join("untrusted")
                .join(format!(
                    "{}-ntfs_verify_failed.JSON",
                    renamed_marker.to_ascii_uppercase()
                )),
            contract_marker(renamed_marker, &[], |_| {}),
        )
        .unwrap();
        // Other files in the folder are ignored.
        fs::write(
            media
                .path()
                .join("crispawn")
                .join("untrusted")
                .join(format!("{trusted}.json")),
            b"{}",
        )
        .unwrap();
        let summary = summarize_fixture(media.path());
        let flagged = sorted(
            untrusted_sets(&summary)
                .into_iter()
                .map(|(name, _)| name.to_owned()),
        );
        assert_eq!(
            flagged,
            sorted([
                format!("{restored}-00"),
                format!("{restored}-01"),
                renamed,
                format!("{loose}-00"),
                format!("{loose}-01"),
                format!("{loose}-02"),
                format!("{other_kind}-00"),
                format!("{other_kind}-01"),
                format!("{broken}-00"),
                format!("{broken}-01"),
                format!("{renamed_marker}-00"),
                format!("{renamed_marker}-01"),
            ])
        );
        assert_eq!(summary.untrusted_backup_count, 12);
        let warnings = &summary.marker_warnings;
        assert_eq!(warnings.len(), 5, "{warnings:?}");
        let warned = |marker: &str, text: &str| {
            warnings.iter().any(|warning| {
                warning.starts_with(&format!("{marker}-NTFS_VERIFY_FAILED.json: "))
                    && warning.contains(text)
            })
        };
        assert!(warned(
            other_kind,
            "kind is not crispawn.ntfs_verify_failed"
        ));
        assert!(warned(other_kind, "schema_version is not 1"));
        assert!(warned(broken, "it could not be read"));
        for entry in [&custom, &bare, &partial] {
            assert!(
                warned(
                    loose_writer,
                    &format!("archives entry {entry} does not start with crispawn/backups/")
                ),
                "{entry}: {warnings:?}"
            );
        }
    }

    #[cfg(windows)]
    #[test]
    fn data_summary_without_markers_trusts_every_set() {
        let media = tempfile::tempdir().unwrap();
        fs::create_dir_all(
            media
                .path()
                .join("crispawn")
                .join("backups")
                .join("2026-11-01-pc1"),
        )
        .unwrap();
        let summary = summarize_fixture(media.path());
        assert_eq!(summary.backup_count, 1);
        assert_eq!(summary.untrusted_backup_count, 0);
        assert!(summary.marker_warnings.is_empty());
        assert_eq!(
            summary.backup_sets,
            [BackupSet {
                name: "2026-11-01-pc1".into(),
                untrusted: false,
                markers: vec![]
            }]
        );
    }

    #[test]
    fn inspect_script_reuses_the_writer_inventory() {
        let script = inspect_script("");
        assert!(script.contains("function Get-BackupInventory"));
        assert!(script.contains("-NTFS_VERIFY_FAILED.json"));
        assert!(script.trim_end().ends_with("# END backup-inventory"));
    }

    /// The C# that dismounts volumes (writer) and ejects the disk (GUI) compiles. It is only
    /// compiled here, never called: calling it would touch a real volume or device.
    #[test]
    #[cfg(windows)]
    fn removal_native_code_compiles() {
        fn type_definition(script: &str) -> &str {
            const OPEN: &str = "Add-Type -TypeDefinition @'";
            let start = script.find(OPEN).expect("Add-Type here-string") + OPEN.len();
            let end = script[start..].find("\n'@").expect("here-string end") + start;
            &script[start..end]
        }
        for (name, script) in [("CrispawnVolume", HELPER), ("CrispawnEject", EJECT)] {
            let source = type_definition(script).replace('\'', "''");
            let check = format!(
                "$ErrorActionPreference = 'Stop'\nAdd-Type -TypeDefinition '{source}'\n\
                 if (!('{name}' -as [type])) {{ throw 'missing type' }}"
            );
            let output = Command::new(r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe")
                .args(["-NoProfile", "-NonInteractive", "-Command", &check])
                .output()
                .unwrap();
            assert!(
                output.status.success(),
                "{name} does not compile: {}",
                String::from_utf8_lossy(&output.stderr)
            );
        }
    }

    #[test]
    fn eject_checks_the_disk_identity_before_ejecting() {
        let identity = EJECT.find("USB_EJECT_IDENTITY").unwrap();
        let eject = EJECT.find("[CrispawnEject]::Eject(").unwrap();
        assert!(identity < eject);
        for field in [
            "unique_id",
            "serial_number",
            "size_bytes",
            "BusType -ne 'USB'",
        ] {
            assert!(EJECT[..identity].contains(field), "{field}");
        }
        let outcome: EjectOutcome = serde_json::from_str(
            r#"{"ejected":false,"vetoType":"OutstandingOpen","vetoName":"explorer.exe"}"#,
        )
        .unwrap();
        assert_eq!(outcome.veto_type.as_deref(), Some("OutstandingOpen"));
        assert!(!outcome.ejected);
    }

    #[test]
    fn iso_update_requires_a_verified_ntfs_record() {
        assert!(check_ntfs_preservation(&preserved_result(), true).is_ok());
        for broken in [
            json!({"ntfs_preserved": true, "ntfs_preservation": null}),
            {
                let mut value = preserved_result();
                value["ntfs_preservation"]["verified"] = json!(false);
                value
            },
            {
                let mut value = preserved_result();
                value["ntfs_preservation"]["backup_count"] = json!(3);
                value
            },
            {
                let mut value = preserved_result();
                value["ntfs_preservation"]["volume_serial"] = json!("serial");
                value
            },
        ] {
            assert!(check_ntfs_preservation(&broken, true).is_err());
        }
    }

    #[test]
    fn initialization_reports_no_preserved_ntfs() {
        let initialized = json!({"ntfs_preserved": false, "ntfs_preservation": null});
        assert!(check_ntfs_preservation(&initialized, false).is_ok());
        assert!(check_ntfs_preservation(&initialized, true).is_err());
        assert!(check_ntfs_preservation(&preserved_result(), false).is_err());
    }
}
