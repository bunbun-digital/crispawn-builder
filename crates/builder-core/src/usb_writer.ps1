# Copyright (c) 2026 bunbun-digital and contributors. SPDX-License-Identifier: Apache-2.0
# Install onto a selected USB bus disk; prepare an unformatted disk only with explicit request.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$RequestPath, [switch]$Elevated, [switch]$Preflight)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
try {
$request = Get-Content -LiteralPath $RequestPath -Raw | ConvertFrom-Json
$expectedKeys = @('iso','efi_dir','iso_sha256','efi_sha256','disk_number','disk_unique_id','disk_bytes','report_dir')
# grub_template is optional: the Builder sends the CRISPAWN grub.cfg fallback template
# (contract grub-fallback v1) only for an ISO that declares support for it.
$optionalKeys = @('grub_template')
$actualKeys = @($request.PSObject.Properties.Name | Where-Object { $_ -cnotin $optionalKeys } | Sort-Object) -join ','
$baseKeys = @($expectedKeys | Sort-Object) -join ','
$selectedKeys = @('disk_path','serial_number','layout_stamp','initialize','erase_crispawn_data')
$selectedBaseKeys = @($expectedKeys + $selectedKeys | Sort-Object) -join ','
if ($actualKeys -cnotin @($baseKeys,$selectedBaseKeys)) {
    throw 'Invalid Builder USB request.'
}
$hasSelection = $actualKeys -ceq $selectedBaseKeys
$grubTemplate = $null
if ($request.PSObject.Properties.Name -ccontains 'grub_template') {
    $grubTemplate = [string]$request.grub_template
    # ASCII with LF line endings, both placeholders, and nothing that could be another template.
    if ($grubTemplate.Length -lt 64 -or $grubTemplate.Length -gt 16384 -or $grubTemplate -cmatch '[^\x0A\x20-\x7E]' -or
        !$grubTemplate.EndsWith("`n") -or !$grubTemplate.Contains('{BOOT_UUID}') -or !$grubTemplate.Contains('{DATA_UUID}')) {
        throw 'Invalid Builder GRUB template.'
    }
}
# LiveOS reads settings from the boot volume before the ISO's own; the Builder embeds them in the ISO.
$EspSettingsNames = @('crispawn-config.json','perfect-backup.json')
$initialize = $hasSelection -and [bool]$request.initialize
# Erasing a disk that already holds CRISPAWN data needs its own explicit flag.
$eraseCrispawnData = $hasSelection -and [bool]$request.erase_crispawn_data
if ($request.iso_sha256 -cnotmatch '^[0-9a-f]{64}$' -or
    $request.disk_number -lt 0 -or $request.disk_bytes -lt 536870912) {
    throw 'Invalid Builder USB identity or digest.'
}
function Assert-Identity([bool]$checkLayout) {
    $disk = Get-Disk -Number ([int]$request.disk_number) -ErrorAction Stop
    if ([string]$disk.UniqueId -cne [string]$request.disk_unique_id -or
        $disk.Size -ne [UInt64]$request.disk_bytes -or
        $disk.BusType -ne 'USB' -or
        $disk.IsBoot -or $disk.IsSystem -or $disk.IsOffline -or $disk.IsReadOnly) {
        throw 'Selected USB identity or safety state changed.'
    }
    if ($hasSelection) {
        if ([string]$disk.Path -cne [string]$request.disk_path -or [string]$disk.SerialNumber -cne [string]$request.serial_number) {
            throw 'Selected USB hardware identity changed.'
        }
        if ($checkLayout) {
            $layoutParts = @(Get-Partition -DiskNumber $disk.Number -ErrorAction SilentlyContinue | Sort-Object PartitionNumber)
            $layout = [string]$disk.PartitionStyle + '|' + (($layoutParts | ForEach-Object {
                [string]$_.PartitionNumber + ':' + [string]$_.Offset + ':' + [string]$_.Size + ':' + [string]$_.GptType + ':' + [string]$_.MbrType
            }) -join '|')
            if ($layout -cne $request.layout_stamp) {
                throw 'Selected USB partition layout changed. Refresh the USB list.'
            }
        }
    }
    return $disk
}
# Windows adds a Microsoft Reserved partition when it initializes a fixed USB disk
# (HDD/SSD) as GPT; removable flash media get none. Accept it only before the ESP.
$MsrType = '{e3c9e316-0b5c-4db8-817d-f92df00215ae}'
$EspType = '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
$DataType = '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'
$script:targetEsp = $null
$script:targetData = $null
function Assert-Target {
    $disk = Assert-Identity (!$initialize)
    if ($disk.PartitionStyle -ne 'GPT') { throw 'USB is not GPT.' }
    $parts = @(Get-Partition -DiskNumber $disk.Number -ErrorAction Stop | Sort-Object PartitionNumber)
    if ($parts.Count -eq 3 -and $parts[0].GptType -ieq $MsrType -and $parts[0].Size -le 128MB) {
        $parts = @($parts[1], $parts[2])
    }
    if ($parts.Count -ne 2 -or
        $parts[0].GptType -ine $EspType -or
        $parts[1].GptType -ine $DataType -or
        $parts[0].Size -ne 256MB) {
        throw 'USB is not the prepared CRISPAWN layout.'
    }
    $script:targetEsp = $parts[0]
    $script:targetData = $parts[1]
    $dataVolume = Get-VolumeWithRetry $parts[1]
    # A renamed label is accepted when the volume still holds a CRISPAWN data directory.
    if (!$dataVolume -or !(Test-CrispawnVolume $dataVolume)) {
        throw 'USB filesystem or label changed.'
    }
    return $disk
}
function Get-DataVolumeDirty {
    $disk = Assert-Target
    $partition = Get-Partition -DiskNumber $disk.Number -PartitionNumber $script:targetData.PartitionNumber -ErrorAction Stop
    $volume = Get-Volume -Partition $partition -ErrorAction Stop
    if ($volume.FileSystem -ne 'NTFS' -or !$volume.Path) {
        throw 'USB_NTFS_STATE_UNKNOWN: The data volume could not be identified.'
    }
    $volumePath = ([string]$volume.Path).TrimEnd('\')
    $matches = @(Get-CimInstance -ClassName Win32_Volume -ErrorAction Stop | Where-Object {
        ([string]$_.DeviceID).TrimEnd('\') -ieq $volumePath
    })
    if ($matches.Count -ne 1 -or $null -eq $matches[0].DirtyBitSet) {
        throw 'USB_NTFS_STATE_UNKNOWN: Windows did not report the data volume dirty state.'
    }
    return [bool]$matches[0].DirtyBitSet
}
function Wait-DataVolumeClean {
    for ($attempt = 0; $attempt -lt 10; $attempt++) {
        if (!(Get-DataVolumeDirty)) { return $true }
        Start-Sleep -Milliseconds 500
    }
    return $false
}
# True when the volume was locked and dismounted, false when another program holds it
# open. A volume in use is never dismounted by force: that could lose the other program's
# writes. Windows mounts the volume again on its next access.
function Dismount-UsbVolume([string]$volumePath) {
    if (!('CrispawnVolume' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class CrispawnVolume {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(SafeFileHandle handle, uint code, IntPtr input, uint inputSize, IntPtr output, uint outputSize, out uint returned, IntPtr overlapped);
    const uint FSCTL_LOCK_VOLUME = 0x00090018;
    const uint FSCTL_DISMOUNT_VOLUME = 0x00090020;
    public static bool LockAndDismount(string path) {
        using (SafeFileHandle handle = CreateFile(path, 0xC0000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero)) {
            if (handle.IsInvalid) { throw new Win32Exception(Marshal.GetLastWin32Error()); }
            uint returned;
            if (!DeviceIoControl(handle, FSCTL_LOCK_VOLUME, IntPtr.Zero, 0, IntPtr.Zero, 0, out returned, IntPtr.Zero)) { return false; }
            if (!DeviceIoControl(handle, FSCTL_DISMOUNT_VOLUME, IntPtr.Zero, 0, IntPtr.Zero, 0, out returned, IntPtr.Zero)) {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            return true;
        }
    }
}
'@
    }
    return [CrispawnVolume]::LockAndDismount($volumePath.TrimEnd('\'))
}
# After a successful write: flush the ESP and the data volume and dismount them, so that
# unplugging the USB cannot leave the NTFS volume dirty. CRISPAWN refuses to boot from a
# dirty data volume. Each volume is reported as 'dismounted', 'flushed' (in use, so only
# flushed) or 'failed: <reason>'. A failure here does not undo a write that is verified.
function Close-UsbVolumes {
    $state = [ordered]@{}
    foreach ($name in @('esp','data')) {
        $target = if ($name -eq 'esp') { $script:targetEsp } else { $script:targetData }
        try {
            $disk = Assert-Target
            $partition = Get-Partition -DiskNumber $disk.Number -PartitionNumber $target.PartitionNumber -ErrorAction Stop
            $volume = Get-Volume -Partition $partition -ErrorAction Stop
            if (!$volume -or !$volume.Path) { throw 'The volume has no volume path.' }
            Write-VolumeCache -Path ([string]$volume.Path) -ErrorAction Stop
            $state[$name] = if (Dismount-UsbVolume ([string]$volume.Path)) { 'dismounted' } else { 'flushed' }
        } catch {
            $state[$name] = 'failed: ' + $_.Exception.Message
        }
    }
    return $state
}
$CrispawnLabels = @('CRISPAWN','PERFECTBACKUP')
# BEGIN backup-inventory
# Shared with the read-only USB inventory in usb.rs, which runs this section unchanged.
# It only reads: nothing here creates, renames, rewrites or deletes a file.
$CrispawnDirectories = @('crispawn','perfect-backup')
# CRISPAWN writes crispawn\untrusted\<session_id>-NTFS_VERIFY_FAILED.json when a backup
# read back after an RO remount differs from what was written (stale ntfs3 VDL).
$UntrustedMarkerSuffix = '-NTFS_VERIFY_FAILED.json'
$UntrustedMarkerMaxBytes = 1048576
# crispawn\backups, or the legacy perfect-backup\backups.
function Get-BackupsDirectory([string]$volumeRoot) {
    foreach ($name in $CrispawnDirectories) {
        $directory = [IO.Path]::Combine($volumeRoot, $name, 'backups')
        if ([IO.Directory]::Exists($directory)) { return $directory }
    }
    return $null
}
# Markers are always in crispawn\untrusted, also beside a legacy perfect-backup\ tree.
function Get-UntrustedDirectory([string]$volumeRoot) {
    return [IO.Path]::Combine($volumeRoot, 'crispawn', 'untrusted')
}
function Get-FileSha256([string]$path) {
    $sha = [Security.Cryptography.SHA256]::Create()
    $stream = [IO.File]::Open($path, 'Open', 'Read', 'Read')
    try {
        return [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-','').ToLowerInvariant()
    } finally { $stream.Dispose(); $sha.Dispose() }
}
# Every entry below $root, in ordinal order, with the bytes of its files.
# Enumeration reads the parent's directory index, which NTFS updates lazily: a
# directory's time there can change later although nothing was written. Directories
# are recorded by name only; each file's own size and time are read after a refresh.
function Get-TreeListing([string]$root, [bool]$hashFiles) {
    $entries = [Collections.Generic.List[string]]::new()
    [UInt64]$bytes = 0
    if ($root -and [IO.Directory]::Exists($root)) {
        $pending = [Collections.Generic.Stack[string]]::new()
        $pending.Push($root)
        while ($pending.Count -gt 0) {
            foreach ($item in ([IO.DirectoryInfo]::new($pending.Pop())).GetFileSystemInfos()) {
                $relative = $item.FullName.Substring($root.Length)
                if ($item -is [IO.DirectoryInfo]) {
                    $entries.Add('d|' + $relative)
                    if (!($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { $pending.Push($item.FullName) }
                } else {
                    $file = [IO.FileInfo]::new($item.FullName)
                    $file.Refresh()
                    $seconds = [Math]::Floor($file.LastWriteTimeUtc.Ticks / 10000000)
                    $line = 'f|' + $relative + '|' + $file.Length + '|' + $seconds
                    if ($hashFiles) { $line += '|' + (Get-FileSha256 $file.FullName) }
                    $entries.Add($line)
                    $bytes += [UInt64]$file.Length
                }
            }
        }
    }
    $sorted = $entries.ToArray()
    [Array]::Sort($sorted, [StringComparer]::Ordinal)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $digest = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes(($sorted -join "`n")))).Replace('-','').ToLowerInvariant()
    } finally { $sha.Dispose() }
    return [ordered]@{ entry_count = $sorted.Count; bytes = $bytes; sha256 = $digest }
}
# Marker contract, schema 1 (CRISPAWN engine ntfs_verify::marker_bytes). A session id is
# 32 lowercase hex characters. A backup session writes one archive folder per disk,
# <backup_directory>/<session_id>-<NN> with a zero-based disk index of two or more digits;
# archives entries are those folders relative to the volume root, with '/' separators.
# An untrusted flag is a warning, not a block: whenever a match is uncertain, the set is
# flagged. Names are compared case-insensitively in ASCII only, because NTFS on Windows
# lets a user rename a folder's case.
# TODO: also read crispawn\sessions\<session_id>.json disks[].archive once a release needs
# archive folders that do not follow <session_id>-<NN>.
$MarkerKind = 'crispawn.ntfs_verify_failed'
$SessionIdPattern = '^[0-9a-f]{32}$'
$SessionFolderPattern = '^([0-9a-f]{32})-[0-9]{2,}$'
$ArchivePrefix = 'crispawn/backups/'
# Lowercases A-Z only, so no other character can compare equal to an ASCII one.
function Get-AsciiFolded([string]$value) {
    return [regex]::Replace($value, '[A-Z]', { param($m) $m.Value.ToLowerInvariant() })
}
function Test-MarkerFileName([string]$name) {
    return $name.Length -gt $UntrustedMarkerSuffix.Length -and
        (Get-AsciiFolded $name).EndsWith((Get-AsciiFolded $UntrustedMarkerSuffix), [StringComparison]::Ordinal)
}
function Get-JsonField($object, [string]$name) {
    $field = $object.PSObject.Properties[$name]
    if ($field) { return ,$field.Value }
    return $null
}
function Test-IntegerValue($value) { return $value -is [int] -or $value -is [long] }
# Relative to the volume root: no leading or trailing '/', and no empty, '.' or '..' part.
function Test-ArchivePath([string]$archive) {
    if (!$archive -or $archive.StartsWith('/') -or $archive.EndsWith('/')) { return $false }
    foreach ($part in $archive.Split('/')) { if (!$part -or $part -eq '.' -or $part -eq '..') { return $false } }
    return $true
}
# One marker. Whatever it names is kept even when another field is wrong, and the session
# id in its file name always counts, also when the file cannot be parsed. Any departure
# from the contract is reported as a warning; it never makes a set trusted. Session ids
# are kept ASCII-lowercased for matching.
function Read-UntrustedMarker([string]$path) {
    $name = [IO.Path]::GetFileName($path)
    $sessions = [Collections.Generic.List[string]]::new()
    $archives = [Collections.Generic.List[string]]::new()
    $issues = [Collections.Generic.List[string]]::new()
    $fileSession = Get-AsciiFolded $name.Substring(0, $name.Length - $UntrustedMarkerSuffix.Length)
    if ($fileSession -cmatch $SessionIdPattern) { $sessions.Add($fileSession) }
    else { $issues.Add('the file name does not start with a session id') }
    $failureCount = $null
    $filesChecked = $null
    try {
        if (([IO.FileInfo]::new($path)).Length -gt $UntrustedMarkerMaxBytes) { throw 'the file is larger than 1 MiB' }
        $marker = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8) | ConvertFrom-Json
        if ($null -eq $marker -or $marker -isnot [Management.Automation.PSCustomObject]) { throw 'it is not a JSON object' }
        $session = Get-JsonField $marker 'session_id'
        $folded = if ($session -is [string]) { Get-AsciiFolded $session } else { $null }
        if ($folded -cnotmatch $SessionIdPattern) {
            $issues.Add('session_id is not 32 hexadecimal characters')
        } else {
            if (!$sessions.Contains($folded)) { $sessions.Add($folded) }
            if ($session -cne $folded) { $issues.Add('session_id is not lowercase') }
            if ($folded -cne $fileSession) { $issues.Add('session_id differs from the file name') }
        }
        $listed = Get-JsonField $marker 'archives'
        if ($listed -isnot [Array]) { $issues.Add('archives is not a list') }
        else {
            foreach ($archive in $listed) {
                if ($archive -isnot [string] -or !(Test-ArchivePath $archive)) {
                    $issues.Add('archives holds an entry that is not a relative folder path')
                } elseif (!$archives.Contains($archive)) { $archives.Add($archive) }
            }
        }
        $schema = Get-JsonField $marker 'schema_version'
        if (!((Test-IntegerValue $schema) -and $schema -eq 1)) { $issues.Add('schema_version is not 1') }
        if ((Get-JsonField $marker 'kind') -cne $MarkerKind) { $issues.Add('kind is not ' + $MarkerKind) }
        $created = Get-JsonField $marker 'created_unix_ms'
        if ($created -isnot [string] -or $created -cnotmatch '^[0-9]+$') { $issues.Add('created_unix_ms is not a decimal string') }
        $failures = Get-JsonField $marker 'failures'
        if ($failures -isnot [Array] -or @($failures | Where-Object { $_ -isnot [string] }).Count -gt 0) {
            $issues.Add('failures is not a list of strings')
        } else { $failureCount = $failures.Count }
        $checked = Get-JsonField $marker 'files_checked'
        if ((Test-IntegerValue $checked) -and $checked -ge 0) { $filesChecked = [long]$checked }
        else { $issues.Add('files_checked is not a count') }
    } catch {
        $reason = [string]$_.Exception.Message
        if ($reason.Length -gt 160) { $reason = $reason.Substring(0, 160) + '...' }
        $issues.Add('it could not be read (' + $reason + ')')
    }
    return [ordered]@{
        file = $name
        session_ids = [string[]]$sessions.ToArray()
        archives = [string[]]$archives.ToArray()
        failure_count = $failureCount
        files_checked = $filesChecked
        warning = if ($issues.Count) { 'The marker does not follow the contract: ' + ($issues -join '; ') + '.' } else { $null }
    }
}
# How a marker names a set, or $null:
# - 'archive': archives lists the set's path (crispawn/backups/<folder>);
# - 'session': the folder is <session_id>-<NN> for a session the marker names;
# - 'prefix': an archives entry whose last component is the folder name, under another
#   prefix. Such a folder is flagged too, with a warning.
function Get-MarkerMatch($marker, [string]$set, [string]$archivePath) {
    $setKey = Get-AsciiFolded $set
    $pathKey = Get-AsciiFolded $archivePath
    $otherPrefix = $null
    foreach ($archive in $marker.archives) {
        $key = Get-AsciiFolded $archive
        if ($key -ceq $pathKey) { return @{ kind = 'archive' } }
        if (!$otherPrefix -and $key.Substring($key.LastIndexOf('/') + 1) -ceq $setKey) { $otherPrefix = $archive }
    }
    $folder = [regex]::Match($setKey, $SessionFolderPattern)
    if ($folder.Success -and ($marker.session_ids -ccontains $folder.Groups[1].Value)) { return @{ kind = 'session' } }
    if ($otherPrefix) { return @{ kind = 'prefix'; entry = $otherPrefix } }
    return $null
}
# Backup sets (the entries of backups\) and the markers that make them untrusted.
# The tree listing of backups\ is left to Get-BackupInventory, so the USB list stays fast.
function Get-BackupTrust([string]$volumeRoot) {
    $backups = Get-BackupsDirectory $volumeRoot
    $untrusted = Get-UntrustedDirectory $volumeRoot
    $names = [string[]]@()
    $markers = @()
    $warnings = [Collections.Generic.List[string]]::new()
    if ($backups) {
        $names = [string[]]@([IO.Directory]::GetFileSystemEntries($backups) | ForEach-Object { [IO.Path]::GetFileName($_) })
        [Array]::Sort($names, [StringComparer]::Ordinal)
    }
    if ([IO.File]::Exists($untrusted)) {
        $warnings.Add('untrusted is a file, not a folder; no marker could be read.')
    } elseif ([IO.Directory]::Exists($untrusted)) {
        if (([IO.DirectoryInfo]::new($untrusted)).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            $warnings.Add('untrusted is a link, not a folder; no marker was read.')
        } else {
            $files = [string[]]@([IO.Directory]::GetFiles($untrusted) | Where-Object {
                Test-MarkerFileName ([IO.Path]::GetFileName($_))
            })
            [Array]::Sort($files, [StringComparer]::Ordinal)
            $markers = @($files | ForEach-Object { Read-UntrustedMarker $_ })
        }
    }
    foreach ($marker in $markers) {
        if ($marker.warning) { $warnings.Add($marker.file + ': ' + $marker.warning) }
    }
    # Archive paths as markers write them: relative to the volume root, '/' separated.
    # Shipped markers never name a legacy perfect-backup\ folder, which therefore matches by
    # session, or by folder name with a warning.
    $prefix = $ArchivePrefix
    if ($backups) {
        $parent = $backups.Substring(0, $backups.Length - '\backups'.Length)
        $prefix = $parent.Substring($parent.LastIndexOf('\') + 1) + '/backups/'
    }
    $sets = @($names | ForEach-Object {
        $set = $_
        $hits = [Collections.Generic.List[string]]::new()
        foreach ($marker in $markers) {
            $match = Get-MarkerMatch $marker $set ($prefix + $set)
            if (!$match) { continue }
            $hits.Add($marker.file)
            if ($match.kind -ceq 'prefix') {
                $warnings.Add($marker.file + ': archives entry ' + $match.entry + ' does not start with ' + $prefix +
                    '; it is matched to the backup folder ' + $set + ' by its name.')
            }
        }
        [ordered]@{ name = $set; untrusted = $hits.Count -gt 0; markers = [string[]]$hits.ToArray() }
    })
    return [ordered]@{
        backups_directory = $backups
        untrusted_directory = $untrusted
        backups = $names
        backup_sets = $sets
        untrusted_backup_count = @($sets | Where-Object { $_.untrusted }).Count
        untrusted_markers = $markers
        marker_warnings = [string[]]$warnings.ToArray()
    }
}
# Everything an ISO-only update keeps: backups\ by listing, and untrusted\ by listing
# and content, so a marker that is renamed, rewritten or removed is detected.
function Get-BackupInventory([string]$volumeRoot) {
    $trust = Get-BackupTrust $volumeRoot
    $listing = Get-TreeListing $trust.backups_directory $false
    $markerListing = Get-TreeListing $trust.untrusted_directory $true
    return [ordered]@{
        backups = $trust.backups
        backup_count = $trust.backups.Count
        backup_bytes = $listing.bytes
        entry_count = $listing.entry_count
        listing_sha256 = $listing.sha256
        backup_sets = $trust.backup_sets
        untrusted_backup_count = $trust.untrusted_backup_count
        untrusted_markers = $trust.untrusted_markers
        marker_warnings = $trust.marker_warnings
        untrusted_entry_count = $markerListing.entry_count
        untrusted_listing_sha256 = $markerListing.sha256
    }
}
# END backup-inventory
# Root entry names of a volume, read through its volume GUID path without mounting it.
# Throws when the volume cannot be read, so an unreadable volume is never taken as empty.
function Get-VolumeRootNames($volume) {
    if (!$volume.Path) { throw 'USB_NTFS_STATE_UNKNOWN: The volume has no path.' }
    return @([IO.Directory]::GetFileSystemEntries([string]$volume.Path) | ForEach-Object { [IO.Path]::GetFileName($_) })
}
function Test-CrispawnVolume($volume) {
    if ([string]$volume.FileSystem -ne 'NTFS') { return $false }
    if ([string]$volume.FileSystemLabel -in $CrispawnLabels) { return $true }
    $names = Get-VolumeRootNames $volume
    return @($names | Where-Object { $_ -in $CrispawnDirectories }).Count -gt 0
}
function Get-VolumeWithRetry($partition) {
    for ($attempt = 0; $attempt -lt 3; $attempt++) {
        $volume = Get-Volume -Partition $partition -ErrorAction SilentlyContinue
        if ($volume) { return $volume }
        Start-Sleep -Milliseconds 500
    }
    return $null
}
# True when any NTFS partition carries a CRISPAWN label or data directory.
# A data partition whose volume or contents cannot be read counts as CRISPAWN data.
function Test-CrispawnData($parts) {
    foreach ($part in @($parts)) {
        $volume = Get-VolumeWithRetry $part
        if (!$volume) {
            if ([string]$part.GptType -ieq $DataType -or [string]$part.MbrType -eq '7') { return $true }
            continue
        }
        try {
            if (Test-CrispawnVolume $volume) { return $true }
        } catch {
            if ([string]$volume.FileSystem -eq 'NTFS') { return $true }
        }
    }
    return $false
}
function Assert-EraseAllowed($disk) {
    $parts = @(Get-Partition -DiskNumber $disk.Number -ErrorAction SilentlyContinue)
    if (!$eraseCrispawnData -and (Test-CrispawnData $parts)) {
        throw 'USB_CRISPAWN_DATA_PRESENT: This disk holds CRISPAWN data. It is erased only when reinitialization is explicitly requested.'
    }
    return $parts
}
function Initialize-SelectedUsb {
    $disk = Assert-Identity $true
    $parts = @(Assert-EraseAllowed $disk)
    Report-Progress 'initializing' 21
    if ($parts.Count -gt 0) {
        Clear-Disk -Number $disk.Number -RemoveData -RemoveOEM -Confirm:$false -ErrorAction Stop
    }
    $disk = Assert-Identity $false
    $remaining = @(Get-Partition -DiskNumber $disk.Number -ErrorAction SilentlyContinue)
    if ($remaining.Count -ne 0) { throw 'USB still has partitions after clearing.' }
    switch ([string]$disk.PartitionStyle) {
        'RAW' { Initialize-Disk -Number $disk.Number -PartitionStyle GPT -ErrorAction Stop }
        'MBR' { Set-Disk -Number $disk.Number -PartitionStyle GPT -ErrorAction Stop }
        'GPT' { }
        default { throw 'Unsupported USB partition style.' }
    }
    $disk = Assert-Identity $false
    if ($disk.PartitionStyle -ne 'GPT') { throw 'USB could not be converted to GPT.' }
    $newEsp = New-Partition -DiskNumber $disk.Number -Size 256MB -GptType $EspType -ErrorAction Stop
    $null = Format-Volume -Partition $newEsp -FileSystem FAT32 -NewFileSystemLabel CRISPAWN -Confirm:$false -ErrorAction Stop
    $newData = New-Partition -DiskNumber $disk.Number -UseMaximumSize -GptType $DataType -ErrorAction Stop
    $null = Format-Volume -Partition $newData -FileSystem NTFS -NewFileSystemLabel CRISPAWN -Confirm:$false -ErrorAction Stop
}
function Remove-EspSettings([string]$espRoot) {
    foreach ($name in $EspSettingsNames) {
        $path = Join-Path $espRoot $name
        if (Test-Path -LiteralPath $path) {
            $null = Assert-Target
            Remove-Item -LiteralPath $path -Force -ErrorAction Stop
            if (Test-Path -LiteralPath $path) { throw "ESP settings file could not be removed: $name" }
            $name
        }
    }
}
function FileHash([string]$path) {
    $stream = [IO.File]::Open($path, 'Open', 'Read', 'Read')
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-','').ToLowerInvariant()
    } finally {
        $sha.Dispose()
        $stream.Dispose()
    }
}
function Report-Progress([string]$phase, [int]$percent) {
    $record = [ordered]@{ phase = $phase; percent = $percent } | ConvertTo-Json -Compress
    [IO.File]::WriteAllText((Join-Path $request.report_dir 'progress.json'),
        $record, [Text.UTF8Encoding]::new($false))
}
function Copy-IsoWithProgress([string]$sourcePath, [string]$targetPath) {
    $source = [IO.File]::Open($sourcePath, 'Open', 'Read', 'Read')
    try {
        $target = [IO.File]::Open($targetPath, 'CreateNew', 'Write', 'None')
        try {
            $buffer = New-Object byte[] (1024 * 1024)
            [long]$written = 0
            do {
                $count = $source.Read($buffer, 0, $buffer.Length)
                if ($count -gt 0) {
                    $target.Write($buffer, 0, $count)
                    $written += $count
                    Report-Progress 'writingIso' (25 + [int][Math]::Floor($written * 45 / $source.Length))
                }
            } while ($count -gt 0)
            $target.Flush($true)
        } finally { $target.Dispose() }
    } finally { $source.Dispose() }
}
function Install-BootIso([string]$mount) {
    # The LiveOS checks this exact ESP path before it starts a backup.
    $isoName = 'crispawn.iso'
    $isoTarget = Join-Path $mount $isoName
    # Older Builder versions wrote hash-named ISOs that the LiveOS cannot open.
    foreach ($oldIso in @(Get-ChildItem -LiteralPath $mount -File -Force -Filter 'crispawn-*.iso' -ErrorAction Stop)) {
        if ($oldIso.Name -cmatch '^crispawn-[0-9a-f]{12}\.iso$') {
            $null = Assert-Target
            Remove-Item -LiteralPath $oldIso.FullName -Force -ErrorAction Stop
        }
    }
    $currentIsoMatches = (Test-Path -LiteralPath $isoTarget) -and
        ((FileHash $isoTarget) -ceq $request.iso_sha256)
    if (!$currentIsoMatches) {
        $null = Assert-Target
        $pendingIso = Join-Path $mount 'crispawn-install-pending.iso'
        if (Test-Path -LiteralPath $pendingIso) {
            Remove-Item -LiteralPath $pendingIso -Force -ErrorAction Stop
        }
        Copy-IsoWithProgress $request.iso $pendingIso
        if ((FileHash $pendingIso) -cne $request.iso_sha256) {
            throw 'Staged ISO media readback mismatch.'
        }
        $null = Assert-Target
        if (Test-Path -LiteralPath $isoTarget) {
            Remove-Item -LiteralPath $isoTarget -Force -ErrorAction Stop
        }
        Move-Item -LiteralPath $pendingIso -Destination $isoTarget -ErrorAction Stop
    }
    if ((FileHash $isoTarget) -cne $request.iso_sha256) {
        throw 'ISO media readback mismatch.'
    }
    $oldBootIso = Join-Path $mount 'perfect-backup.iso'
    if (Test-Path -LiteralPath $oldBootIso) {
        $null = Assert-Target
        Remove-Item -LiteralPath $oldBootIso -Force -ErrorAction Stop
    }
    return $isoName
}
function Assert-Inputs {
    $iso = Get-Item -LiteralPath $request.iso -ErrorAction Stop
    if (!$iso -or $iso.Length -le 0 -or $iso.Length -ge 100000000 -or
        (FileHash $request.iso) -cne $request.iso_sha256) { throw 'ISO hash or size changed.' }
    foreach ($name in @('shimx64.efi','grubx64.efi','mmx64.efi')) {
        $expected = $request.efi_sha256.PSObject.Properties[$name].Value
        if ($expected -cnotmatch '^[0-9a-f]{64}$' -or
            (FileHash (Join-Path $request.efi_dir $name)) -cne $expected) {
            throw 'Signed EFI file changed.'
        }
    }
}
function Read-Sector([UInt64]$offset) {
    $disk = Assert-Target
    $stream = [IO.File]::Open(('\\.\PhysicalDrive' + $disk.Number), 'Open', 'Read', 'ReadWrite')
    try {
        $null = $stream.Seek([Int64]$offset, 'Begin')
        $bytes = New-Object byte[] 512
        if ($stream.Read($bytes,0,512) -ne 512) { throw 'Short boot sector read.' }
        return ,$bytes
    } finally { $stream.Dispose() }
}
# What must not change when only the boot ISO is updated.
function Get-NtfsSnapshot([string]$dataMount) {
    $disk = Assert-Target
    $partition = Get-Partition -DiskNumber $disk.Number -PartitionNumber $script:targetData.PartitionNumber -ErrorAction Stop
    $sector = Read-Sector $partition.Offset
    $snapshot = [ordered]@{
        partition_number = [int]$partition.PartitionNumber
        partition_offset = [UInt64]$partition.Offset
        partition_bytes = [UInt64]$partition.Size
        volume_serial = [BitConverter]::ToUInt64($sector,72).ToString('X16')
    }
    # Backups, untrusted markers and the sets they name; markers count as backup data.
    $inventory = Get-BackupInventory $dataMount
    foreach ($key in $inventory.Keys) { $snapshot[$key] = $inventory[$key] }
    return $snapshot
}
# The write itself, after the request, inputs and privileges are checked.
function Invoke-UsbWrite {
    $reportDir = [IO.Path]::GetFullPath([string]$request.report_dir)
    if (!(Test-Path -LiteralPath $reportDir -PathType Container)) { throw 'Report directory changed.' }
    # A boot ISO update writes only the ESP, so a data volume that Windows marked dirty is left
    # as it is: CRISPAWN checks it at startup. The update continues with a warning unless it
    # would have to change the data volume (directory migration or label); that waits for a repair.
    # An erase formats the data volume, so its earlier state does not matter.
    $dirtyBefore = if ($initialize) { $false } else { [bool](Get-DataVolumeDirty) }
    Report-Progress 'preparing' 20
    $resultPath = Join-Path $reportDir 'result.json'
    if (Test-Path -LiteralPath $resultPath) { throw 'USB result already exists.' }
    $mount = Join-Path $reportDir 'esp'
    if (Test-Path -LiteralPath $mount) { throw 'ESP mount directory already exists.' }
    $null = New-Item -ItemType Directory -Path $mount -ErrorAction Stop
    $mounted = $false
    $dataMount = Join-Path $reportDir 'data'
    if (Test-Path -LiteralPath $dataMount) { throw 'Data mount directory already exists.' }
    $null = New-Item -ItemType Directory -Path $dataMount -ErrorAction Stop
    $dataMounted = $false
    try {
        Assert-Inputs
        if ($initialize) {
            Initialize-SelectedUsb
        }
        $disk = Assert-Target
        $esp = Get-Partition -DiskNumber $disk.Number -PartitionNumber $script:targetEsp.PartitionNumber
        $data = Get-Partition -DiskNumber $disk.Number -PartitionNumber $script:targetData.PartitionNumber
        $fat = Read-Sector $esp.Offset
        $ntfs = Read-Sector $data.Offset
        if ([Text.Encoding]::ASCII.GetString($fat,82,8) -cne 'FAT32   ' -or
            [Text.Encoding]::ASCII.GetString($ntfs,3,8) -cne 'NTFS    ') {
            throw 'USB boot sector signatures changed.'
        }
        $bootUuid = [BitConverter]::ToUInt32($fat,67).ToString('X8').Insert(4,'-')
        $dataUuid = [BitConverter]::ToUInt64($ntfs,72).ToString('X16')
        Add-PartitionAccessPath -DiskNumber (Assert-Target).Number -PartitionNumber $script:targetData.PartitionNumber -AccessPath $dataMount
        $dataMounted = $true
        $legacyDirectory = Join-Path $dataMount 'perfect-backup'
        $crispawnDirectory = Join-Path $dataMount 'crispawn'
        foreach ($directory in @($legacyDirectory, $crispawnDirectory)) {
            if (Test-Path -LiteralPath $directory) {
                $entry = Get-Item -LiteralPath $directory -Force
                if (!$entry.PSIsContainer -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                    throw 'USB data directory is not a regular directory.'
                }
            }
        }
        if ((Test-Path -LiteralPath $legacyDirectory) -and (Test-Path -LiteralPath $crispawnDirectory)) {
            throw 'Both legacy and CRISPAWN data directories exist; refusing to merge them.'
        }
        $previousLabel = [string](Get-VolumeWithRetry (Get-Partition -DiskNumber (Assert-Target).Number -PartitionNumber $script:targetData.PartitionNumber)).FileSystemLabel
        if ($dirtyBefore) {
            $needed = @()
            if (Test-Path -LiteralPath $legacyDirectory) { $needed += 'move perfect-backup to crispawn' }
            elseif (!(Test-Path -LiteralPath $crispawnDirectory)) { $needed += 'create crispawn' }
            if ($previousLabel -cne 'CRISPAWN') { $needed += 'set the label CRISPAWN' }
            if ($needed.Count -gt 0) {
                throw ('USB_NTFS_DIRTY: The backup volume needs repair before this update, which would change it (' + ($needed -join ', ') + ').')
            }
        }
        $ntfsBefore = if ($initialize) { $null } else { Get-NtfsSnapshot $dataMount }
        Add-PartitionAccessPath -DiskNumber (Assert-Target).Number -PartitionNumber $script:targetEsp.PartitionNumber -AccessPath $mount
        $mounted = $true
        Report-Progress 'writingIso' 25
        $isoName = Install-BootIso $mount
        $isoTarget = Join-Path $mount $isoName
        Report-Progress 'verifyingIso' 73
        if ((FileHash $isoTarget) -cne $request.iso_sha256) { throw 'ISO media readback mismatch.' }
        Report-Progress 'verifyingIso' 82
        foreach ($folder in @('EFI\BOOT','EFI\debian','boot\grub')) {
            $null = [IO.Directory]::CreateDirectory((Join-Path $mount $folder))
        }
        $files = @{
            'EFI\BOOT\BOOTX64.EFI' = 'shimx64.efi'
            'EFI\BOOT\grubx64.efi' = 'grubx64.efi'
            'EFI\BOOT\mmx64.efi' = 'mmx64.efi'
        }
        $bootCount = 0
        foreach ($entry in $files.GetEnumerator()) {
            Report-Progress 'writingBoot' (84 + $bootCount * 3)
            $null = Assert-Target
            $destination = Join-Path $mount $entry.Key
            Copy-Item -LiteralPath (Join-Path $request.efi_dir $entry.Value) -Destination $destination -Force -ErrorAction Stop
            if ((FileHash $destination) -cne $request.efi_sha256.PSObject.Properties[$entry.Value].Value) {
                throw 'EFI media readback mismatch.'
            }
            $bootCount++
        }
        Report-Progress 'writingBoot' 93
        # The fallback layout (contract grub-fallback v1) also finds this ESP by a marker file
        # named after the data volume, or by GRUB's own root, when the firmware changed the
        # boot entry or the FAT serial no longer matches. Both UUIDs are read from this disk now.
        $grubLayout = 'legacy'
        $mediaMarker = $null
        if ($null -ne $grubTemplate) {
            $grubLayout = 'fallback_v1'
            $mediaMarker = 'crispawn-media-' + $dataUuid + '.id'
            $cfg = $grubTemplate.Replace('{BOOT_UUID}', $bootUuid).Replace('{DATA_UUID}', $dataUuid)
        } else {
        $cfg = @"
echo PB_USB_GRUB_START uuid=$bootUuid iso=$isoName
search --no-floppy --fs-uuid --set=pbroot $bootUuid
loopback loop (`$pbroot)/$isoName
linux (loop)/boot/bzImage quiet ignore_loglevel console=ttyS0,115200n8 logo.nologo vt.global_cursor_default=0 net.ifnames=0 rdinit=/init pb.live=1 pb.boot_uuid=$bootUuid pb.data_uuid=$dataUuid pb.require_secure_boot=1 module.sig_enforce=1
initrd (loop)/boot/initrd
boot
echo PB_USB_BOOT_FAILED
sleep 30
"@
        }
        $cfgBytes = [Text.Encoding]::ASCII.GetBytes($cfg)
        foreach ($path in @('EFI\BOOT\grub.cfg','EFI\debian\grub.cfg','boot\grub\grub.cfg')) {
            $null = Assert-Target
            $destination = Join-Path $mount $path
            [IO.File]::WriteAllBytes($destination, $cfgBytes)
            if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($destination)) -cne [Convert]::ToBase64String($cfgBytes)) {
                throw 'GRUB media readback mismatch.'
            }
        }
        if ($mediaMarker) {
            # One marker only: a marker left by another data volume could make GRUB pick this ESP
            # for the wrong disk, and a name that differs only in case is created again.
            Get-ChildItem -LiteralPath $mount -File -Force | Where-Object { $_.Name -like 'crispawn-media-*.id' } |
                ForEach-Object { $null = Assert-Target; Remove-Item -LiteralPath $_.FullName -Force -ErrorAction Stop }
            $markerBytes = [Text.Encoding]::ASCII.GetBytes('{"kind": "crispawn.usb_media", "data_uuid": "' + $dataUuid + '"}' + "`n")
            $markerPath = Join-Path $mount $mediaMarker
            [IO.File]::WriteAllBytes($markerPath, $markerBytes)
            if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($markerPath)) -cne [Convert]::ToBase64String($markerBytes) -or
                (Get-Item -LiteralPath $markerPath -Force).Name -cne $mediaMarker) {
                throw 'Media marker readback mismatch.'
            }
        }
        Report-Progress 'verifyingFinal' 95
        if ((FileHash $isoTarget) -cne $request.iso_sha256) { throw 'Final ISO readback mismatch.' }
        # A settings file on the ESP would silently override the settings embedded in this ISO.
        $removedEspSettings = @(Remove-EspSettings $mount)
        if (Test-Path -LiteralPath $legacyDirectory) {
            $null = Assert-Target
            Move-Item -LiteralPath $legacyDirectory -Destination $crispawnDirectory -ErrorAction Stop
        } elseif (!(Test-Path -LiteralPath $crispawnDirectory)) {
            $null = Assert-Target
            $null = New-Item -ItemType Directory -Path $crispawnDirectory -ErrorAction Stop
        }
        $dataVolume = Get-Volume -Partition (Get-Partition -DiskNumber (Assert-Target).Number -PartitionNumber $script:targetData.PartitionNumber)
        if ($dataVolume.FileSystemLabel -cne 'CRISPAWN') {
            Set-Volume -InputObject $dataVolume -NewFileSystemLabel CRISPAWN
        }
        if ((Get-Volume -Partition (Get-Partition -DiskNumber (Assert-Target).Number -PartitionNumber $script:targetData.PartitionNumber)).FileSystemLabel -cne 'CRISPAWN' -or
            !(Test-Path -LiteralPath $crispawnDirectory -PathType Container)) {
            throw 'CRISPAWN data volume rename could not be verified.'
        }
        $ntfsPreservation = $null
        if (!$initialize) {
            $ntfsAfter = Get-NtfsSnapshot $dataMount
            $changed = @($ntfsBefore.Keys | Where-Object {
                (ConvertTo-Json -InputObject $ntfsBefore[$_] -Depth 8 -Compress) -cne (ConvertTo-Json -InputObject $ntfsAfter[$_] -Depth 8 -Compress)
            })
            if ($changed.Count -gt 0) {
                throw ('USB_NTFS_CHANGED: The NTFS data area changed during the boot ISO update (' + ($changed -join ', ') + ').')
            }
            $ntfsPreservation = [ordered]@{ verified = $true }
            foreach ($key in $ntfsAfter.Keys) { $ntfsPreservation[$key] = $ntfsAfter[$key] }
            $ntfsPreservation['previous_volume_label'] = $previousLabel
        }
        $finalResult = [ordered]@{
            schema_version = 1
            disk_number = [int]$request.disk_number
            disk_unique_id = [string]$request.disk_unique_id
            disk_bytes = [UInt64]$request.disk_bytes
            boot_uuid = $bootUuid
            data_uuid = $dataUuid
            iso_name = $isoName
            iso_sha256 = [string]$request.iso_sha256
            removed_esp_settings = $removedEspSettings
            network_profile = 'none'
            ntfs_preserved = !$initialize
            ntfs_preservation = $ntfsPreservation
            data_volume_label = 'CRISPAWN'
            data_directory = 'crispawn'
            readback_verified = $true
            ntfs_dirty_verified = $true
            grub_layout = $grubLayout
            media_marker = $mediaMarker
            # ntfs_dirty is the state before this write; ntfs_dirty_after is read again below.
            ntfs_dirty = $dirtyBefore
            ntfs_dirty_after = $false
            warnings = [string[]]@(if ($dirtyBefore) { 'USB_NTFS_DIRTY_CONTINUED' })
        }
    } catch {
        [IO.File]::WriteAllText((Join-Path $reportDir 'failure.txt'),
            $_.Exception.Message, [Text.UTF8Encoding]::new($false))
        throw
    } finally {
        try {
            if ($dataMounted) {
                Remove-PartitionAccessPath -DiskNumber (Assert-Target).Number -PartitionNumber $script:targetData.PartitionNumber -AccessPath $dataMount
            }
        } finally {
            if ($mounted) {
                Remove-PartitionAccessPath -DiskNumber (Assert-Target).Number -PartitionNumber $script:targetEsp.PartitionNumber -AccessPath $mount
            }
        }
    }
    if ($dirtyBefore) {
        # Recorded, not repaired: the mark must survive for CRISPAWN's own check.
        $finalResult['ntfs_dirty_after'] = [bool](Get-DataVolumeDirty)
    } elseif (!(Wait-DataVolumeClean)) {
        if (!$initialize) {
            throw 'USB_NTFS_DIRTY: The backup volume became dirty during writing. Repair it in Windows before use.'
        }
        # Only a newly formatted, empty data volume may be repaired automatically.
        $null = Assert-Target
        $newData = Get-Partition -DiskNumber $request.disk_number -PartitionNumber $script:targetData.PartitionNumber -ErrorAction Stop
        $newVolume = Get-Volume -Partition $newData -ErrorAction Stop
        $null = Repair-Volume -InputObject $newVolume -OfflineScanAndFix -ErrorAction Stop
        if (!(Wait-DataVolumeClean)) {
            throw 'USB_NTFS_DIRTY: Newly formatted data volume is still dirty after repair.'
        }
    }
    Report-Progress 'closingVolumes' 97
    $finalResult['volumes_closed'] = Close-UsbVolumes
    [IO.File]::WriteAllText($resultPath, ($finalResult | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
    Report-Progress 'verifyingFinal' 99
}
Assert-Inputs
$disk = if ($initialize) { Assert-Identity $true } else { Assert-Target }
if ($initialize) { $null = Assert-EraseAllowed $disk }
$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if ($Preflight) { Write-Output 'USB_PREFLIGHT_OK'; return }
if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    if ($Elevated) { throw 'USB writer did not receive administrator privileges.' }
    Report-Progress 'awaitingApproval' 18
    $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -RequestPath "' + $RequestPath + '" -Elevated'
    $child = Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -Verb RunAs -WindowStyle Hidden -Wait -PassThru
    exit $child.ExitCode
}
Invoke-UsbWrite
} catch {
    $failure = $_.Exception.Message
    try {
        $failurePath = Join-Path ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($RequestPath))) 'failure.txt'
        if (!(Test-Path -LiteralPath $failurePath)) {
            [IO.File]::WriteAllText($failurePath, $failure, [Text.UTF8Encoding]::new($false))
        }
    } catch { }
    throw
}
